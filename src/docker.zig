//! A small Docker Engine client: HTTP/1.1 over the Unix socket, nothing else.
//!
//! Requests can be sent first and answered later (`send`, then `finish`), so a batch of starts or
//! stops runs side by side inside Docker and takes as long as the slowest one, not the sum.
//! A reply is read until its framing says it is complete, never just until the peer hangs up,
//! and every read has a deadline and can be cancelled from a signal handler.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// Engine API 1.44 is Docker 25, the oldest Docker that 29.x still talks to.
const api = "/v1.44";

/// At most this many requests are open at once, so a host with many containers cannot run
/// berth out of file descriptors.
pub const max_in_flight = 32;

/// Largest reply berth accepts. A container's inspect is a few KB; the full list a few hundred.
const max_reply = 16 * 1024 * 1024;

pub const Error = error{
    /// No socket, or no permission to it.
    DockerUnreachable,
    /// Docker answered, but with an error; `lastMessage` says what.
    DockerSaidNo,
    /// The name or ID is not a container Docker knows.
    NoSuchContainer,
    /// The reply was not HTTP we understand.
    BadReply,
    /// Docker did not answer in time.
    TimedOut,
    /// A signal asked berth to stop.
    Cancelled,
    OutOfMemory,
};

/// Set from a signal handler to make every wait give up at once.
pub var cancel = std.atomic.Value(bool).init(false);

/// Docker's own words for the last DockerSaidNo, for the person reading the error.
var last_message: [256]u8 = undefined;
var last_message_len: usize = 0;

pub fn lastMessage() []const u8 {
    return last_message[0..last_message_len];
}

pub const Reply = struct {
    status: u16,
    body: []u8,
};

/// How long one request may take, in milliseconds.
pub const timeout = struct {
    pub const quick: u64 = 15_000;
    /// Starting a container waits for its process to exist; stopping waits the grace time.
    pub const slow: u64 = 90_000;
};

pub const Client = struct {
    /// Path to the socket, from DOCKER_HOST (unix://...) or the usual place.
    path: []const u8,

    pub fn init(docker_host: ?[]const u8) error{UnsupportedHost}!Client {
        const host = docker_host orelse return .{ .path = "/var/run/docker.sock" };
        if (host.len == 0) return .{ .path = "/var/run/docker.sock" };
        if (std.mem.startsWith(u8, host, "unix://") and host.len > "unix://".len) return .{ .path = host["unix://".len..] };
        return error.UnsupportedHost;
    }

    /// Sends one request and returns the open connection, to be read with `finish`.
    pub fn send(self: Client, method: []const u8, target: []const u8, body: ?[]const u8) Error!i32 {
        const fd = try connect(self.path);
        errdefer _ = linux.close(fd);
        var head: [512]u8 = undefined;
        const request = std.fmt.bufPrint(&head, "{s} {s}{s} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n{s}Content-Length: {d}\r\n\r\n", .{
            method, api, target, if (body != null) "Content-Type: application/json\r\n" else "", if (body) |b| b.len else 0,
        }) catch return error.BadReply;
        try sendAll(fd, request);
        if (body) |b| try sendAll(fd, b);
        return fd;
    }

    /// Reads the whole reply on a connection from `send`, then closes it, whatever happens.
    pub fn finish(_: Client, gpa: Allocator, fd: i32, limit_ms: u64) Error!Reply {
        defer _ = linux.close(fd);
        const deadline = now() + limit_ms;
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(gpa);
        while (true) {
            if (parseReply(gpa, raw.items, false)) |reply| return reply else |e| switch (e) {
                error.Incomplete => {},
                else => |other| return other,
            }
            if (cancel.load(.acquire)) return error.Cancelled;
            const left = deadline -| now();
            if (left == 0) return error.TimedOut;
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const ready = linux.poll(&fds, 1, @intCast(@min(left, 250)));
            switch (linux.errno(ready)) {
                .SUCCESS => if (ready == 0) continue,
                .INTR => continue,
                else => return error.DockerUnreachable,
            }
            try raw.ensureUnusedCapacity(gpa, 16 * 1024);
            const spare = raw.unusedCapacitySlice();
            const rc = linux.read(fd, spare.ptr, spare.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return error.DockerUnreachable,
            }
            if (rc == 0) return parseReply(gpa, raw.items, true) catch |e| switch (e) {
                error.Incomplete => error.BadReply,
                else => |other| other,
            };
            raw.items.len += rc;
            if (raw.items.len > max_reply) return error.BadReply;
        }
    }

    /// One request, answered.
    pub fn call(self: Client, gpa: Allocator, method: []const u8, target: []const u8, body: ?[]const u8, limit_ms: u64) Error!Reply {
        return self.finish(gpa, try self.send(method, target, body), limit_ms);
    }
};

