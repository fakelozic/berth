//! A small Docker Engine client: HTTP/1.1 over the Unix socket, nothing else.
//!
//! Requests can be sent first and answered later (`send`, then `finish`), so a batch of starts or
//! stops runs side by side inside Docker and takes as long as the slowest one, not the sum.
//! Sockets are non-blocking: connecting, sending and reading all have deadlines and give up at
//! once when a signal sets `cancel`. A reply is read until its framing says it is complete,
//! scanned as it arrives so the work stays linear in its size.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// Used until `negotiate` learns what the daemon speaks: Docker 25, the oldest 29.x accepts.
const fallback_api = "1.44";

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
    /// The daemon's newest API is older than `min_api`.
    DockerTooOld,
    OutOfMemory,
};

/// The oldest Engine API berth speaks: Docker 19.03.
pub const min_api = .{ 1, 40 };

/// Set from a signal handler to make every wait give up, and every new request be refused.
pub var cancel = std.atomic.Value(bool).init(false);

pub fn cancelled() bool {
    return cancel.load(.acquire);
}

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
    /// The Engine API version in every URL, like "1.47". Digits and one dot only.
    version: [8]u8 = fallback_api.* ++ .{ 0, 0, 0, 0 },
    version_len: usize = fallback_api.len,

    pub fn init(docker_host: ?[]const u8) error{UnsupportedHost}!Client {
        const host = docker_host orelse return .{ .path = "/var/run/docker.sock" };
        if (host.len == 0) return .{ .path = "/var/run/docker.sock" };
        if (std.mem.startsWith(u8, host, "unix://") and host.len > "unix://".len) return .{ .path = host["unix://".len..] };
        return error.UnsupportedHost;
    }

    /// Asks the daemon which API it speaks (GET /version, which needs no version) and uses
    /// that, so any Docker berth can reach accepts its requests, old or new. Every field berth
    /// reads has been in the API since long before the oldest version a daemon still offers.
    pub fn negotiate(self: *Client, gpa: Allocator) Error!void {
        const fd = try self.sendTo("GET", "/version", null, now() + timeout.quick);
        const reply = try self.finish(gpa, fd, timeout.quick);
        defer gpa.free(reply.body);
        if (reply.status != 200) return;
        const parsed = std.json.parseFromSlice(struct { ApiVersion: []const u8 = "" }, gpa, reply.body, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        if (validVersion(parsed.value.ApiVersion)) {
            if (!atLeast(parsed.value.ApiVersion, min_api[0], min_api[1])) return error.DockerTooOld;
            @memcpy(self.version[0..parsed.value.ApiVersion.len], parsed.value.ApiVersion);
            self.version_len = parsed.value.ApiVersion.len;
        }
    }

    /// Sends one request to the versioned API and returns the open connection, to be read with
    /// `finish`. Refused once `cancel` is set, so a cancelled batch sends nothing more.
    pub fn send(self: Client, method: []const u8, target: []const u8, body: ?[]const u8) Error!i32 {
        return self.sendBy(method, target, body, now() + timeout.quick);
    }

    /// `send`, with connecting and writing done by `deadline` (milliseconds, as `now`).
    pub fn sendBy(self: Client, method: []const u8, target: []const u8, body: ?[]const u8, deadline: u64) Error!i32 {
        var path: [192]u8 = undefined;
        const full = std.fmt.bufPrint(&path, "/v{s}{s}", .{ self.version[0..self.version_len], target }) catch return error.BadReply;
        return self.sendTo(method, full, body, deadline);
    }

    fn sendTo(self: Client, method: []const u8, path: []const u8, body: ?[]const u8, deadline: u64) Error!i32 {
        if (cancelled()) return error.Cancelled;
        if (now() >= deadline) return error.TimedOut;
        const fd = try connect(self.path, deadline);
        errdefer _ = linux.close(fd);
        // Head and body in one buffer, so a cancel can only ever cut the request short (which
        // Docker ignores), never let a whole one through after it.
        var buf: [1024]u8 = undefined;
        const request = std.fmt.bufPrint(&buf, "{s} {s} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{
            method, path, if (body != null) "Content-Type: application/json\r\n" else "", if (body) |b| b.len else 0, body orelse "",
        }) catch return error.BadReply;
        try sendAll(fd, request, deadline);
        return fd;
    }

    /// Reads the whole reply on a connection from `send`, then closes it, whatever happens.
    pub fn finish(self: Client, gpa: Allocator, fd: i32, limit_ms: u64) Error!Reply {
        return self.finishBy(gpa, fd, now() + limit_ms);
    }

    pub fn finishBy(_: Client, gpa: Allocator, fd: i32, deadline: u64) Error!Reply {
        defer _ = linux.close(fd);
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(gpa);
        var scan: Scanner = .{};
        while (true) {
            if (scan.feed(raw.items, false) catch |e| return mapParse(e)) return scan.decode(gpa, raw.items) catch |e| return mapParse(e);
            try waitFor(fd, linux.POLL.IN, deadline);
            try raw.ensureUnusedCapacity(gpa, 16 * 1024);
            const spare = raw.unusedCapacitySlice();
            const rc = linux.read(fd, spare.ptr, spare.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return error.DockerUnreachable,
            }
            if (rc == 0) {
                if (!(scan.feed(raw.items, true) catch |e| return mapParse(e))) return error.BadReply;
                return scan.decode(gpa, raw.items) catch |e| mapParse(e);
            }
            raw.items.len += rc;
            if (raw.items.len > max_reply + 64 * 1024) return error.BadReply;
        }
    }

    /// One request, answered.
    pub fn call(self: Client, gpa: Allocator, method: []const u8, target: []const u8, body: ?[]const u8, limit_ms: u64) Error!Reply {
        return self.callBy(gpa, method, target, body, now() + limit_ms);
    }

    /// One request whose connect, write and whole reply all happen by `deadline`.
    pub fn callBy(self: Client, gpa: Allocator, method: []const u8, target: []const u8, body: ?[]const u8, deadline: u64) Error!Reply {
        return self.finishBy(gpa, try self.sendBy(method, target, body, deadline), deadline);
    }
};

