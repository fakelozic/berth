//! Docker itself, as the system service systemd runs: whether it is up, what it holds, and
//! starting, stopping and boot on/off for it. Changes go through systemctl, so polkit decides
//! who may make them, exactly as when you run systemctl yourself.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const docker = @import("docker.zig");

/// The environment systemctl runs with: berth's own, set by main.
pub var environ: [*:null]const ?[*:0]const u8 = &.{};

pub const State = enum {
    running,
    starting,
    stopping,
    /// Not running, but its socket is: the first request starts it.
    on_demand,
    stopped,
    failed,
    /// No docker.service: Docker is not run by systemd here.
    missing,
    /// docker.service is masked: systemd will not start it.
    masked,
    /// docker.service is there but systemd could not load it.
    broken,

    pub fn word(self: State) []const u8 {
        return switch (self) {
            .running => "running",
            .starting => "starting",
            .stopping => "stopping",
            .on_demand => "on-demand",
            .stopped => "stopped",
            .failed => "failed",
            .missing => "missing",
            .masked => "masked",
            .broken => "broken",
        };
    }

    /// Down, or on its way up or down: what the TUI shows as off.
    pub fn off(self: State) bool {
        return switch (self) {
            .stopped, .failed, .starting, .stopping => true,
            else => false,
        };
    }

    /// Down and settled: what start is for.
    pub fn startable(self: State) bool {
        return self == .stopped or self == .failed;
    }
};

pub const Boot = enum {
    yes,
    /// Only the socket starts at boot: Docker starts when something first uses it.
    on_demand,
    no,
    unknown,

    pub fn word(self: Boot) []const u8 {
        return switch (self) {
            .yes => "yes",
            .on_demand => "on-demand",
            .no => "no",
            .unknown => "unknown",
        };
    }
};

/// What systemd says about one unit.
pub const Unit = struct {
    /// LoadState: loaded, not-found, masked, error, bad-setting...
    load: []const u8 = "",
    /// ActiveState: active, inactive, activating, deactivating, failed, reloading...
    active: []const u8 = "",
    /// UnitFileState: enabled, disabled, static, masked...
    file: []const u8 = "",
    /// ControlGroup, like /system.slice/docker.service; empty while the unit is not running.
    cgroup: []const u8 = "",

    fn loaded(self: Unit) bool {
        return eql(self.load, "loaded");
    }

    fn isActive(self: Unit) bool {
        return eql(self.active, "active") or eql(self.active, "reloading") or eql(self.active, "refreshing") or
            eql(self.active, "activating") or eql(self.active, "deactivating");
    }

    /// Enabled for every boot. enabled-runtime is not: its link goes away at reboot.
    fn enabled(self: Unit) bool {
        return eql(self.file, "enabled");
    }
};

pub const unit_names = [_][]const u8{ "docker.service", "docker.socket", "containerd.service" };

pub const Status = struct {
    state: State,
    boot: Boot,
    /// docker.service, docker.socket, containerd.service.
    units: [3]Unit,

    /// Anon + shmem of dockerd and containerd now (their own cgroups, not the containers'),
    /// or null while Docker is not running. Reads two small files; asks systemd nothing.
    /// Containerd counts only while Docker runs: berth never stops it, since other things may
    /// use it, so once Docker is off its memory is not Docker's.
    pub fn memoryNow(self: Status) ?u64 {
        const d = self.units[0];
        if (!d.loaded() or !d.isActive() or d.cgroup.len == 0) return null;
        var memory = cgroupMemory(d.cgroup) orelse return null;
        const c = self.units[2];
        if (c.loaded() and c.isActive() and c.cgroup.len > 0) memory += cgroupMemory(c.cgroup) orelse 0;
        return memory;
    }
};

pub const Error = error{
    /// systemctl could not be run, or its answer made no sense.
    NoSystemctl,
    /// A signal asked berth to stop.
    Cancelled,
    OutOfMemory,
};

