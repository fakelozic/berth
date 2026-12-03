//! The TUI: one screen, the projects on top, the chosen project's containers below.
//! Data reloads every 2 s; a start or stop runs while the screen says what it is doing.
//! Every row is cut to the window and line wrap is off, so no window size can scramble it.

const std = @import("std");
const linux = std.os.linux;
const docker = @import("docker.zig");
const model = @import("model.zig");
const actions = @import("actions.zig");
const out = @import("out.zig");
const service = @import("service.zig");

pub const Result = enum { ok, unreachable_docker, failed };

const reload_ms: u64 = 2000;
/// How long the question to stop Docker must be on screen before y answers it.
const confirm_delay_ms: u64 = 400;
/// A full container list is costly for Docker (see model.Listing). It is redone when Docker
/// says a container was created, removed or renamed, on r, when a lookup fails, and at
/// least this often in case the event stream missed something.
const relist_ms: u64 = 60_000;
/// Docker's event stream, only container create, destroy and rename.
const events_path = "/events?filters=%7B%22type%22%3A%5B%22container%22%5D%2C%22event%22%3A%5B%22create%22%2C%22destroy%22%2C%22rename%22%5D%7D";

var quit_signal = std.atomic.Value(bool).init(false);

/// SIGTERM, SIGHUP and SIGINT: leave cleanly, giving up any Docker wait at once.
fn onSignal(_: linux.SIG) callconv(.c) void {
    quit_signal.store(true, .release);
    docker.cancel.store(true, .release);
}

pub fn canRun() bool {
    return isTerminal(0) and isTerminal(1);
}

fn isTerminal(fd: i32) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

/// Columns besides the name: cursor(3) "  " STATE(8) " " UP(7) " " MEMORY(8) "  " BOOT(7).
const fixed_cols = 3 + 2 + 8 + 1 + 7 + 1 + 8 + 2 + 7;
const min_name = 7;
/// Smallest window the full screen fits in, from the columns themselves; smaller gets a note.
const min_width = fixed_cols + min_name;
/// Title (2), header (1), one project row, message and keys (2).
const min_height = 6;

/// Whether the terminal is in raw mode on the alternate screen, and how it was before.
var active = std.atomic.Value(bool).init(false);
var saved: linux.termios = undefined;
/// The TUI's terminal mode, kept so an action can let Ctrl+C through as a signal and back.
var raw_mode: linux.termios = undefined;

/// While an action runs, Ctrl+C is a signal again, so it cancels at once instead of waiting
/// in the input (where the flush after the action would drop it). Ctrl+\ and Ctrl+Z stay off.
fn ctrlCSignals(on: bool) void {
    var mode = raw_mode;
    mode.lflag.ISIG = on;
    // Ctrl+C whatever the terminal had it set to (stty intr may have moved or removed it).
    mode.cc[@backingInt(linux.V.INTR)] = 3;
    mode.cc[@backingInt(linux.V.QUIT)] = 0;
    mode.cc[@backingInt(linux.V.SUSP)] = 0;
    _ = linux.tcsetattr(0, .NOW, &mode);
}

/// Leaves the TUI's screen for the shell's, in the shell's terminal mode, so systemctl can ask
/// for a password; `resumeScreen` comes back.
fn suspendScreen() void {
    _ = out.writeAll(1, "\x1b[0m\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[?1049l");
    // The shell's mode, so the prompt reads a line and Ctrl+C cancels it; but Ctrl+\ and
    // Ctrl+Z stay off, so neither kills nor stops berth with its screen half put away.
    var mode = saved;
    mode.cc[@backingInt(linux.V.QUIT)] = 0;
    mode.cc[@backingInt(linux.V.SUSP)] = 0;
    _ = linux.tcsetattr(0, .NOW, &mode);
}

fn resumeScreen() void {
    _ = linux.tcsetattr(0, .NOW, &raw_mode);
    _ = out.writeAll(1, "\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[?2004h\x1b[2J");
}

/// Puts the terminal back: used on every normal exit and by the panic handler, so even a bug
/// never leaves the shell in raw mode on the alternate screen.
pub fn restore() void {
    if (!active.swap(false, .acq_rel)) return;
    _ = out.writeAll(1, "\x1b[0m\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[?1049l");
    _ = linux.tcsetattr(0, .NOW, &saved);
}

/// A project's whole identity, copied out of the snapshot (which each reload frees).
const Key = struct {
    loose: bool,
    text: []u8,

    fn of(gpa: std.mem.Allocator, p: model.Project) ?Key {
        return .{ .loose = p.loose, .text = gpa.dupe(u8, p.identity()) catch return null };
    }

    fn is(self: Key, p: model.Project) bool {
        return self.loose == p.loose and std.mem.eql(u8, self.text, p.identity());
    }

    fn same(self: Key, other: Key) bool {
        return self.loose == other.loose and std.mem.eql(u8, self.text, other.text);
    }
};

/// Replaces the key in `slot`, freeing the old one.
fn setKey(gpa: std.mem.Allocator, slot: *?Key, p: ?model.Project) void {
    if (slot.*) |old| gpa.free(old.text);
    slot.* = if (p) |project| Key.of(gpa, project) else null;
}

