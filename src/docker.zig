//! A small Docker Engine client: HTTP/1.1 over the Unix socket, nothing else.
//!
//! Requests can be sent first and answered later (`send`, then `finish`), so a batch of starts or
//! stops runs side by side inside Docker and takes as long as the slowest one, not the sum.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// The oldest Engine API Docker 25+ still accepts. Everything berth uses exists in it.
const api = "/v1.40";

pub const Error = error{
    /// No socket, or no permission to it.
    DockerUnreachable,
    /// Docker answered, but with an error; `last_message` says what.
    DockerSaidNo,
    /// The name or ID is not a container Docker knows.
    NoSuchContainer,
    /// The reply was not HTTP we understand.
    BadReply,
    OutOfMemory,
};

/// Docker's own words for the last DockerSaidNo, for the person reading the error.
pub var last_message: [256]u8 = undefined;
pub var last_message_len: usize = 0;

pub fn lastMessage() []const u8 {
    return last_message[0..last_message_len];
}

pub const Reply = struct {
    status: u16,
    body: []u8,
};

pub const Client = struct {
    /// Path to the socket, from DOCKER_HOST (unix://...) or the usual place.
    path: []const u8,

    pub fn init(docker_host: ?[]const u8) error{UnsupportedHost}!Client {
        const host = docker_host orelse return .{ .path = "/var/run/docker.sock" };
        if (host.len == 0) return .{ .path = "/var/run/docker.sock" };
        if (std.mem.startsWith(u8, host, "unix://")) return .{ .path = host["unix://".len..] };
        return error.UnsupportedHost;
    }

    /// Sends one request and returns the open connection, to be read with `finish`.
    pub fn send(self: Client, method: []const u8, target: []const u8, body: ?[]const u8) Error!i32 {
        const fd = try connect(self.path);
        errdefer _ = linux.close(fd);
        var head: [512]u8 = undefined;
        const request = if (body) |b|
            std.fmt.bufPrint(&head, "{s} {s}{s} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{ method, api, target, b.len }) catch return error.BadReply
        else
            std.fmt.bufPrint(&head, "{s} {s}{s} HTTP/1.1\r\nHost: docker\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", .{ method, api, target }) catch return error.BadReply;
        try writeAll(fd, request);
        if (body) |b| try writeAll(fd, b);
        return fd;
    }

    /// Reads the whole reply on a connection from `send` and closes it.
    pub fn finish(_: Client, gpa: Allocator, fd: i32) Error!Reply {
        defer _ = linux.close(fd);
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(gpa);
        while (true) {
            try raw.ensureUnusedCapacity(gpa, 16 * 1024);
            const spare = raw.unusedCapacitySlice();
            const rc = linux.read(fd, spare.ptr, spare.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.DockerUnreachable,
            }
            if (rc == 0) break;
            raw.items.len += rc;
            if (raw.items.len > 64 * 1024 * 1024) return error.BadReply;
        }
        return parseReply(gpa, raw.items);
    }

    /// One request, answered.
    pub fn call(self: Client, gpa: Allocator, method: []const u8, target: []const u8, body: ?[]const u8) Error!Reply {
        return self.finish(gpa, try self.send(method, target, body));
    }
};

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

fn writeAll(fd: i32, bytes: []const u8) Error!void {
    var at: usize = 0;
    while (at < bytes.len) {
        const rc = linux.write(fd, bytes[at..].ptr, bytes.len - at);
        switch (linux.errno(rc)) {
            .SUCCESS => at += rc,
            .INTR => continue,
            else => return error.DockerUnreachable,
        }
    }
}

/// Splits an HTTP/1.1 reply into its status and body, undoing chunked transfer encoding.
pub fn parseReply(gpa: Allocator, raw: []const u8) Error!Reply {
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.BadReply;
    const head = raw[0..head_end];
    const rest = raw[head_end + 4 ..];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.BadReply;
    if (!std.mem.startsWith(u8, status_line, "HTTP/1.")) return error.BadReply;
    if (status_line.len < 12) return error.BadReply;
    const status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.BadReply;
    var chunked = false;
    var length: ?usize = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and std.ascii.findIgnoreCase(value, "chunked") != null) chunked = true;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) length = std.fmt.parseInt(usize, value, 10) catch return error.BadReply;
    }
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    if (chunked) {
        var at: usize = 0;
        while (true) {
            const line_end = std.mem.indexOfPos(u8, rest, at, "\r\n") orelse return error.BadReply;
            const size_text = std.mem.trim(u8, rest[at..line_end], " ");
            const semi = std.mem.indexOfScalar(u8, size_text, ';') orelse size_text.len;
            const size = std.fmt.parseInt(usize, size_text[0..semi], 16) catch return error.BadReply;
            at = line_end + 2;
            if (size == 0) break;
            if (size > rest.len - at) return error.BadReply;
            try body.appendSlice(gpa, rest[at .. at + size]);
            at += size;
            if (rest.len - at < 2 or !std.mem.eql(u8, rest[at .. at + 2], "\r\n")) return error.BadReply;
            at += 2;
        }
    } else if (length) |n| {
        if (n > rest.len) return error.BadReply;
        try body.appendSlice(gpa, rest[0..n]);
    } else {
        try body.appendSlice(gpa, rest);
    }
    return .{ .status = status, .body = try body.toOwnedSlice(gpa) };
}