/// Reads the three units' state from systemd (no permission needed) and the memory of the
/// ones that run.
pub fn status(arena: Allocator) Error!Status {
    const r = try systemctl(arena, &.{ "show", "--property=LoadState,ActiveState,UnitFileState,ControlGroup", "--", unit_names[0], unit_names[1], unit_names[2] }, .quiet);
    if (r.code != 0) return error.NoSystemctl;
    return parseStatus(r.output) orelse error.NoSystemctl;
}

/// `systemctl show` output for the three units: one block each, blank lines between them, in
/// the order asked (by position, since a unit that is an alias shows its real name as Id).
pub fn parseStatus(text: []const u8) ?Status {
    var units: [3]Unit = .{ .{}, .{}, .{} };
    var n: usize = 0;
    var blocks = std.mem.splitSequence(u8, text, "\n\n");
    while (blocks.next()) |block| {
        if (std.mem.trim(u8, block, " \n").len == 0) continue;
        if (n == units.len) return null;
        var u: Unit = .{};
        var lines = std.mem.splitScalar(u8, block, '\n');
        while (lines.next()) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..eq];
            const value = line[eq + 1 ..];
            if (eql(key, "LoadState")) u.load = value;
            if (eql(key, "ActiveState")) u.active = value;
            if (eql(key, "UnitFileState")) u.file = value;
            if (eql(key, "ControlGroup")) u.cgroup = value;
        }
        if (u.load.len == 0 or u.active.len == 0) return null;
        units[n] = u;
        n += 1;
    }
    if (n != units.len) return null;
    const service = units[0];
    const socket = units[1];
    const state: State = if (eql(service.load, "not-found")) .missing else if (eql(service.load, "masked")) .masked else if (!service.loaded()) .broken else if (eql(service.active, "activating")) .starting else if (eql(service.active, "deactivating")) .stopping else if (service.isActive()) .running else if (eql(service.active, "failed")) .failed else if (socket.loaded() and socket.isActive()) .on_demand else .stopped;
    const boot: Boot = if (state == .missing or state == .broken or service.file.len == 0) .unknown else if (service.enabled()) .yes else if (socket.loaded() and socket.enabled()) .on_demand else .no;
    const s: Status = .{ .state = state, .boot = boot, .units = units };
    return s;
}

/// Anon + shmem of one cgroup, from its memory.stat.
pub fn cgroupMemory(cgroup: []const u8) ?u64 {
    if (cgroup.len == 0 or cgroup[0] != '/' or std.mem.indexOf(u8, cgroup, "..") != null) return null;
    var path: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path, "/sys/fs/cgroup{s}/memory.stat", .{cgroup}, 0) catch return null;
    var buf: [8192]u8 = undefined;
    const text = model.readFile(z, &buf) orelse return null;
    return model.parseStat(text);
}

pub const Change = enum { start, stop, boot_on, boot_off };

/// How a change went. `changed` false with `ok` means it already was so.
pub const Result = struct {
    ok: bool,
    changed: bool = false,
    /// systemd wants a password for this, and asking was not allowed.
    needs_password: bool = false,
    /// systemctl's own words when it failed, and the unit it was working on.
    message: []const u8 = "",
    unit: []const u8 = "docker.service",
    elapsed_ms: u64 = 0,
};

/// May systemctl ask for a password (on the terminal, or in a desktop dialog)? Only when a
/// person is at a terminal: commands for scripts never ask.
pub const Ask = enum { quiet, ask };

