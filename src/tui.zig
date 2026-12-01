//! The TUI: one screen, the projects on top, the chosen project's containers below.
//! Data reloads every 2 s; a start or stop runs while the screen says what it is doing.

const std = @import("std");
const linux = std.os.linux;
const docker = @import("docker.zig");
const model = @import("model.zig");
const actions = @import("actions.zig");
const out = @import("out.zig");

pub const Result = enum { ok, unreachable_docker, failed };

const reload_ms: u64 = 2000;

var quit_signal = std.atomic.Value(bool).init(false);

fn onSignal(_: linux.SIG) callconv(.c) void {
    quit_signal.store(true, .release);
}

pub fn canRun() bool {
    return isTerminal(0) and isTerminal(1);
}

fn isTerminal(fd: i32) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

const Style = struct {
    color: bool,

    fn on(self: Style, code: []const u8) []const u8 {
        return if (self.color) code else "";
    }
    fn off(self: Style) []const u8 {
        return if (self.color) "\x1b[0m" else "";
    }
};

const Screen = struct {
    gpa: std.mem.Allocator,
    client: docker.Client,
    style: Style,
    arena: std.heap.ArenaAllocator,
    snap: ?model.Snapshot = null,
    /// Remembered by name so the cursor stays on the same project when the list changes.
    selected_name: [128]u8 = undefined,
    selected_len: usize = 0,
    selected: usize = 0,
    top: usize = 0,
    message: [256]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    loaded_at: u64 = 0,
    reachable: bool = true,
    frame: out.Buf,

    fn reload(self: *Screen) void {
        _ = self.arena.reset(.retain_capacity);
        self.snap = model.load(self.arena.allocator(), self.client) catch |e| blk: {
            self.reachable = e != error.DockerUnreachable;
            self.say(if (self.reachable) "Docker's reply did not make sense" else "Cannot reach Docker. Is it running?", true);
            break :blk null;
        };
        if (self.snap != null) self.reachable = true;
        self.loaded_at = actions.now();
        self.findSelected();
    }

    fn projects(self: *Screen) []model.Project {
        return if (self.snap) |s| s.projects else &.{};
    }

    fn findSelected(self: *Screen) void {
        const list = self.projects();
        if (list.len == 0) {
            self.selected = 0;
            return;
        }
        const want = self.selected_name[0..self.selected_len];
        for (list, 0..) |p, i| if (std.mem.eql(u8, p.name, want)) {
            self.selected = i;
            return;
        };
        self.selected = @min(self.selected, list.len - 1);
        self.remember();
    }

    fn remember(self: *Screen) void {
        const list = self.projects();
        if (list.len == 0) return;
        const name = list[self.selected].name;
        const n = @min(name.len, self.selected_name.len);
        @memcpy(self.selected_name[0..n], name[0..n]);
        self.selected_len = n;
    }

    fn move(self: *Screen, down: bool) void {
        const list = self.projects();
        if (list.len == 0) return;
        if (down and self.selected + 1 < list.len) self.selected += 1;
        if (!down and self.selected > 0) self.selected -= 1;
        self.remember();
    }

    fn say(self: *Screen, text: []const u8, bad: bool) void {
        const n = @min(text.len, self.message.len);
        @memcpy(self.message[0..n], text[0..n]);
        self.message_len = n;
        self.message_bad = bad;
    }

    fn sayf(self: *Screen, bad: bool, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.message, fmt, args) catch self.message[0..self.message.len];
        self.message_len = text.len;
        self.message_bad = bad;
    }

    fn act(self: *Screen, what: enum { toggle, boot }) void {
        const list = self.projects();
        if (list.len == 0) return;
        const p = list[self.selected];
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        switch (what) {
            .toggle => {
                const start = p.runningCount() < p.containers.len;
                self.sayf(false, "{s} {s}...", .{ if (start) "Starting" else "Stopping", p.name });
                self.draw();
                const outcome = actions.run(a, self.client, p, if (start) .start else .stop) catch {
                    self.say("Out of memory", true);
                    return;
                };
                self.report(p.name, if (start) "Started" else "Stopped", outcome);
            },
            .boot => {
                const on = p.boot() != .yes;
                const outcome = actions.boot(a, self.client, p, on) catch {
                    self.say("Out of memory", true);
                    return;
                };
                if (outcome.ok()) {
                    self.sayf(false, "{s} {s} start at boot", .{ p.name, if (on) "will" else "won't" });
                } else self.report(p.name, "Boot change for", outcome);
            },
        }
        self.reload();
    }

    fn report(self: *Screen, name: []const u8, word: []const u8, outcome: actions.Outcome) void {
        if (outcome.ok()) {
            self.sayf(false, "{s} {s} ({d:.1} s)", .{ word, name, @as(f64, @floatFromInt(outcome.elapsed_ms)) / 1000 });
        } else {
            const f = outcome.failures[0];
            self.sayf(true, "{s} failed: {s}: {s}", .{ name, f.container, f.message });
        }
    }

    fn draw(self: *Screen) void {
        const size = terminalSize();
        const width: usize = size[0];
        const height: usize = size[1];
        const s = self.style;
        const o = &self.frame;
        o.text("\x1b[H");
        const list = self.projects();

        // Title line: name on the left, totals on the right.
        var running: usize = 0;
        var memory: u64 = 0;
        for (list) |p| {
            running += @intFromBool(p.runningCount() > 0);
            memory += p.memory() orelse 0;
        }
        var mem_buf: [16]u8 = undefined;
        var right_buf: [64]u8 = undefined;
        const right = std.fmt.bufPrint(&right_buf, "{d} of {d} running  {s}", .{ running, list.len, out.megabytes(&mem_buf, memory) }) catch "";
        o.print(" {s}berth{s}", .{ s.on("\x1b[1m"), s.off() });
        pad(o, width, 6 + right.len + 1);
        o.print("{s}{s}{s} \x1b[K\r\n\x1b[K\r\n", .{ s.on("\x1b[2m"), right, s.off() });

        var name_w: usize = 7;
        for (list) |p| name_w = @max(name_w, p.name.len);
        name_w = @min(name_w, @max(width, 40) - 38);
        o.print("{s}   {s:<[2]}  {3s:<8} {4s:>7} {5s:>8}  {6s}{7s}\x1b[K\r\n", .{ s.on("\x1b[2m"), "PROJECT", name_w, "STATE", "RUNNING", "MEMORY", "BOOT", s.off() });

        // Rows for projects: what is left after the header (3), the detail box and the footer (3).
        const selected_containers = if (list.len > 0) list[self.selected].containers.len else 0;
        const detail_rows = @min(selected_containers + 2, 10);
        const room = if (height > 6 + detail_rows) height - 6 - detail_rows else @max(height, 7) - 6;
        if (self.selected < self.top) self.top = self.selected;
        if (self.selected >= self.top + room) self.top = self.selected + 1 - room;
        if (list.len == 0) {
            o.text("   No containers yet. Create them with docker compose up or docker run.\x1b[K\r\n");
        }
        var shown: usize = 0;
        var i = self.top;
        while (i < list.len and shown < room) : ({
            i += 1;
            shown += 1;
        }) {
            const p = list[i];
            const here = i == self.selected;
            var count_buf: [16]u8 = undefined;
            var m_buf: [16]u8 = undefined;
            const count = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ p.runningCount(), p.containers.len }) catch "?";
            const state = p.state();
            const tint = if (std.mem.eql(u8, state, "running")) "\x1b[32m" else if (std.mem.eql(u8, state, "partial")) "\x1b[33m" else "\x1b[2m";
            o.text(if (here) "\x1b[7m > " else "   ");
            o.print("{s:<[1]}  ", .{ out.clip(p.name, name_w), name_w });
            if (!here) o.text(s.on(tint));
            o.print("{s:<8}", .{state});
            if (!here) o.text(s.off());
            o.print(" {s:>7} {s:>8}  {s:<4}", .{ count, out.megabytes(&m_buf, p.memory()), p.boot().word() });
            pad(o, width, 3 + name_w + 2 + 8 + 8 + 9 + 2 + 4);
            o.text("\x1b[0m\x1b[K\r\n");
        }

        // The chosen project's containers.
        o.text("\x1b[K\r\n");
        if (list.len > 0) {
            const p = list[self.selected];
            o.print("{s}   {s}{s}\x1b[K\r\n", .{ s.on("\x1b[2m"), if (p.loose) "container" else "containers", s.off() });
            for (p.containers, 0..) |c, n| {
                if (n + 2 >= detail_rows) {
                    o.print("{s}   ...and {d} more{s}\x1b[K\r\n", .{ s.on("\x1b[2m"), p.containers.len - n, s.off() });
                    break;
                }
                var m_buf: [16]u8 = undefined;
                const health = c.health orelse "";
                const c_w = @min(@max(width, 50) - 45, 40);
                o.print("   {s:<[1]}  {2s:<10} {3s:<10} {4s:>8}  {5s}\x1b[K\r\n", .{ out.clip(c.name, c_w), c_w, out.clip(c.state, 10), out.clip(health, 10), if (c.running()) out.megabytes(&m_buf, c.memory) else "", c.policy });
            }
        }

        // Clear down to the footer, then message and keys on the last two lines.
        o.text("\x1b[J");
        o.print("\x1b[{d};1H", .{@max(height, 2) - 1});
        if (self.message_len > 0) {
            o.print(" {s}{s}{s}", .{ s.on(if (self.message_bad) "\x1b[31m" else "\x1b[36m"), out.clip(self.message[0..self.message_len], width -| 2), s.off() });
        }
        o.text("\x1b[K\r\n");
        o.print("{s} \u{2191}\u{2193} move   enter start/stop   b boot on/off   r refresh   q quit{s}\x1b[K", .{ s.on("\x1b[2m"), s.off() });
        o.flush(1);
    }
};