const Screen = struct {
    gpa: std.mem.Allocator,
    client: docker.Client,
    color: bool,
    arena: std.heap.ArenaAllocator,
    snap: ?model.Snapshot = null,
    /// The last container list, kept across refreshes in its own arena.
    list_arena: std.heap.ArenaAllocator,
    listing: ?model.Listing = null,
    listed_at: u64 = 0,
    /// List again at the next reload.
    relist: bool = true,
    /// Docker's event stream, when connected.
    events: ?i32 = null,
    /// The selected project's identity (a loose container's ID, or a project's name), so the
    /// cursor stays on the same thing when the list changes, even when a namesake appears.
    /// When that project goes away, the key stays as it was and no longer matches any row:
    /// nothing is chosen until the person moves.
    selected_key: ?Key = null,
    selected: usize = 0,
    /// What the highlighted row was at the last full draw, and the window size it was drawn
    /// for. Enter, x and b act only when the selection is still exactly that: never on a row
    /// the person has not seen highlighted.
    shown_key: ?Key = null,
    shown_size: [2]u16 = .{ 0, 0 },
    /// Set by each reload: input that came in meanwhile was typed at the old screen, so it is
    /// read (moves count, actions do not) before the new data is drawn.
    stale: bool = false,
    top: usize = 0,
    message: [256]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    loaded_at: u64 = 0,
    reachable: bool = true,
    /// Docker's own service, as systemd last said; asked again only when Docker comes or goes,
    /// after d, and on r (it runs systemctl, so not every reload).
    daemon_arena: std.heap.ArenaAllocator,
    daemon: ?service.Status = null,
    daemon_memory: ?u64 = null,
    /// Whether this is the system's Docker (no DOCKER_HOST elsewhere): only then does d act.
    system_docker: bool = true,
    /// d asks; y, once the whole question was on screen in this window size, stops Docker.
    confirm_stop: bool = false,
    confirm_shown: bool = false,
    confirm_size: [2]u16 = .{ 0, 0 },
    confirm_at: u64 = 0,
    /// Whether systemd was asked about Docker's service yet: where it cannot answer (no
    /// systemd), asking again every reload would only cost.
    daemon_tried: bool = false,
    frame: out.Buf,

    fn on(self: *Screen, code: []const u8) []const u8 {
        return if (self.color) code else "";
    }

    fn off(self: *Screen) []const u8 {
        return if (self.color) "\x1b[0m" else "";
    }

    fn reload(self: *Screen) void {
        // Whatever was drawn showed the old data: nothing acts until the new data is shown.
        self.forgetShown();
        self.stale = true;
        _ = self.arena.reset(.retain_capacity);
        const was = self.reachable;
        self.snap = blk: {
            // Docker was away: it may be a different version now.
            if (!was) self.client.negotiate(self.arena.allocator()) catch |e| break :blk self.failed(e, was);
            break :blk self.fetch() catch |e| self.failed(e, was);
        };
        if (self.snap != null) {
            self.reachable = true;
            if (!was or !self.daemon_tried) self.refreshDaemon();
        }
        self.daemon_memory = if (self.daemon) |d| d.memoryNow() else null;
        self.loaded_at = docker.now();
        self.findSelected();
    }

    fn failed(self: *Screen, e: docker.Error, was: bool) ?model.Snapshot {
        self.reachable = e != error.DockerUnreachable;
        // Whatever went wrong, start from a fresh list next time.
        self.relist = true;
        if (!self.reachable and (was or !self.daemon_tried)) self.refreshDaemon();
        // Docker being off (or masked) is said on the screen itself, not as an error.
        if (e != error.Cancelled and !(!self.reachable and self.daemonExplains()))
            self.say(if (self.reachable) docker.describe(e) else self.unreachableText(), true);
        return null;
    }

    fn refreshDaemon(self: *Screen) void {
        // Another Docker (DOCKER_HOST): its service is not docker.service; say nothing of it.
        if (!self.system_docker) return;
        self.daemon_tried = true;
        const was: ?service.State = if (self.daemon) |d| d.state else null;
        _ = self.daemon_arena.reset(.retain_capacity);
        self.daemon = service.status(self.daemon_arena.allocator()) catch null;
        const now_state: ?service.State = if (self.daemon) |d| d.state else null;
        // The question was about the Docker that was: it no longer holds.
        if (was != now_state) self.cancelConfirm();
    }

    /// Docker's service is down, or on its way up or down.
    fn dockerOff(self: *Screen) bool {
        const d = self.daemon orelse return false;
        return d.state.off();
    }

    /// The service's state alone says why Docker cannot be reached: the screen shows it.
    fn daemonExplains(self: *Screen) bool {
        const d = self.daemon orelse return false;
        return d.state.off() or d.state == .masked;
    }

    /// Why Docker cannot be reached, as far as berth can tell.
    fn unreachableText(self: *Screen) []const u8 {
        const d = self.daemon orelse return "Cannot reach Docker. Is it running?";
        return switch (d.state) {
            .running, .on_demand => "Docker runs, but its socket refused berth. Are you in the docker group?",
            else => "Cannot reach Docker. Is it running?",
        };
    }

    /// Lists only when needed; otherwise looks up the containers already known, which costs
    /// Docker next to nothing. A container that no longer answers means the list is old.
    fn fetch(self: *Screen) docker.Error!model.Snapshot {
        const due = self.listing == null or self.relist or docker.now() - self.listed_at >= relist_ms;
        if (!due) {
            const snap = try model.build(self.arena.allocator(), self.client, self.listing.?);
            if (snap.complete) return snap;
            _ = self.arena.reset(.retain_capacity);
        }
        if (self.events == null) self.events = self.client.send("GET", events_path, null) catch null;
        _ = self.list_arena.reset(.retain_capacity);
        self.listing = null;
        self.listing = try model.listAll(self.list_arena.allocator(), self.client);
        self.listed_at = docker.now();
        self.relist = false;
        return model.build(self.arena.allocator(), self.client, self.listing.?);
    }

    /// Reads what Docker sent on the event stream. Anything at all means a container came,
    /// went or was renamed (the stream carries nothing else; its first bytes are the reply
    /// head, which costs one extra list).
    fn eventsReady(self: *Screen) void {
        const fd = self.events orelse return;
        var sink: [4096]u8 = undefined;
        const n = linux.read(fd, &sink, sink.len);
        if (linux.errno(n) == .AGAIN) return;
        if (linux.errno(n) != .SUCCESS or n == 0) {
            _ = linux.close(fd);
            self.events = null;
        }
        self.relist = true;
        self.reload();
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
        const key = self.selected_key orelse {
            self.selected = @min(self.selected, list.len - 1);
            self.remember();
            return;
        };
        for (list, 0..) |p, i| if (key.is(p)) {
            self.selected = i;
            return;
        };
        // Gone: keep the cursor where it was, but chosen is nothing until the person moves.
        self.selected = @min(self.selected, list.len - 1);
    }

    fn remember(self: *Screen) void {
        const list = self.projects();
        if (list.len == 0) return;
        setKey(self.gpa, &self.selected_key, list[self.selected]);
    }

    fn forgetShown(self: *Screen) void {
        setKey(self.gpa, &self.shown_key, null);
    }

    /// The selection is the row that was highlighted on screen at the last full draw, in a
    /// window that has not changed size since (a resize can hide it, or show the note instead).
    fn targetSeen(self: *Screen) bool {
        const shown = self.shown_key orelse return false;
        const chosen = self.selected_key orelse return false;
        const list = self.projects();
        if (list.len == 0) return false;
        const size = terminalSize();
        if (size[0] != self.shown_size[0] or size[1] != self.shown_size[1]) return false;
        return shown.is(list[self.selected]) and shown.same(chosen) and chosen.is(list[self.selected]);
    }

    fn move(self: *Screen, down: bool) void {
        const list = self.projects();
        if (list.len == 0) return;
        if (down and self.selected + 1 < list.len) self.selected += 1;
        if (!down and self.selected > 0) self.selected -= 1;
        self.remember();
    }

    /// Any new message replaces the question to stop Docker, so it no longer holds either.
    fn say(self: *Screen, text: []const u8, bad: bool) void {
        self.confirm_stop = false;
        self.confirm_shown = false;
        const n = @min(text.len, self.message.len);
        @memcpy(self.message[0..n], text[0..n]);
        self.message_len = n;
        self.message_bad = bad;
    }

    fn sayf(self: *Screen, bad: bool, comptime fmt: []const u8, args: anytype) void {
        self.confirm_stop = false;
        self.confirm_shown = false;
        const text = std.fmt.bufPrint(&self.message, fmt, args) catch self.message[0..self.message.len];
        self.message_len = text.len;
        self.message_bad = bad;
    }

    fn act(self: *Screen, what: enum { toggle, stop, boot }) void {
        if (!self.targetSeen()) {
            const list = self.projects();
            if (list.len > 0 and self.selected_key != null and !self.selected_key.?.is(list[self.selected]))
                self.say("The chosen project is gone. Move to choose another.", true);
            return;
        }
        const list = self.projects();
        const p = list[self.selected];
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        switch (what) {
            .toggle, .stop => {
                // Running counts finished one-shot jobs as done, so Enter on a stack whose
                // migration ran stops it rather than running the migration again.
                const start = what == .toggle and !std.mem.eql(u8, p.state(), "running");
                if (!start and p.upCount() == 0) {
                    self.sayf(false, "{s} is already stopped", .{p.ref});
                    return;
                }
                self.sayf(false, "{s} {s}...", .{ if (start) "Starting" else "Stopping", p.ref });
                self.draw();
                ctrlCSignals(true);
                defer ctrlCSignals(false);
                const outcome = actions.run(a, self.client, p, if (start) .start else .stop) catch {
                    self.say("Out of memory", true);
                    return;
                };
                self.report(p.ref, if (start) "Started" else "Stopped", outcome);
            },
            .boot => {
                // Toggle what is configured, not what is predicted: a container that never ran
                // shows BOOT no even with always, and must still be able to go back to no.
                const on_now = !p.allPolicies("always");
                ctrlCSignals(true);
                defer ctrlCSignals(false);
                const outcome = actions.boot(a, self.client, p, on_now) catch {
                    self.say("Out of memory", true);
                    return;
                };
                var all_ran = true;
                for (p.containers) |c| all_ran = all_ran and c.started_before;
                if (!outcome.ok()) {
                    self.report(p.ref, "Boot change for", outcome);
                } else if (!on_now) {
                    self.sayf(false, "{s} won't start at boot", .{p.ref});
                } else if (all_ran) {
                    self.sayf(false, "{s} will start at boot", .{p.ref});
                } else {
                    self.sayf(false, "{s} set to start at boot, once it has run once", .{p.ref});
                }
            },
        }
        // Keys pressed while it worked would act on a screen the person has not seen yet.
        _ = linux.ioctl(0, linux.T.CFLSH, 0);
        self.reload();
    }

    /// d: start Docker when it is off; when it runs, ask first, since every container stops.
    /// Returns whether it did anything the person must see before typing on.
    fn dockerKey(self: *Screen) bool {
        // Typed at a screen that no longer shows what is: what d would do may have changed.
        if (self.stale) return false;
        if (!self.system_docker) {
            self.say("DOCKER_HOST points to another Docker: d works only on the system's docker.service", true);
            return false;
        }
        const d = self.daemon orelse {
            self.say("berth starts and stops Docker only when systemd runs it (docker.service)", true);
            return false;
        };
        switch (d.state) {
            .missing, .broken => {
                self.say("berth starts and stops Docker only when systemd runs it (docker.service)", true);
                return false;
            },
            .masked => {
                self.say("docker.service is masked: unmask it with systemctl first", true);
                return false;
            },
            else => {},
        }
        if (!self.reachable and d.state.startable()) {
            self.dockerChange(.start);
            return true;
        }
        if (d.state == .starting or d.state == .stopping) {
            self.sayf(false, "Docker is {s}; wait a moment", .{d.state.word()});
            return false;
        }
        if (!self.reachable) {
            self.say(self.unreachableText(), true);
            return false;
        }
        var up: usize = 0;
        for (self.projects()) |p| up += p.upCount();
        if (up > 0) {
            self.sayf(false, "Stop Docker and its {d} running container{s}? y stops it, any other key keeps it", .{ up, if (up == 1) "" else "s" });
        } else {
            self.say("Stop Docker? y stops it, any other key keeps it", false);
        }
        // After the message: `say` clears the question.
        self.confirm_stop = true;
        self.confirm_shown = false;
        return true;
    }

    /// y: the answer to the question d asked, if the person saw all of it, in this window.
    fn confirmKey(self: *Screen) bool {
        if (!self.confirm_stop) return false;
        // On screen, whole, in this window, and long enough to have been read: not a y that
        // came in the same rush of input as the d.
        const seen = self.confirm_shown and std.mem.eql(u16, &terminalSize(), &self.confirm_size) and
            docker.now() -| self.confirm_at >= confirm_delay_ms;
        self.cancelConfirm();
        if (!seen) return false;
        self.dockerChange(.stop);
        return true;
    }

    fn cancelConfirm(self: *Screen) void {
        if (!self.confirm_stop) return;
        self.confirm_stop = false;
        self.confirm_shown = false;
        self.message_len = 0;
    }

    fn dockerChange(self: *Screen, what: service.Change) void {
        const starting = what == .start;
        self.say(if (starting) "Starting Docker..." else "Stopping Docker...", false);
        self.draw();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        // Ctrl+C stays a plain key here: once systemd has the job it finishes it anyway, so
        // stopping systemctl would only hide what happens. At a password prompt Ctrl+C does
        // reach systemctl (and cancels), and berth ignores it meanwhile.
        const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        var before: linux.Sigaction = undefined;
        _ = linux.sigaction(.INT, &ignore, &before);
        defer _ = linux.sigaction(.INT, &before, null);
        var result = service.change(a, what, .quiet) catch |e| failedChange(e);
        if (result.needs_password) {
            suspendScreen();
            _ = out.writeAll(1, if (starting) "berth: systemd wants your password to start Docker.\n" else "berth: systemd wants your password to stop Docker.\n");
            result = service.change(a, what, .ask) catch |e| failedChange(e);
            resumeScreen();
        }
        // Keys pressed meanwhile were typed at a screen that is about to change.
        _ = linux.ioctl(0, linux.T.CFLSH, 0);
        if (!result.ok) {
            self.sayf(true, "Docker {s} failed: {s}", .{ if (starting) "start" else "stop", result.message });
        } else if (!result.changed) {
            // (A failure above may still have changed something; the reload shows what.)
            self.say(if (starting) "Docker is already running" else "Docker is already stopped", false);
        } else {
            self.sayf(false, "{s} Docker ({d:.1} s)", .{ if (starting) "Started" else "Stopped", @as(f64, @floatFromInt(result.elapsed_ms)) / 1000 });
        }
        self.refreshDaemon();
        self.relist = true;
        // Treat Docker as just come or gone, so the version is asked again.
        self.reachable = !starting;
        self.reload();
    }

    fn failedChange(e: service.Error) service.Result {
        return .{ .ok = false, .message = switch (e) {
            error.OutOfMemory => "out of memory",
            error.Cancelled => "cancelled",
            error.NoSystemctl => "systemctl could not be run",
        } };
    }

    fn report(self: *Screen, ref: []const u8, word: []const u8, outcome: actions.Outcome) void {
        if (outcome.ok()) {
            self.sayf(false, "{s} {s} ({d:.1} s)", .{ word, ref, @as(f64, @floatFromInt(outcome.elapsed_ms)) / 1000 });
        } else {
            const f = outcome.failures[0];
            self.sayf(true, "{s} failed: {s} {s}", .{ ref, f.container, f.message });
        }
    }

    /// One screen line, cut to the window by what is visible: colour codes take no columns.
    fn line(self: *Screen, width: usize, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        self.frame.text(out.clipVisible(text, width));
        self.frame.text("\x1b[0m\x1b[K\r\n");
    }

    fn draw(self: *Screen) void {
        const size = terminalSize();
        const width: usize = size[0];
        const height: usize = size[1];
        const o = &self.frame;
        o.text("\x1b[H");
        if (width < min_width or height < min_height) {
            self.forgetShown();
            self.confirm_shown = false;
            var note: [64]u8 = undefined;
            o.text(out.clipVisible(std.fmt.bufPrint(&note, "berth: make the window bigger ({d}x{d}). q quits", .{ min_width, min_height }) catch "", width));
            o.text("\x1b[K\x1b[J");
            o.flush(1);
            return;
        }
        const list = self.projects();

        // Title: name on the left, totals on the right.
        var up: usize = 0;
        var memory: u64 = 0;
        var partial = false;
        for (list) |p| {
            up += @intFromBool(p.upCount() > 0);
            if (p.upCount() == 0) continue;
            if (p.memory()) |m| memory += m else partial = true;
        }
        var mem_buf: [16]u8 = undefined;
        var right_buf: [64]u8 = undefined;
        // When the kernel would not say for some project, the sum is a floor, and says so.
        var daemon_buf: [16]u8 = undefined;
        const right = if (!self.reachable and self.daemonExplains())
            "Docker is off"
        else if (self.daemon_memory) |dm|
            std.fmt.bufPrint(&right_buf, "{d} of {d} running  {s}{s}   Docker {s}", .{ up, list.len, if (partial) "at least " else "", out.megabytes(&mem_buf, memory), out.megabytes(&daemon_buf, dm) }) catch ""
        else
            std.fmt.bufPrint(&right_buf, "{d} of {d} running  {s}{s}", .{ up, list.len, if (partial) "at least " else "", out.megabytes(&mem_buf, memory) }) catch "";
        o.print(" {s}berth{s}", .{ self.on("\x1b[1m"), self.off() });
        pad(o, width -| (6 + right.len + 1));
        o.print("{s}{s}{s}\x1b[K\r\n\x1b[K\r\n", .{ self.on("\x1b[2m"), right, self.off() });

        var name_w: usize = 7;
        for (list) |p| name_w = @max(name_w, p.ref.len);
        name_w = std.math.clamp(name_w, min_name, @max(min_name, @min(40, width - fixed_cols)));
        self.line(width, "{s}   {s:<[2]}  {3s:<8} {4s:>7} {5s:>8}  {6s:<7}{7s}", .{ self.on("\x1b[2m"), "PROJECT", name_w, "STATE", "UP", "MEMORY", "BOOT", self.off() });

        // Rows: title (2) + header (1) + message and keys (2) are fixed. Projects get at least
        // 3 rows (or all of them); the container box gets what is left, if it is worth showing.
        const fixed_rows = 5;
        const body = height - fixed_rows;
        const want_detail = if (list.len > 0) @min(list[self.selected].containers.len + 2, 10) else 0;
        const room = std.math.clamp(@max(@min(list.len, 3), body -| want_detail), 1, body);
        const detail_rows = if (body - room >= 3) @min(want_detail, body - room) else 0;

        if (self.selected < self.top) self.top = self.selected;
        if (room > 0 and self.selected >= self.top + room) self.top = self.selected + 1 - room;
        var used: usize = 0;
        if (list.len == 0) {
            const d_state: ?service.State = if (self.daemon) |d| d.state else null;
            if (!self.reachable and d_state != null and d_state.?.startable()) {
                self.line(width, "   Docker is not running. Press d to start it.", .{});
            } else if (!self.reachable and d_state != null and (d_state.? == .starting or d_state.? == .stopping)) {
                self.line(width, "   Docker is {s}.", .{d_state.?.word()});
            } else if (!self.reachable and d_state == .masked) {
                self.line(width, "   docker.service is masked: systemd will not start Docker.", .{});
            } else if (!self.reachable) {
                self.line(width, "   Cannot reach Docker.", .{});
            } else {
                self.line(width, "   No containers yet. Create them with docker compose up or docker run.", .{});
            }
            used += 1;
        }
        var highlighted = false;
        var i = self.top;
        while (i < list.len and used < room) : (i += 1) {
            const p = list[i];
            const here = i == self.selected;
            var count_buf: [16]u8 = undefined;
            var m_buf: [16]u8 = undefined;
            const count = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ p.upCount(), p.containers.len }) catch "?";
            const memory_text = if (p.upCount() == 0) "-" else out.megabytes(&m_buf, p.memory());
            const state = p.state();
            const tint = if (here) "" else if (std.mem.eql(u8, state, "running")) self.on("\x1b[32m") else if (std.mem.eql(u8, state, "partial")) self.on("\x1b[33m") else self.on("\x1b[2m");
            var row: [512]u8 = undefined;
            const label = out.fitBytes(p.ref, name_w, 192);
            var gap: [256]u8 = @splat(' ');
            const text = std.fmt.bufPrint(&row, "{s}{s}{s}  {s}{s:<8}{s} {s:>7} {s:>8}  {s:<7}", .{
                if (here) " > " else "   ", label.text, gap[0..@min(gap.len, name_w - label.cells)], tint, state, if (here) "" else self.off(), count, memory_text, p.boot().word(),
            }) catch "";
            if (here and text.len > 0) highlighted = true;
            o.text(if (here) "\x1b[7m" else "");
            o.text(text);
            if (here) pad(o, width -| (fixed_cols + name_w));
            o.text("\x1b[0m\x1b[K\r\n");
            used += 1;
        }

        // The chosen project's containers.
        if (detail_rows >= 3 and list.len > 0) {
            const p = list[self.selected];
            self.line(width, "", .{});
            self.line(width, "{s}   {s}{s}", .{ self.on("\x1b[2m"), if (p.loose) "container" else "containers", self.off() });
            var longest: usize = 4;
            for (p.containers) |c| longest = @max(longest, out.fit(c.name, 1000).cells);
            const c_w = @min(longest, 40, @max(4, width -| 50));
            const slots = detail_rows - 2;
            for (p.containers, 0..) |c, n| {
                if (n + 1 == slots and p.containers.len > slots) {
                    self.line(width, "{s}   ...and {d} more{s}", .{ self.on("\x1b[2m"), p.containers.len - n, self.off() });
                    break;
                }
                var m_buf: [16]u8 = undefined;
                const label = out.fit(c.name, c_w);
                var gap: [64]u8 = @splat(' ');
                self.line(width, "   {s}{s}  {s:<10} {s:<9} {s:>8}  {s}", .{
                    label.text, gap[0..@min(gap.len, c_w - label.cells)], out.clipVisible(c.state, 10), out.clipVisible(c.health orelse "", 9), if (c.up()) out.megabytes(&m_buf, c.memory) else "", out.clipVisible(c.policy orelse "?", 16),
                });
            }
        }

        // Clear down to the footer, then the message and keys on the last two lines.
        o.text("\x1b[J");
        o.print("\x1b[{d};1H", .{height - 1});
        if (self.message_len > 0) {
            o.print(" {s}{s}{s}", .{ self.on(if (self.message_bad) "\x1b[31m" else "\x1b[36m"), out.clipVisible(self.message[0..self.message_len], width - 2), self.off() });
        }
        o.text("\x1b[K\r\n");
        const keys = if (width >= 84) " \u{2191}\u{2193} move   enter start/stop   x stop   b boot on/off   d docker   r refresh   q quit" else " \u{2191}\u{2193} enter x b d r q";
        o.print("{s}{s}{s}\x1b[K", .{ self.on("\x1b[2m"), keys, self.off() });
        o.flush(1);
        // Only now has the person seen which row is highlighted.
        // Only if the highlighted row really was drawn.
        setKey(self.gpa, &self.shown_key, if (highlighted) list[self.selected] else null);
        self.shown_size = size;
        // The question to stop Docker is on screen now, if all of it fit: y answers it.
        if (self.confirm_stop and !self.confirm_shown and out.fit(self.message[0..self.message_len], 10_000).cells <= width - 2) {
            self.confirm_shown = true;
            self.confirm_size = size;
            self.confirm_at = docker.now();
        }
    }
};