pub fn change(arena: Allocator, what: Change, ask: Ask) Error!Result {
    const before = try status(arena);
    switch (before.state) {
        .missing, .broken => return .{ .ok = false, .message = "there is no working docker.service: berth manages Docker only when systemd runs it" },
        .masked => if (what == .start) return .{ .ok = false, .message = "docker.service is masked: unmask it with systemctl first" },
        else => {},
    }
    var run: Run = .{ .arena = arena, .ask = ask, .started = now() };
    switch (what) {
        .start => {
            if (before.state == .running) return .{ .ok = true };
            // docker.service brings its socket and containerd up itself.
            try run.step(&.{ "start", "--", "docker.service" });
        },
        .stop => {
            const socket_up = before.units[1].loaded() and before.units[1].isActive();
            if (!before.units[0].isActive() and !socket_up) return .{ .ok = true };
            // One unit per call: systemd 262 sends several in one D-Bus call, which the bus
            // here refuses to anyone but root, password or not. The socket goes first: while
            // it listens, any request would start Docker again; docker.service, which requires
            // it, stops with it. Containerd stays: other things may use it.
            if (socket_up) try run.step(&.{ "stop", "--", "docker.socket" });
            const after = status(arena) catch null;
            if (after == null or after.?.units[0].isActive()) try run.step(&.{ "stop", "--", "docker.service" });
        },
        .boot_on => {
            if (before.boot == .yes) return .{ .ok = true };
            try run.step(&.{ "enable", "--", "docker.service" });
        },
        .boot_off => {
            // Unit files go in one call (one D-Bus method that takes a list), unlike jobs.
            const socket_on = before.units[1].loaded() and before.units[1].enabled();
            if (!before.units[0].enabled() and !socket_on) return .{ .ok = true };
            try run.step(if (socket_on) &.{ "disable", "--", "docker.service", "docker.socket" } else &.{ "disable", "--", "docker.service" });
        },
    }
    return run.result orelse .{ .ok = true, .changed = true, .elapsed_ms = now() - run.started };
}

/// The systemctl calls of one change, stopping at the first that fails.
const Run = struct {
    arena: Allocator,
    ask: Ask,
    started: u64,
    done: usize = 0,
    /// Set by the first failure; later steps are skipped.
    result: ?Result = null,

    fn step(self: *Run, args: []const []const u8) Error!void {
        if (self.result != null) return;
        if (docker.cancelled()) return error.Cancelled;
        const r = try systemctl(self.arena, args, self.ask);
        if (r.code == 0) {
            self.done += 1;
            return;
        }
        const message = lastLine(r.output);
        self.result = .{
            .ok = false,
            // An earlier step worked: something did change (stopping the socket stops Docker).
            .changed = self.done > 0,
            // Polkit would ask, if asking were allowed. (Other refusals, from the bus policy or
            // SELinux, say "Access denied" too, and no password helps there.)
            .needs_password = self.ask == .quiet and containsIgnoreCase(r.output, "interactive authentication"),
            // args are verb, "--", units: the first unit names the step.
            .unit = if (args.len > 2) args[2] else "docker.service",
            .message = if (message.len > 0) message else if (r.code == interrupted) "systemctl was interrupted" else "systemctl failed",
            .elapsed_ms = now() - self.started,
        };
    }
};

/// The last line with text in it, for the one-line error.
pub fn lastLine(text: []const u8) []const u8 {
    var rest = std.mem.trimEnd(u8, text, " \t\r\n");
    // systemctl ends a failure with a hint to read the logs; the line before says what failed.
    if (std.mem.lastIndexOfScalar(u8, rest, '\n')) |nl| {
        const last = rest[nl + 1 ..];
        if (std.mem.startsWith(u8, last, "See ")) rest = std.mem.trimEnd(u8, rest[0..nl], " \t\r\n");
    }
    const start = if (std.mem.lastIndexOfScalar(u8, rest, '\n')) |nl| nl + 1 else 0;
    return std.mem.trim(u8, rest[start..], " \t\r");
}

const Ran = struct { code: u8, output: []const u8 };

/// Exit code when systemctl died of a signal (Ctrl+C at the password prompt).
const interrupted: u8 = 255;

const systemctl_paths = [_][*:0]const u8{ "/usr/bin/systemctl", "/bin/systemctl" };