/// Open connections of one batch. Whatever is not finished is closed by `closeRest`, so no
/// error path can leak a descriptor.
pub const Batch = struct {
    fds: []?i32,

    pub fn init(arena: Allocator, n: usize) Allocator.Error!Batch {
        const fds = try arena.alloc(?i32, n);
        @memset(fds, null);
        return .{ .fds = fds };
    }

    /// Hands the connection over to the caller, who must `finish` it.
    pub fn take(self: Batch, i: usize) ?i32 {
        const fd = self.fds[i];
        self.fds[i] = null;
        return fd;
    }

    pub fn closeRest(self: Batch) void {
        for (self.fds) |*fd| if (fd.*) |f| {
            _ = linux.close(f);
            fd.* = null;
        };
    }
};

/// A container ID as Docker writes it: up to 64 hex digits. Anything else never reaches a URL.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn connect(path: []const u8) Error!i32 {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.DockerUnreachable;
    @memcpy(addr.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.DockerUnreachable;
    const fd: i32 = @intCast(rc);
    while (true) {
        const c = linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un));
        switch (linux.errno(c)) {
            .SUCCESS => return fd,
            .INTR => continue,
            else => {
                _ = linux.close(fd);
                return error.DockerUnreachable;
            },
        }
    }
}

/// MSG_NOSIGNAL: a Docker that hangs up gives an error here, never a SIGPIPE.
fn sendAll(fd: i32, bytes: []const u8) Error!void {
    var at: usize = 0;
    while (at < bytes.len) {
        const rc = linux.sendto(fd, bytes[at..].ptr, bytes.len - at, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => at += rc,
            .INTR => continue,
            else => return error.DockerUnreachable,
        }
    }
}

pub fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub const ParseError = error{ Incomplete, BadReply, OutOfMemory };