fn mapParse(e: ParseError) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Incomplete, error.BadReply => error.BadReply,
    };
}

/// Whether the API version `v` (already valid) is at least major.minor.
pub fn atLeast(v: []const u8, major: u32, minor: u32) bool {
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return false;
    const a = std.fmt.parseInt(u32, v[0..dot], 10) catch return false;
    const b = std.fmt.parseInt(u32, v[dot + 1 ..], 10) catch return false;
    return a > major or (a == major and b >= minor);
}

/// "1.47": digits, one dot, digits. Nothing else may reach a URL.
pub fn validVersion(v: []const u8) bool {
    if (v.len < 3 or v.len > 8) return false;
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return false;
    if (dot == 0 or dot == v.len - 1) return false;
    for (v, 0..) |ch, i| if (i != dot and !std.ascii.isDigit(ch)) return false;
    return true;
}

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

/// Waits until `fd` is ready for `events`, in short slices so `cancel` is seen within 250 ms.
fn waitFor(fd: i32, events: i16, deadline: u64) Error!void {
    while (true) {
        if (cancelled()) return error.Cancelled;
        const left = deadline -| now();
        if (left == 0) return error.TimedOut;
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const ready = linux.poll(&fds, 1, @intCast(@min(left, 250)));
        switch (linux.errno(ready)) {
            .SUCCESS => if (ready > 0) return,
            .INTR => {},
            else => return error.DockerUnreachable,
        }
    }
}

fn connect(path: []const u8, deadline: u64) Error!i32 {
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return error.DockerUnreachable;
    @memcpy(addr.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.DockerUnreachable;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    while (true) {
        const c = linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un));
        switch (linux.errno(c)) {
            .SUCCESS => return fd,
            .INTR => continue,
            // A Unix socket whose backlog is full: try again until the deadline.
            .AGAIN => {
                if (cancelled()) return error.Cancelled;
                if (now() >= deadline) return error.TimedOut;
                var ts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
                _ = linux.nanosleep(&ts, null);
            },
            else => return error.DockerUnreachable,
        }
    }
}