/// Runs systemctl and collects what it prints. Asking for a password happens on the terminal
/// (polkit's agent opens it itself) or in the desktop's own dialog, never through this output.
fn systemctl(arena: Allocator, args: []const []const u8, ask: Ask) Error!Ran {
    if (docker.cancelled()) return error.Cancelled;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(arena, "systemctl");
    if (ask == .quiet) try argv.append(arena, "--no-ask-password");
    for (args) |a| try argv.append(arena, try arena.dupeSentinel(u8, a, 0));
    try argv.append(arena, null);
    const argv_z: [*:null]const ?[*:0]const u8 = @ptrCast(argv.items.ptr);

    var pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.NoSystemctl;
    // Never 0, 1 or 2 (if berth was started with one closed): the child moves its end there.
    for (&pipe) |*fd| fd.* = aboveStdio(fd.*) orelse {
        _ = linux.close(pipe[0]);
        _ = linux.close(pipe[1]);
        return error.NoSystemctl;
    };

    // Signals wait until the child has put its own handlers back (a fresh program's), so none
    // is lost to the dispositions it inherits from berth in between.
    var hold = linux.sigemptyset();
    for (held) |sig| linux.sigaddset(&hold, sig);
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &hold, &old_mask);
    const pid_rc = linux.fork();
    if (pid_rc == 0) child(pipe[1], argv_z, ask);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
    _ = linux.close(pipe[1]);
    defer _ = linux.close(pipe[0]);
    if (linux.errno(pid_rc) != .SUCCESS) return error.NoSystemctl;
    const pid: linux.pid_t = @intCast(pid_rc);

    // Read until systemctl closes its output, in short waits so a quit signal (which sets
    // `docker.cancel`) ends it at once instead of after the job or the password prompt.
    var output: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var killed = false;
    while (true) {
        if (!killed and docker.cancelled()) {
            _ = linux.kill(pid, .TERM);
            killed = true;
        }
        var fds = [_]linux.pollfd{.{ .fd = pipe[0], .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, 250);
        if (linux.errno(ready) == .INTR or (linux.errno(ready) == .SUCCESS and ready == 0)) continue;
        if (linux.errno(ready) != .SUCCESS) break;
        const n = linux.read(pipe[0], &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => break,
        }
        if (n == 0) break;
        // A few lines are all systemctl says; past 64 KB, or without memory, the rest goes.
        if (output.items.len < 64 * 1024) output.appendSlice(arena, buf[0..n]) catch {};
    }
    // Always reaped, whatever happened above.
    var wstatus: i32 = 0;
    while (true) {
        const w = linux.wait4(pid, &wstatus, 0, null);
        if (linux.errno(w) == .INTR) continue;
        if (linux.errno(w) != .SUCCESS) return error.NoSystemctl;
        break;
    }
    if (killed) return error.Cancelled;
    const s: u32 = @bitCast(wstatus);
    if (linux.W.IFEXITED(s)) {
        const code = linux.W.EXITSTATUS(s);
        // 127: no systemctl at either place.
        if (code == 127 and output.items.len == 0) return error.NoSystemctl;
        return .{ .code = code, .output = output.items };
    }
    return .{ .code = interrupted, .output = output.items };
}

/// The signals berth handles or ignores, which the child resets before it runs systemctl.
const held = [_]linux.SIG{ .PIPE, .INT, .TERM, .HUP, .QUIT, .TSTP };