/// Splits an HTTP/1.1 reply into its status and body, undoing chunked transfer encoding.
/// `Incomplete` means a valid start that needs more bytes; with `eof` the reply must be whole.
pub fn parseReply(gpa: Allocator, raw: []const u8, eof: bool) ParseError!Reply {
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse {
        if (raw.len > 64 * 1024) return error.BadReply;
        return error.Incomplete;
    };
    const head = raw[0..head_end];
    const rest = raw[head_end + 4 ..];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.BadReply;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.") or status_line.len < 12 or status_line[8] != ' ') return error.BadReply;
    if (status_line.len > 12 and status_line[12] != ' ') return error.BadReply;
    for (status_line[9..12]) |ch| if (!std.ascii.isDigit(ch)) return error.BadReply;
    const status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.BadReply;
    var chunked = false;
    var length: ?usize = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadReply;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.BadReply;
            chunked = true;
        }
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            for (value) |ch| if (!std.ascii.isDigit(ch)) return error.BadReply;
            const n = std.fmt.parseInt(usize, value, 10) catch return error.BadReply;
            // Two lengths that disagree: no way to know which body is meant.
            if (length != null and length.? != n) return error.BadReply;
            length = n;
        }
    }
    if (chunked and length != null) return error.BadReply;

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    if (status == 204 or status == 304 or (status >= 100 and status < 200)) {
        // No body, whatever the headers say.
    } else if (chunked) {
        var at: usize = 0;
        while (true) {
            const line_end = std.mem.indexOfPos(u8, rest, at, "\r\n") orelse return incomplete(rest.len - at, eof);
            const size_text = rest[at..line_end];
            const semi = std.mem.indexOfScalar(u8, size_text, ';') orelse size_text.len;
            const digits = std.mem.trim(u8, size_text[0..semi], " \t");
            if (digits.len == 0 or digits.len > 8) return error.BadReply;
            const size = std.fmt.parseInt(usize, digits, 16) catch return error.BadReply;
            at = line_end + 2;
            if (size == 0) {
                // Trailer lines, then the empty line that ends the message.
                while (true) {
                    const end = std.mem.indexOfPos(u8, rest, at, "\r\n") orelse return incomplete(rest.len - at, eof);
                    if (end == at) break;
                    if (std.mem.indexOfScalar(u8, rest[at..end], ':') == null) return error.BadReply;
                    at = end + 2;
                }
                break;
            }
            if (rest.len - at < size + 2) return incomplete(1, eof);
            if (body.items.len + size > max_reply) return error.BadReply;
            try body.appendSlice(gpa, rest[at .. at + size]);
            at += size;
            if (!std.mem.eql(u8, rest[at .. at + 2], "\r\n")) return error.BadReply;
            at += 2;
        }
    } else if (length) |n| {
        if (n > max_reply) return error.BadReply;
        if (rest.len < n) return incomplete(1, eof);
        try body.appendSlice(gpa, rest[0..n]);
    } else {
        // Neither length nor chunks: the body runs until Docker hangs up.
        if (!eof) return error.Incomplete;
        try body.appendSlice(gpa, rest);
    }
    return .{ .status = status, .body = try body.toOwnedSlice(gpa) };
}

fn incomplete(_: usize, eof: bool) ParseError {
    return if (eof) error.BadReply else error.Incomplete;
}

/// Keeps Docker's error message from a reply like {"message":"..."}, cut on a UTF-8 boundary.
pub fn remember(gpa: Allocator, reply: Reply) void {
    var text: []const u8 = reply.body;
    const parsed = std.json.parseFromSlice(struct { message: []const u8 = "" }, gpa, reply.body, .{ .ignore_unknown_fields = true });
    defer if (parsed) |p| p.deinit() else |_| {};
    if (parsed) |p| text = p.value.message else |_| {}
    if (text.len == 0) text = "no reason given";
    var n = @min(text.len, last_message.len);
    // Step back over a cut multi-byte character.
    while (n < text.len and n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(last_message[0..n], text[0..n]);
    last_message_len = n;
}

/// Turns a reply to start, stop or update into success or an error. 304 means already so.
pub fn expectDone(gpa: Allocator, reply: Reply) Error!void {
    switch (reply.status) {
        200, 204, 304 => return,
        404 => {
            remember(gpa, reply);
            return error.NoSuchContainer;
        },
        else => {
            remember(gpa, reply);
            return error.DockerSaidNo;
        },
    }
}

/// A short, true sentence for each error, for people and for the failures in JSON.
pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.DockerUnreachable => "Docker could not be reached",
        error.DockerSaidNo, error.NoSuchContainer => lastMessage(),
        error.BadReply => "Docker's reply did not make sense",
        error.TimedOut => "Docker did not answer in time",
        error.Cancelled => "cancelled",
        error.OutOfMemory => "out of memory",
    };
}

const testing = std.testing;

fn parse(raw: []const u8, eof: bool) ParseError!Reply {
    return parseReply(testing.allocator, raw, eof);
}

test "plain reply" {
    const r = try parse("HTTP/1.1 204 No Content\r\nServer: Docker\r\n\r\n", false);
    defer testing.allocator.free(r.body);
    try testing.expectEqual(@as(u16, 204), r.status);
    try testing.expectEqual(@as(usize, 0), r.body.len);
}

test "content length reply is complete without the peer hanging up" {
    const r = try parse("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]", false);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("[]", r.body);
    try testing.expectError(error.Incomplete, parse("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n[]", false));
    try testing.expectError(error.BadReply, parse("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n[]", true));
}