/// MSG_NOSIGNAL: a Docker that hangs up gives an error here, never a SIGPIPE.
/// The cancel check and each write happen with the stop signals held back, so a signal cannot
/// land between "not cancelled" and the bytes going out.
fn sendAll(fd: i32, bytes: []const u8, deadline: u64) Error!void {
    var stop = linux.sigemptyset();
    for ([_]linux.SIG{ .TERM, .HUP, .INT }) |sig| linux.sigaddset(&stop, sig);
    var at: usize = 0;
    while (at < bytes.len) {
        var old: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.BLOCK, &stop, &old);
        const rc = if (cancelled()) null else linux.sendto(fd, bytes[at..].ptr, bytes.len - at, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        const sent = rc orelse return error.Cancelled;
        switch (linux.errno(sent)) {
            .SUCCESS => at += sent,
            .INTR => continue,
            .AGAIN => try waitFor(fd, linux.POLL.OUT, deadline),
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

/// Follows an HTTP/1.1 reply as its bytes arrive and says when it is complete. Each call goes
/// on from where the last stopped, so reading a reply in many small pieces stays linear.
/// Everything the decoder relies on (lengths, chunk sizes, line ends) is checked here.
pub const Scanner = struct {
    /// Where the head search goes on from, until the head is found.
    searched: usize = 0,
    body_start: ?usize = null,
    status: u16 = 0,
    mode: enum { none, length, chunked, until_eof } = .none,
    length: usize = 0,
    /// Next chunk-size or trailer line, for chunked replies.
    at: usize = 0,
    in_trailers: bool = false,
    /// A chunk whose size line is read, waiting for its data at `at`.
    chunk: ?usize = null,
    body_len: usize = 0,
    done: bool = false,

    /// True once the reply is complete. With `eof`, an incomplete reply is an error.
    pub fn feed(self: *Scanner, raw: []const u8, eof: bool) ParseError!bool {
        if (self.done) return true;
        if (self.body_start == null) {
            const from = self.searched -| 3;
            const end = std.mem.indexOfPos(u8, raw, from, "\r\n\r\n") orelse {
                self.searched = raw.len;
                if (raw.len > 64 * 1024) return error.BadReply;
                return if (eof) error.BadReply else false;
            };
            try self.head(raw[0..end]);
            self.body_start = end + 4;
            self.at = end + 4;
        }
        const start = self.body_start.?;
        switch (self.mode) {
            .none => self.done = true,
            .length => {
                if (raw.len - start >= self.length) self.done = true else if (eof) return error.BadReply;
            },
            .until_eof => self.done = eof,
            .chunked => while (true) {
                if (self.chunk) |size| {
                    if (raw.len - self.at < size + 2) return if (eof) error.BadReply else false;
                    if (!std.mem.eql(u8, raw[self.at + size .. self.at + size + 2], "\r\n")) return error.BadReply;
                    self.body_len += size;
                    self.at += size + 2;
                    self.chunk = null;
                    continue;
                }
                // A size or trailer line is at most 1 KiB, wherever its end arrives.
                const window = raw[self.at..@min(raw.len, self.at + max_line + 2)];
                const line_end = self.at + (std.mem.indexOf(u8, window, "\r\n") orelse {
                    if (window.len >= max_line + 2) return error.BadReply;
                    return if (eof) error.BadReply else false;
                });
                const line = raw[self.at..line_end];
                if (self.in_trailers) {
                    if (line.len == 0) {
                        self.done = true;
                        break;
                    }
                    if (std.mem.indexOfScalar(u8, line, ':') == null) return error.BadReply;
                    self.at = line_end + 2;
                    continue;
                }
                const size = try chunkSize(line);
                if (size == 0) {
                    self.in_trailers = true;
                    self.at = line_end + 2;
                    continue;
                }
                if (size > max_reply - self.body_len) return error.BadReply;
                self.at = line_end + 2;
                self.chunk = size;
            },
        }
        return self.done;
    }

    fn head(self: *Scanner, text: []const u8) ParseError!void {
        var lines = std.mem.splitSequence(u8, text, "\r\n");
        const status_line = lines.next() orelse return error.BadReply;
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.") or status_line.len < 12 or status_line[8] != ' ') return error.BadReply;
        if (status_line.len > 12 and status_line[12] != ' ') return error.BadReply;
        for (status_line[9..12]) |ch| if (!std.ascii.isDigit(ch)) return error.BadReply;
        self.status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.BadReply;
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
                if (value.len == 0) return error.BadReply;
                for (value) |ch| if (!std.ascii.isDigit(ch)) return error.BadReply;
                const n = std.fmt.parseInt(usize, value, 10) catch return error.BadReply;
                // Two lengths that disagree: no way to know which body is meant.
                if (length != null and length.? != n) return error.BadReply;
                length = n;
            }
        }
        if (chunked and length != null) return error.BadReply;
        if (self.status == 204 or self.status == 304 or (self.status >= 100 and self.status < 200)) {
            self.mode = .none;
        } else if (chunked) {
            self.mode = .chunked;
        } else if (length) |n| {
            if (n > max_reply) return error.BadReply;
            self.mode = .length;
            self.length = n;
        } else self.mode = .until_eof;
    }

    /// The body of a complete reply, chunks joined. Only after `feed` said complete.
    pub fn decode(self: Scanner, gpa: Allocator, raw: []const u8) ParseError!Reply {
        std.debug.assert(self.done);
        const start = self.body_start.?;
        const body: []u8 = switch (self.mode) {
            .none => try gpa.alloc(u8, 0),
            .length => try gpa.dupe(u8, raw[start .. start + self.length]),
            .until_eof => try gpa.dupe(u8, raw[start..]),
            .chunked => blk: {
                const out = try gpa.alloc(u8, self.body_len);
                var at = start;
                var filled: usize = 0;
                while (filled < self.body_len) {
                    const line_end = std.mem.indexOfPos(u8, raw, at, "\r\n").?;
                    const size = chunkSize(raw[at..line_end]) catch unreachable;
                    @memcpy(out[filled .. filled + size], raw[line_end + 2 .. line_end + 2 + size]);
                    filled += size;
                    at = line_end + 2 + size + 2;
                }
                break :blk out;
            },
        };
        return .{ .status = self.status, .body = body };
    }
};

const max_line = 1024;

/// A chunk-size line: hex digits, then nothing or ";extension". No spaces, no signs.
fn chunkSize(line: []const u8) ParseError!usize {
    const semi = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
    const digits = line[0..semi];
    if (digits.len == 0 or digits.len > 8) return error.BadReply;
    var n: usize = 0;
    for (digits) |ch| n = n * 16 + (std.fmt.charToDigit(ch, 16) catch return error.BadReply);
    return n;
}

/// Splits a whole HTTP/1.1 reply into its status and body, undoing chunked transfer encoding.
/// `Incomplete` means a valid start that needs more bytes; with `eof` the reply must be whole.
pub fn parseReply(gpa: Allocator, raw: []const u8, eof: bool) ParseError!Reply {
    var scan: Scanner = .{};
    if (!try scan.feed(raw, eof)) return error.Incomplete;
    return scan.decode(gpa, raw);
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
        error.DockerTooOld => "Docker is too old: berth needs Engine API 1.40 (Docker 19.03) or newer",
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

test "a reply fed a byte at a time gives the same body" {
    const whole = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2;x\r\nde\r\n0\r\nT: 1\r\n\r\n";
    var scan: Scanner = .{};
    var n: usize = 0;
    while (n < whole.len) : (n += 1) try testing.expect(!try scan.feed(whole[0..n], false));
    try testing.expect(try scan.feed(whole, false));
    const r = try scan.decode(testing.allocator, whole);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("abcde", r.body);
}

test "api versions" {
    try testing.expect(validVersion("1.44"));
    try testing.expect(validVersion("1.57"));
    try testing.expect(!validVersion("1."));
    try testing.expect(!validVersion("1.4/../"));
    try testing.expect(!validVersion("v1.44"));
    try testing.expect(!validVersion(""));
    try testing.expect(atLeast("1.40", 1, 40));
    try testing.expect(atLeast("1.57", 1, 40));
    try testing.expect(atLeast("2.0", 1, 40));
    try testing.expect(!atLeast("1.39", 1, 40));
    try testing.expect(!atLeast("1.4", 1, 40));
}

test "chunk size lines are strict" {
    try testing.expectEqual(@as(usize, 0x1f), try chunkSize("1f"));
    try testing.expectEqual(@as(usize, 4), try chunkSize("4;name=value"));
    for ([_][]const u8{ " 4", "4 ", "+4", "-4", "0x4", "", "123456789", "4 ;x" }) |bad|
        try testing.expectError(error.BadReply, chunkSize(bad));
    // A size line longer than 1 KiB is refused even when its end has arrived.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(testing.allocator);
    try raw.appendSlice(testing.allocator, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4;");
    try raw.appendNTimes(testing.allocator, 'x', 2000);
    try raw.appendSlice(testing.allocator, "\r\nabcd\r\n0\r\n\r\n");
    try testing.expectError(error.BadReply, parse(raw.items, true));
}

test "container ids" {
    try testing.expect(validId("4f1e0c2a9b"));
    try testing.expect(!validId(""));
    try testing.expect(!validId("../../images/json?"));
    const long: [65]u8 = @splat('a');
    try testing.expect(!validId(&long));
}