/// `fd`, or a close-on-exec copy of it at 3 or above (closing the original).
fn aboveStdio(fd: i32) ?i32 {
    if (fd > 2) return fd;
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
    _ = linux.close(fd);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// In the forked child: output into the pipe, signals as a fresh program expects, then exec.
/// The pipe's end is above 2, so each dup2 makes a new descriptor without close-on-exec.
fn child(out_fd: i32, argv: [*:null]const ?[*:0]const u8, ask: Ask) noreturn {
    if (linux.errno(linux.dup2(out_fd, 1)) != .SUCCESS) linux.exit_group(126);
    if (linux.errno(linux.dup2(out_fd, 2)) != .SUCCESS) linux.exit_group(126);
    if (ask == .quiet) {
        // Never a terminal to read from: nothing can be asked.
        const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(null_rc) != .SUCCESS) linux.exit_group(126);
        const null_fd: i32 = @intCast(null_rc);
        if (null_fd == 0) {
            _ = linux.fcntl(0, linux.F.SETFD, 0);
        } else if (linux.errno(linux.dup2(null_fd, 0)) != .SUCCESS) linux.exit_group(126);
    }
    // berth ignores SIGPIPE and catches or ignores others; exec keeps an ignore, so undo it.
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    for (held) |sig| _ = linux.sigaction(sig, &dfl, null);
    const empty = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
    for (systemctl_paths) |path| _ = linux.execve(path, argv, environ);
    linux.exit_group(127);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

const testing = std.testing;

const show_running =
    \\LoadState=loaded
    \\ActiveState=active
    \\UnitFileState=enabled
    \\ControlGroup=/system.slice/docker.service
    \\
    \\LoadState=loaded
    \\ActiveState=active
    \\UnitFileState=disabled
    \\ControlGroup=/system.slice/docker.socket
    \\
    \\LoadState=loaded
    \\ActiveState=active
    \\UnitFileState=disabled
    \\ControlGroup=/system.slice/containerd.service
    \\
;

test "status from systemctl show" {
    const s = parseStatus(show_running).?;
    try testing.expectEqual(State.running, s.state);
    try testing.expectEqual(Boot.yes, s.boot);

    const on_demand =
        \\LoadState=loaded
        \\ActiveState=inactive
        \\UnitFileState=disabled
        \\
        \\LoadState=loaded
        \\ActiveState=active
        \\UnitFileState=enabled
        \\
        \\LoadState=loaded
        \\ActiveState=inactive
        \\UnitFileState=enabled
        \\
    ;
    const d = parseStatus(on_demand).?;
    try testing.expectEqual(State.on_demand, d.state);
    try testing.expectEqual(Boot.on_demand, d.boot);
    try testing.expectEqual(@as(?u64, null), d.memoryNow());

    const missing =
        \\LoadState=not-found
        \\ActiveState=inactive
        \\UnitFileState=
        \\
        \\LoadState=not-found
        \\ActiveState=inactive
        \\UnitFileState=
        \\
        \\LoadState=not-found
        \\ActiveState=inactive
        \\UnitFileState=
    ;
    try testing.expectEqual(State.missing, parseStatus(missing).?.state);

    const masked =
        \\LoadState=masked
        \\ActiveState=inactive
        \\UnitFileState=masked
        \\
        \\LoadState=loaded
        \\ActiveState=inactive
        \\UnitFileState=enabled-runtime
        \\
        \\LoadState=loaded
        \\ActiveState=inactive
        \\UnitFileState=disabled
    ;
    const m = parseStatus(masked).?;
    try testing.expectEqual(State.masked, m.state);
    // A runtime link is gone at reboot: not boot.
    try testing.expectEqual(Boot.no, m.boot);
    try testing.expect(!m.state.off() and !m.state.startable());

    // Fewer blocks than units, or one without its state: not an answer.
    try testing.expectEqual(@as(?Status, null), parseStatus("LoadState=loaded\nActiveState=active\n"));
    try testing.expectEqual(@as(?Status, null), parseStatus(""));
}

test "the line that says what failed" {
    try testing.expectEqualStrings("Failed to start docker.service: Access denied", lastLine("Failed to start docker.service: Access denied\nSee system logs and 'systemctl status docker.service' for details.\n"));
    try testing.expectEqualStrings("Removed '/etc/x'.", lastLine("Removed '/etc/x'.\n"));
    try testing.expectEqualStrings("", lastLine("\n\n"));
}