test "chunked reply, with an extension and a trailer" {
    const r = try parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n[{\"a\r\n5;x=y\r\n\":1}]\r\n0\r\nX-T: 1\r\n\r\n", false);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("[{\"a\":1}]", r.body);
}

test "a chunked reply must end with its empty line" {
    try testing.expectError(error.Incomplete, parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n0\r\n", false));
    try testing.expectError(error.BadReply, parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n0\r\n", true));
    try testing.expectError(error.Incomplete, parse("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[", false));
}

test "a body without length ends only when Docker hangs up" {
    try testing.expectError(error.Incomplete, parse("HTTP/1.1 200 OK\r\n\r\n[]", false));
    const r = try parse("HTTP/1.1 200 OK\r\n\r\n[]", true);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("[]", r.body);
}

test "broken replies are refused, not trusted" {
    const bad = [_][]const u8{
        "SMTP 200 OK\r\n\r\n",
        "HTTP/1.1 2x0 OK\r\n\r\n",
        "HTTP/1.1 2000 OK\r\n\r\n",
        "HTTP/1.1 200 OK\r\nno colon here\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n[]x",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999999\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n2\r\n[]\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffff\r\nab",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nabXX0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nbad trailer\r\n\r\n",
    };
    for (bad) |raw| {
        try testing.expectError(error.BadReply, parse(raw, false));
        try testing.expectError(error.BadReply, parse(raw, true));
    }
    try testing.expectError(error.Incomplete, parse("", false));
    try testing.expectError(error.Incomplete, parse("HTTP/1.1 200 OK\r\n", false));
}

test "every prefix of a good reply is incomplete, never wrong" {
    const whole = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n";
    var n: usize = 0;
    while (n < whole.len) : (n += 1) try testing.expectError(error.Incomplete, parse(whole[0..n], false));
    const r = try parse(whole, false);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("abcde", r.body);
}

test "random bytes never crash the parser" {
    var prng = std.Random.DefaultPrng.init(0x6265727468);
    const random = prng.random();
    var buf: [256]u8 = undefined;
    const alphabet = "HTTP/1.1 200 OK\r\n:;0123456789abcdefTransfer-Encoding: chunked\r\nContent-Length: ";
    var round: usize = 0;
    while (round < 20_000) : (round += 1) {
        const len = random.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*b| b.* = if (random.boolean()) alphabet[random.uintLessThan(usize, alphabet.len)] else random.int(u8);
        if (random.boolean()) @memcpy(buf[0..@min(len, 17)], "HTTP/1.1 200 OK\r\n"[0..@min(len, 17)]);
        if (parse(buf[0..len], random.boolean())) |r| testing.allocator.free(r.body) else |_| {}
    }
}

test "docker's error message is kept, cut on a character boundary" {
    const gpa = testing.allocator;
    try testing.expectError(error.DockerSaidNo, expectDone(gpa, .{ .status = 500, .body = @constCast("{\"message\":\"port is already allocated\"}") }));
    try testing.expectEqualStrings("port is already allocated", lastMessage());
    try expectDone(gpa, .{ .status = 304, .body = @constCast("") });
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    long[255] = 0xc3;
    long[256] = 0xa9;
    remember(gpa, .{ .status = 500, .body = &long });
    try testing.expectEqual(@as(usize, 255), lastMessage().len);
    try testing.expect(std.unicode.utf8ValidateSlice(lastMessage()));
}

test "DOCKER_HOST" {
    try testing.expectEqualStrings("/var/run/docker.sock", (try Client.init(null)).path);
    try testing.expectEqualStrings("/run/user/1000/docker.sock", (try Client.init("unix:///run/user/1000/docker.sock")).path);
    try testing.expectError(error.UnsupportedHost, Client.init("tcp://10.0.0.2:2375"));
    try testing.expectError(error.UnsupportedHost, Client.init("unix://"));
}

test "container ids" {
    try testing.expect(validId("4f1e0c2a9b"));
    try testing.expect(!validId(""));
    try testing.expect(!validId("../../images/json?"));
    const long: [65]u8 = @splat('a');
    try testing.expect(!validId(&long));
}