fn pad(o: *out.Buf, n: usize) void {
    var left = n;
    while (left > 0) : (left -= 1) o.text(" ");
}

/// Columns, rows.
fn terminalSize() [2]u16 {
    var ws: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(1, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.col > 0 and ws.row > 0) {
        return .{ ws.col, ws.row };
    }
    return .{ 80, 24 };
}

pub fn run(client: docker.Client, no_color: bool, system_docker: bool) Result {
    const gpa = std.heap.page_allocator;
    var screen: Screen = .{
        .gpa = gpa,
        .client = client,
        .color = !no_color,
        .arena = std.heap.ArenaAllocator.init(gpa),
        .list_arena = std.heap.ArenaAllocator.init(gpa),
        .daemon_arena = std.heap.ArenaAllocator.init(gpa),
        .system_docker = system_docker,
        .frame = .{ .gpa = gpa },
    };
    defer screen.arena.deinit();
    defer screen.list_arena.deinit();
    defer screen.daemon_arena.deinit();
    defer if (screen.events) |fd| {
        _ = linux.close(fd);
    };
    defer screen.frame.list.deinit(gpa);

    // Handlers first: from here on, any way out goes through the restore below.
    const act: linux.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.HUP, &act, null);
    _ = linux.sigaction(.INT, &act, null);

    screen.reload();
    // Docker switched off is something the TUI can fix (d); anything else unreachable is not.
    if (!screen.reachable and !(screen.daemon != null and screen.daemon.?.state.off())) return .unreachable_docker;
    screen.remember();

    if (linux.errno(linux.tcgetattr(0, &saved)) != .SUCCESS) return .failed;
    var raw = saved;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    // Ctrl+C arrives as a key, so quitting always puts the terminal back.
    raw.lflag.ISIG = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(linux.V.MIN)] = 1;
    raw.cc[@backingInt(linux.V.TIME)] = 0;
    raw.cc[@backingInt(linux.V.QUIT)] = 0;
    raw.cc[@backingInt(linux.V.SUSP)] = 0;
    raw_mode = raw;
    if (linux.errno(linux.tcsetattr(0, .NOW, &raw)) != .SUCCESS) return .failed;
    // Alternate screen, cursor hidden, line wrap off; `restore` undoes all of it.
    active.store(true, .release);
    defer restore();
    // Bracketed paste on: a paste arrives marked, and none of it is taken as keys.
    _ = out.writeAll(1, "\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[?2004h\x1b[2J");

    // Input is kept across reads only for the start of a key that was cut in two (an arrow's
    // ESC [ in one read, its letter in the next).
    var buf: [256]u8 = undefined;
    var have: usize = 0;
    var pasting = false;
    loop: while (!quit_signal.load(.acquire)) {
        screen.draw();
        // Keys typed in one go are one burst, however the terminal splits them: after a move,
        // whatever is already waiting is read before the next draw, so Enter, x and b in it
        // find no row the person has seen and do nothing.
        var moved = false;
        while (true) {
            if (quit_signal.load(.acquire)) break :loop;
            // After a move or a reload, whatever is already waiting is read before the next draw.
            const catch_up = moved or screen.stale;
            var fds = [_]linux.pollfd{
                .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 },
                // A negative fd is skipped by poll.
                .{ .fd = screen.events orelse -1, .events = linux.POLL.IN, .revents = 0 },
            };
            const wait: i32 = if (have > 0) 50 else if (catch_up) 0 else @intCast(@min(reload_ms, reload_ms -| (docker.now() - screen.loaded_at)) + 1);
            const ready = linux.poll(&fds, 2, wait);
            if (linux.errno(ready) == .SUCCESS and fds[1].revents != 0) {
                screen.eventsReady();
                if (fds[0].revents == 0) continue;
            }
            if (linux.errno(ready) != .SUCCESS or ready == 0) {
                if (have > 0) {
                    // The rest never came: Esc alone quits; a cut-off sequence is dropped.
                    const lone_esc = have == 1;
                    have = 0;
                    if (lone_esc) break :loop;
                    continue;
                }
                if (catch_up) {
                    screen.stale = false;
                    break;
                }
                if (docker.now() - screen.loaded_at >= reload_ms) screen.reload();
                continue;
            }
            if (fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0) break :loop;
            const n = linux.read(0, buf[have..].ptr, buf.len - have);
            if (linux.errno(n) != .SUCCESS or n == 0) break :loop;
            const total = have + n;
            have = 0;
            var acted = false;
            var at: usize = 0;
            while (at < total and !acted) {
                const key = nextKey(buf[0..total], &at);
                // A paste is text, never keys: all of it is skipped (and withdraws the question).
                if (key == .paste_start or key == .paste_end) {
                    pasting = key == .paste_start;
                    screen.cancelConfirm();
                    continue;
                }
                if (pasting) {
                    if (key != .incomplete) {
                        screen.cancelConfirm();
                        continue;
                    }
                }
                // Only y answers the question; any other key (d too) withdraws it.
                if (key != .yes and key != .incomplete) screen.cancelConfirm();
                switch (key) {
                    .incomplete => {
                        have = total - at;
                        std.mem.copyForwards(u8, buf[0..have], buf[at..total]);
                        break;
                    },
                    .quit => break :loop,
                    .up, .down => {
                        screen.move(key == .down);
                        screen.forgetShown();
                        moved = true;
                    },
                    .toggle, .stop, .boot => {
                        const armed = screen.shown_key != null;
                        screen.act(switch (key) {
                            .toggle => .toggle,
                            .stop => .stop,
                            else => .boot,
                        });
                        if (armed) {
                            // Whatever was typed before the result showed is dropped.
                            _ = linux.ioctl(0, linux.T.CFLSH, 0);
                            acted = true;
                        }
                    },
                    .yes => {
                        if (screen.confirmKey()) {
                            _ = linux.ioctl(0, linux.T.CFLSH, 0);
                            acted = true;
                        }
                    },
                    .docker => {
                        if (screen.dockerKey()) {
                            _ = linux.ioctl(0, linux.T.CFLSH, 0);
                            acted = true;
                        }
                    },
                    .refresh => {
                        screen.message_len = 0;
                        screen.relist = true;
                        screen.refreshDaemon();
                        screen.reload();
                    },
                    .none, .paste_start, .paste_end => {},
                }
            }
            if (acted) {
                have = 0;
                screen.stale = false;
                break;
            }
            if (have > 0) continue;
            if (!moved and !screen.stale) break;
        }
    }
    return .ok;
}

