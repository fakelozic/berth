//! Text and JSON for the commands, built in memory and written in one go.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const actions = @import("actions.zig");

pub const Buf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn print(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        self.list.print(self.gpa, fmt, args) catch {};
    }

    pub fn text(self: *Buf, s: []const u8) void {
        self.list.appendSlice(self.gpa, s) catch {};
    }

    /// A JSON string, quotes included.
    pub fn json(self: *Buf, s: []const u8) void {
        self.text("\"");
        for (s) |ch| switch (ch) {
            '"' => self.text("\\\""),
            '\\' => self.text("\\\\"),
            '\n' => self.text("\\n"),
            '\r' => self.text("\\r"),
            '\t' => self.text("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => self.print("\\u{x:0>4}", .{ch}),
            else => self.list.append(self.gpa, ch) catch {},
        };
        self.text("\"");
    }

    pub fn flush(self: *Buf, fd: i32) void {
        writeAll(fd, self.list.items);
        self.list.clearRetainingCapacity();
    }
};

pub fn writeAll(fd: i32, bytes: []const u8) void {
    var at: usize = 0;
    while (at < bytes.len) {
        const rc = linux.write(fd, bytes[at..].ptr, bytes.len - at);
        switch (linux.errno(rc)) {
            .SUCCESS => at += rc,
            .INTR, .AGAIN => continue,
            else => return,
        }
    }
}

/// "480 MB", "12 MB", "0.4 MB", or "-" when unknown.
pub fn megabytes(buf: []u8, bytes: ?u64) []const u8 {
    const b = bytes orelse return "-";
    const mb = @as(f64, @floatFromInt(b)) / (1024 * 1024);
    if (mb < 1 and b > 0) return std.fmt.bufPrint(buf, "{d:.1} MB", .{mb}) catch "-";
    return std.fmt.bufPrint(buf, "{d:.0} MB", .{mb}) catch "-";
}

pub fn listText(o: *Buf, snap: model.Snapshot) void {
    if (snap.projects.len == 0) {
        o.text("No containers. Create them with docker compose up or docker run first.\n");
        return;
    }
    var width: usize = "PROJECT".len;
    for (snap.projects) |p| width = @max(width, p.name.len);
    width = @min(width, 40);
    o.print("{s:<[1]}  {2s:<8} {3s:>7} {4s:>8}  {5s}\n", .{ "PROJECT", width, "STATE", "RUNNING", "MEMORY", "BOOT" });
    for (snap.projects) |p| {
        var count: [16]u8 = undefined;
        var mem: [16]u8 = undefined;
        const running = std.fmt.bufPrint(&count, "{d}/{d}", .{ p.runningCount(), p.containers.len }) catch "?";
        o.print("{s:<[1]}  {2s:<8} {3s:>7} {4s:>8}  {5s}\n", .{ clip(p.name, width), width, p.state(), running, megabytes(&mem, p.memory()), p.boot().word() });
    }
}

pub fn listJson(o: *Buf, snap: model.Snapshot) void {
    o.text("{\"projects\":[");
    for (snap.projects, 0..) |p, i| {
        if (i > 0) o.text(",");
        o.text("{\"name\":");
        o.json(p.name);
        o.print(",\"loose\":{},\"state\":\"{s}\",\"running\":{d},\"total\":{d},\"memory_bytes\":", .{ p.loose, p.state(), p.runningCount(), p.containers.len });
        if (p.memory()) |m| o.print("{d}", .{m}) else o.text("null");
        o.print(",\"boot\":\"{s}\",\"containers\":[", .{p.boot().word()});
        for (p.containers, 0..) |c, j| {
            if (j > 0) o.text(",");
            o.text("{\"name\":");
            o.json(c.name);
            o.text(",\"service\":");
            o.json(c.service);
            o.text(",\"image\":");
            o.json(c.image);
            o.text(",\"state\":");
            o.json(c.state);
            o.text(",\"health\":");
            if (c.health) |h| o.json(h) else o.text("null");
            o.text(",\"restart_policy\":");
            o.json(c.policy);
            o.print(",\"boot\":{},\"memory_bytes\":", .{c.boots()});
            if (c.memory) |m| o.print("{d}", .{m}) else o.text("null");
            o.text("}");
        }
        o.text("]}");
    }
    o.text("]}\n");
}

pub const Done = struct {
    name: []const u8,
    action: []const u8,
    outcome: actions.Outcome,
};

pub fn doneText(o: *Buf, d: Done) void {
    if (d.outcome.ok()) {
        const word = if (std.mem.eql(u8, d.action, "start")) "Started" else if (std.mem.eql(u8, d.action, "stop")) "Stopped" else if (std.mem.eql(u8, d.action, "boot-on")) "Boot on for" else "Boot off for";
        if (d.outcome.changed == 0) {
            o.print("{s}: already {s}\n", .{ d.name, already(d.action) });
        } else {
            o.print("{s} {s} ({d} container{s}, {d:.1} s)\n", .{ word, d.name, d.outcome.changed, plural(d.outcome.changed), @as(f64, @floatFromInt(d.outcome.elapsed_ms)) / 1000 });
        }
        return;
    }
    o.print("{s}: {s} failed\n", .{ d.name, d.action });
    for (d.outcome.failures) |f| o.print("  {s}: {s}\n", .{ f.container, f.message });
}

fn already(action: []const u8) []const u8 {
    if (std.mem.eql(u8, action, "start")) return "running";
    if (std.mem.eql(u8, action, "stop")) return "stopped";
    if (std.mem.eql(u8, action, "boot-on")) return "set to start at boot";
    return "set not to start at boot";
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

pub fn doneJson(o: *Buf, all: []const Done) void {
    var ok = true;
    for (all) |d| ok = ok and d.outcome.ok();
    o.print("{{\"ok\":{},\"results\":[", .{ok});
    for (all, 0..) |d, i| {
        if (i > 0) o.text(",");
        o.text("{\"name\":");
        o.json(d.name);
        o.print(",\"action\":\"{s}\",\"ok\":{},\"changed\":{d},\"already\":{d},\"elapsed_ms\":{d},\"failures\":[", .{ d.action, d.outcome.ok(), d.outcome.changed, d.outcome.already, d.outcome.elapsed_ms });
        for (d.outcome.failures, 0..) |f, j| {
            if (j > 0) o.text(",");
            o.text("{\"container\":");
            o.json(f.container);
            o.text(",\"message\":");
            o.json(f.message);
            o.text("}");
        }
        o.text("]}");
    }
    o.text("]}\n");
}

pub fn clip(s: []const u8, n: usize) []const u8 {
    return if (s.len <= n) s else s[0..n];
}

test "json strings are escaped" {
    var o: Buf = .{ .gpa = std.testing.allocator };
    defer o.list.deinit(std.testing.allocator);
    o.json("a\"b\\c\n\x01");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u0001\"", o.list.items);
}

test "megabytes" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-", megabytes(&buf, null));
    try std.testing.expectEqualStrings("480 MB", megabytes(&buf, 480 * 1024 * 1024));
    try std.testing.expectEqualStrings("0.5 MB", megabytes(&buf, 512 * 1024));
    try std.testing.expectEqualStrings("0 MB", megabytes(&buf, 0));
}