/// Keeps Docker's error message from a reply like {"message":"..."}.
pub fn remember(gpa: Allocator, reply: Reply) void {
    last_message_len = 0;
    const parsed = std.json.parseFromSlice(struct { message: []const u8 = "" }, gpa, reply.body, .{ .ignore_unknown_fields = true }) catch {
        const n = @min(reply.body.len, last_message.len);
        @memcpy(last_message[0..n], reply.body[0..n]);
        last_message_len = n;
        return;
    };
    defer parsed.deinit();
    const n = @min(parsed.value.message.len, last_message.len);
    @memcpy(last_message[0..n], parsed.value.message[0..n]);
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

test "plain reply" {
    const gpa = std.testing.allocator;
    const r = try parseReply(gpa, "HTTP/1.1 204 No Content\r\nServer: Docker\r\n\r\n");
    defer gpa.free(r.body);
    try std.testing.expectEqual(@as(u16, 204), r.status);
    try std.testing.expectEqual(@as(usize, 0), r.body.len);
}

test "content length reply" {
    const gpa = std.testing.allocator;
    const r = try parseReply(gpa, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]");
    defer gpa.free(r.body);
    try std.testing.expectEqualStrings("[]", r.body);
}

test "chunked reply" {
    const gpa = std.testing.allocator;
    const r = try parseReply(gpa, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n[{\"a\r\n5;x=y\r\n\":1}]\r\n0\r\n\r\n");
    defer gpa.free(r.body);
    try std.testing.expectEqualStrings("[{\"a\":1}]", r.body);
}

test "broken replies are refused, not trusted" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{
        "",
        "HTTP/1.1 200 OK\r\n",
        "SMTP 200 OK\r\n\r\n",
        "HTTP/1.1 2x0 OK\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffff\r\nab",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nabXX0\r\n\r\n",
    };
    for (bad) |raw| try std.testing.expectError(error.BadReply, parseReply(gpa, raw));
}

test "docker's error message is kept" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.DockerSaidNo, expectDone(gpa, .{ .status = 500, .body = @constCast("{\"message\":\"port is already allocated\"}") }));
    try std.testing.expectEqualStrings("port is already allocated", lastMessage());
    try expectDone(gpa, .{ .status = 304, .body = @constCast("") });
}

test "DOCKER_HOST" {
    try std.testing.expectEqualStrings("/var/run/docker.sock", (try Client.init(null)).path);
    try std.testing.expectEqualStrings("/run/user/1000/docker.sock", (try Client.init("unix:///run/user/1000/docker.sock")).path);
    try std.testing.expectError(error.UnsupportedHost, Client.init("tcp://10.0.0.2:2375"));
}