const Press = enum { quit, up, down, toggle, stop, boot, docker, yes, refresh, paste_start, paste_end, none, incomplete };

/// Reads one key from `bytes` at `at` and moves past it. Arrow keys are three bytes; Esc on
/// its own (nothing after it in the same read) quits.
fn nextKey(bytes: []const u8, at: *usize) Press {
    const rest = bytes[at.*..];
    if (rest.len == 0) return .none;
    if (rest[0] == 0x1b) {
        // Esc alone, or the start of a sequence whose rest may be in the next read.
        if (rest.len == 1) return .incomplete;
        if (rest[1] == 'O') {
            if (rest.len < 3) return .incomplete;
            at.* += 3;
            return switch (rest[2]) {
                'A' => .up,
                'B' => .down,
                else => .none,
            };
        }
        if (rest[1] == '[') {
            // The Linux console's F1 to F5: ESC [ [ and one letter.
            if (rest.len >= 3 and rest[2] == '[') {
                if (rest.len < 4) return .incomplete;
                at.* += 4;
                return .none;
            }
            // CSI: parameter and intermediate bytes, then one final byte (@ to ~).
            var j: usize = 2;
            while (j < rest.len and !(rest[j] >= 0x40 and rest[j] <= 0x7e)) : (j += 1) {
                if (j > 32) {
                    // Not a key anyone types: drop what is here.
                    at.* += rest.len;
                    return .none;
                }
            }
            if (j == rest.len) return .incomplete;
            at.* += j + 1;
            if (rest[j] == '~' and std.mem.eql(u8, rest[2..j], "200")) return .paste_start;
            if (rest[j] == '~' and std.mem.eql(u8, rest[2..j], "201")) return .paste_end;
            if (j == 2) return switch (rest[2]) {
                'A' => .up,
                'B' => .down,
                else => .none,
            };
            return .none;
        }
        // Alt with a key: neither the key nor Esc.
        at.* += 2;
        return .none;
    }
    at.* += 1;
    return switch (rest[0]) {
        'q', 'Q', 3, 4 => .quit,
        'k', 'K' => .up,
        'j', 'J' => .down,
        '\r', '\n', ' ' => .toggle,
        'x', 'X' => .stop,
        'b', 'B' => .boot,
        'd', 'D' => .docker,
        'y', 'Y' => .yes,
        'r', 'R' => .refresh,
        else => .none,
    };
}