fn pad(o: *out.Buf, width: usize, used: usize) void {
    var n = width -| used;
    while (n > 0) : (n -= 1) o.text(" ");
}

/// Columns, rows.
fn terminalSize() [2]u16 {
    var ws: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.col > 0 and ws.row > 0) {
        return .{ ws.col, ws.row };
    }
    return .{ 80, 24 };
}

pub fn run(client: docker.Client, no_color: bool) Result {
    const gpa = std.heap.page_allocator;
    var screen: Screen = .{
        .gpa = gpa,
        .client = client,
        .style = .{ .color = !no_color },
        .arena = std.heap.ArenaAllocator.init(gpa),
        .frame = .{ .gpa = gpa },
    };
    defer screen.arena.deinit();
    defer screen.frame.list.deinit(gpa);

    screen.reload();
    if (!screen.reachable) return .unreachable_docker;
    screen.remember();

    var original: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(0, &original)) != .SUCCESS) return .failed;
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    // Ctrl+C arrives as a key, so quitting always puts the terminal back.
    raw.lflag.ISIG = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(linux.V.MIN)] = 1;
    raw.cc[@backingInt(linux.V.TIME)] = 0;
    if (linux.errno(linux.tcsetattr(0, .NOW, &raw)) != .SUCCESS) return .failed;
    defer _ = linux.tcsetattr(0, .NOW, &original);

    const act: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.HUP, &act, null);

    // Alternate screen, cursor hidden; both undone on the way out.
    out.writeAll(1, "\x1b[?1049h\x1b[?25l\x1b[2J");
    defer out.writeAll(1, "\x1b[?25h\x1b[?1049l");

    while (!quit_signal.load(.acquire)) {
        screen.draw();
        var fds = [_]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }};
        const wait: i32 = @intCast(@min(reload_ms, reload_ms -| (actions.now() - screen.loaded_at)) + 1);
        const ready = linux.poll(&fds, 1, wait);
        if (linux.errno(ready) == .SUCCESS and ready > 0) {
            if (fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0) break;
            var buf: [64]u8 = undefined;
            const n = linux.read(0, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            switch (keyOf(buf[0..n])) {
                .quit => break,
                .up => screen.move(false),
                .down => screen.move(true),
                .toggle => screen.act(.toggle),
                .boot => screen.act(.boot),
                .refresh => {
                    screen.message_len = 0;
                    screen.reload();
                },
                .none => {},
            }
        }
        if (actions.now() - screen.loaded_at >= reload_ms) screen.reload();
    }
    return .ok;
}

