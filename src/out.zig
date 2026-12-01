//! Text and JSON for the commands, built in memory and written in one go.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const actions = @import("actions.zig");

pub const Buf = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,
    broken: bool = false,

    pub fn print(self: *Buf, comptime fmt: []const u8, args: anytype) void {
        self.list.print(self.gpa, fmt, args) catch {};
    }

    pub fn text(self: *Buf, s: []const u8) void {
        self.list.appendSlice(self.gpa, s) catch {};
    }

    /// A JSON string, quotes included. Bytes that are not UTF-8 become U+FFFD, so the
    /// output stays valid JSON whatever Docker or a container name holds.
    pub fn json(self: *Buf, s: []const u8) void {
        self.text("\"");
        var i: usize = 0;
        while (i < s.len) {
            const ch = s[i];
            if (ch < 0x80) {
                switch (ch) {
                    '"' => self.text("\\\""),
                    '\\' => self.text("\\\\"),
                    '\n' => self.text("\\n"),
                    '\r' => self.text("\\r"),
                    '\t' => self.text("\\t"),
                    0...8, 11, 12, 14...0x1f, 0x7f => self.print("\\u{x:0>4}", .{ch}),
                    else => self.list.append(self.gpa, ch) catch {},
                }
                i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
            if (len > 0 and i + len <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + len])) {
                self.text(s[i .. i + len]);
                i += len;
            } else {
                self.text("\\ufffd");
                i += 1;
            }
        }
        self.text("\"");
    }

    /// Writes what is buffered. A failed write is remembered in `broken`, so a script never
    /// gets exit 0 for output it did not receive.
    pub fn flush(self: *Buf, fd: i32) void {
        if (!writeAll(fd, self.list.items)) self.broken = true;
        self.list.clearRetainingCapacity();
    }
};

pub fn writeAll(fd: i32, bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        const rc = linux.write(fd, bytes[at..].ptr, bytes.len - at);
        switch (linux.errno(rc)) {
            .SUCCESS => at += rc,
            .INTR, .AGAIN => continue,
            else => return false,
        }
    }
    return true;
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
    // Names are never cut: they are what commands take.
    for (snap.projects) |p| width = @max(width, p.ref.len);
    o.print("{s:<[1]}  {2s:<8} {3s:>7} {4s:>8}  {5s}\n", .{ "PROJECT", width, "STATE", "UP", "MEMORY", "BOOT" });
    for (snap.projects) |p| {
        var count: [16]u8 = undefined;
        var mem: [16]u8 = undefined;
        const running = std.fmt.bufPrint(&count, "{d}/{d}", .{ p.upCount(), p.containers.len }) catch "?";
        const memory = if (p.upCount() == 0) "-" else megabytes(&mem, p.memory());
        o.print("{s:<[1]}  {2s:<8} {3s:>7} {4s:>8}  {5s}\n", .{ p.ref, width, p.state(), running, memory, p.boot().word() });
    }
}