fn keysOf(bytes: []const u8, into: []Press) []Press {
    var at: usize = 0;
    var n: usize = 0;
    while (at < bytes.len and n < into.len) : (n += 1) {
        into[n] = nextKey(bytes, &at);
        if (into[n] == .incomplete) return into[0 .. n + 1];
    }
    return into[0..n];
}

test "keys, one at a time and in bursts" {
    var buf: [16]Press = undefined;
    try std.testing.expectEqualSlices(Press, &.{.incomplete}, keysOf("\x1b", &buf));
    // A sequence cut by the end of a read waits for its rest; its letter is never a key.
    try std.testing.expectEqualSlices(Press, &.{ .down, .incomplete }, keysOf("j\x1b[", &buf));
    try std.testing.expectEqualSlices(Press, &.{.incomplete}, keysOf("\x1bO", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .none, .toggle }, keysOf("\x1bb\r", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .none, .down }, keysOf("\x1b[1;5Bj", &buf));
    // Linux console F2 is ESC [ [ B: one key, never b.
    try std.testing.expectEqualSlices(Press, &.{ .none, .down }, keysOf("\x1b[[Bj", &buf));
    try std.testing.expectEqualSlices(Press, &.{.incomplete}, keysOf("\x1b[[", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .down, .down, .toggle }, keysOf("jj\r", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .up, .down, .quit }, keysOf("\x1b[A\x1bOBq", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .none, .down }, keysOf("\x1b[3~j", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .none, .boot }, keysOf("\x1b[Cb", &buf));
    try std.testing.expectEqualSlices(Press, &.{.quit}, keysOf("\x03", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .docker, .docker, .yes }, keysOf("dDy", &buf));
    try std.testing.expectEqualSlices(Press, &.{ .paste_start, .docker, .yes, .paste_end, .down }, keysOf("\x1b[200~dy\x1b[201~j", &buf));
    try std.testing.expectEqualSlices(Press, &.{}, keysOf("", &buf));
}