const Key = enum { quit, up, down, toggle, boot, refresh, none };

fn keyOf(bytes: []const u8) Key {
    if (bytes.len == 0) return .none;
    if (std.mem.eql(u8, bytes, "\x1b")) return .quit;
    if (std.mem.startsWith(u8, bytes, "\x1b[A") or std.mem.startsWith(u8, bytes, "\x1bOA")) return .up;
    if (std.mem.startsWith(u8, bytes, "\x1b[B") or std.mem.startsWith(u8, bytes, "\x1bOB")) return .down;
    if (bytes[0] == 0x1b) return .none;
    return switch (bytes[0]) {
        'q', 'Q', 3, 4 => .quit,
        'k', 'K' => .up,
        'j', 'J' => .down,
        '\r', '\n', ' ' => .toggle,
        'b', 'B' => .boot,
        'r', 'R' => .refresh,
        else => .none,
    };
}

test "keys" {
    try std.testing.expectEqual(Key.quit, keyOf("\x1b"));
    try std.testing.expectEqual(Key.quit, keyOf("q"));
    try std.testing.expectEqual(Key.quit, keyOf("\x03"));
    try std.testing.expectEqual(Key.up, keyOf("\x1b[A"));
    try std.testing.expectEqual(Key.down, keyOf("\x1bOB"));
    try std.testing.expectEqual(Key.none, keyOf("\x1b[C"));
    try std.testing.expectEqual(Key.toggle, keyOf("\r"));
    try std.testing.expectEqual(Key.boot, keyOf("b"));
    try std.testing.expectEqual(Key.none, keyOf(""));
}