pub fn listJson(o: *Buf, snap: model.Snapshot) void {
    o.text("{\"projects\":[");
    for (snap.projects, 0..) |p, i| {
        if (i > 0) o.text(",");
        o.text("{\"name\":");
        o.json(p.name);
        o.text(",\"ref\":");
        o.json(p.ref);
        o.print(",\"loose\":{},\"state\":\"{s}\",\"up\":{d},\"total\":{d},\"memory_bytes\":", .{ p.loose, p.state(), p.upCount(), p.containers.len });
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
            if (c.policy) |policy| o.json(policy) else o.text("null");
            o.text(",\"boot\":");
            if (c.boots()) |b| o.print("{}", .{b}) else o.text("null");
            o.text(",\"memory_bytes\":");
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

const widths = @import("width.zig");

fn inTable(table: []const [2]u21, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < table[mid][0]) hi = mid else if (cp > table[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

/// Terminal columns a character takes, from the Unicode tables in width.zig: 0 for marks and
/// format characters, 2 for East Asian wide and full-width ones (most emoji), otherwise 1.
pub fn cellWidth(cp: u21) u2 {
    if (cp < 0x300) return 1;
    if (inTable(&widths.zero, cp)) return 0;
    if (inTable(&widths.wide, cp)) return 2;
    return 1;
}

/// The longest start of `s` that fits in `cols` terminal columns, and the columns it takes.
/// Escape sequences take none; a character is never cut, nor a wide one let past the edge.
/// Also at most `max_bytes` long, so a name of a few columns but many marks cannot overflow
/// whatever buffer it is printed into.
pub const Fit = struct { text: []const u8, cells: usize };

pub fn fit(s: []const u8, cols: usize) Fit {
    return fitBytes(s, cols, std.math.maxInt(usize));
}

pub fn fitBytes(s: []const u8, cols: usize, max_bytes: usize) Fit {
    var i: usize = 0;
    var shown: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            var j = i + 2;
            while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
            if (@min(j + 1, s.len) > max_bytes) break;
            i = @min(j + 1, s.len);
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const w: usize = if (len == 1 or end - i != len) 1 else cellWidth(std.unicode.utf8Decode(s[i..end]) catch 0xfffd);
        if (shown + w > cols or end > max_bytes) break;
        shown += w;
        i = end;
    }
    return .{ .text = s[0..i], .cells = shown };
}

pub fn clipVisible(s: []const u8, cols: usize) []const u8 {
    return fit(s, cols).text;
}

test "json strings are escaped" {
    var o: Buf = .{ .gpa = std.testing.allocator };
    defer o.list.deinit(std.testing.allocator);
    o.json("a\"b\\c\n\x01");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u0001\"", o.list.items);
}

test "json stays valid for any bytes" {
    var o: Buf = .{ .gpa = std.testing.allocator };
    defer o.list.deinit(std.testing.allocator);
    o.json("caf\xc3\xa9 \xc3 \xff\xe2\x82");
    try std.testing.expectEqualStrings("\"caf\xc3\xa9 \\ufffd \\ufffd\\ufffd\\ufffd\"", o.list.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(o.list.items));
}

test "clipping counts what shows" {
    try std.testing.expectEqualStrings("\x1b[2m   BOOT\x1b[0m", clipVisible("\x1b[2m   BOOT\x1b[0m", 7));
    try std.testing.expectEqualStrings("\x1b[2m   BO", clipVisible("\x1b[2m   BOOT\x1b[0m", 5));
    try std.testing.expectEqualStrings("ab", clipVisible("abc", 2));
    try std.testing.expectEqualStrings("\u{2191}\u{2193}", clipVisible("\u{2191}\u{2193} move", 2));
    try std.testing.expectEqualStrings("", clipVisible("abc", 0));
    // Wide characters take two columns, and never stick out past the edge.
    try std.testing.expectEqualStrings("a\u{754c}", clipVisible("a\u{754c}\u{754c}", 4));
    try std.testing.expectEqual(@as(usize, 3), fit("a\u{754c}\u{754c}", 4).cells);
    try std.testing.expectEqual(@as(usize, 2), fit("e\u{301}x", 2).cells);
    try std.testing.expectEqual(@as(usize, 2), fit("\u{231b}", 5).cells);
    try std.testing.expectEqual(@as(usize, 1), fit("\u{628}\u{650}", 5).cells);
    // Many marks on one letter: one column, but cut by bytes.
    var marks: [1 + 2 * 300]u8 = undefined;
    marks[0] = 'a';
    for (0..300) |k| @memcpy(marks[1 + 2 * k ..][0..2], "\u{301}");
    const r = fitBytes(&marks, 10, 100);
    try std.testing.expect(r.text.len <= 100 and r.cells == 1);
}

test "megabytes" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-", megabytes(&buf, null));
    try std.testing.expectEqualStrings("480 MB", megabytes(&buf, 480 * 1024 * 1024));
    try std.testing.expectEqualStrings("0.5 MB", megabytes(&buf, 512 * 1024));
    try std.testing.expectEqualStrings("0 MB", megabytes(&buf, 0));
}
