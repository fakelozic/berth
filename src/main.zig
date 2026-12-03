//! berth: start and stop your Docker projects, and choose which start at boot.
//! With no command, in a terminal, it opens the TUI. Everything the TUI does is also a command.

const std = @import("std");
const linux = std.os.linux;
const version = @import("build_options").version;
const docker = @import("docker.zig");
const model = @import("model.zig");
const actions = @import("actions.zig");
const out = @import("out.zig");
const tui = @import("tui.zig");
const service = @import("service.zig");

pub const usage =
    \\berth - start and stop Docker projects, and choose which start at boot
    \\
    \\Usage:
    \\  berth                          Open the TUI (in a terminal; otherwise same as list)
    \\  berth list [--json]            Every project: state, memory, boot
    \\  berth start NAME... [--json]   Start projects (order: see ORDER)
    \\  berth stop NAME... [--json]    Stop projects
    \\  berth boot on|off NAME... [--json]
    \\                                 Let Docker start these projects at boot, or not
    \\  berth docker [--json]          Docker itself: running or not, boot, memory
    \\  berth docker start|stop [--json]
    \\                                 Start or stop Docker (stop stops every container)
    \\  berth docker boot on|off [--json]
    \\                                 Start Docker at boot, or not
    \\  berth help                     This text (also -h, --help)
    \\  berth --version
    \\
    \\  NAME is a name as list shows it. --all instead of names means every project.
    \\  Several names are done one after another, in the order given.
    \\
    \\Projects:
    \\  A project is a Docker Compose project (the com.docker.compose.project label,
    \\  which Supabase's CLI sets too). A container outside any project is a project
    \\  of its own, under its container name. When a Compose project has the same
    \\  name, list shows that container as /NAME, so every name shown means one
    \\  thing; /NAME works for any such container. One-off containers from
    \\  docker compose run are left out.
    \\
    \\Columns:
    \\  STATE   running (all up; a one-shot job that others wait for counts once
    \\          it finished with 0), partial (some), stopped (none)
    \\  UP      containers up (running, paused or restarting) / all containers
    \\  MEMORY  memory the up containers really hold: anon + shmem from their cgroup
    \\          (cgroup v2). File cache is left out: the kernel takes it back as
    \\          needed. "-" when unknown for any of them.
    \\  BOOT    yes / no / some / unknown: will Docker start it when it starts
    \\
    \\ORDER:
    \\  start follows Compose depends_on when the project has it: each container
    \\  starts as soon as what it waits for holds, checked again just before:
    \\  service_started waits until running, service_healthy until healthy, and
    \\  service_completed_successfully until the job exits with 0. A missing
    \\  required service, a health wait on a service without a health check, or a
    \\  cycle refuses the start before anything changes. Without depends_on, data
    \\  stores (postgres, mysql, mariadb, redis, valkey, keydb, mongo images) start
    \\  first and the rest once they are healthy (or running, without a health
    \\  check). Waits give up after 120 s (10 min for jobs); then the rest is not
    \\  started. Paused containers are unpaused. stop goes in reverse order, with
    \\  10 s grace per container before Docker kills it.
    \\
    \\BOOT:
    \\  boot on sets each container's restart policy to always, boot off to no.
    \\  Docker then starts them with itself, all at once: depends_on and health
    \\  waits do not apply at boot. Docker never starts at boot a container that has
    \\  not run once, so BOOT says no until it has. unless-stopped counts as yes
    \\  while up: Docker skips it at boot if it was stopped by hand. With no, Docker
    \\  also does not restart a container that crashes.
    \\
    \\DOCKER:
    \\  berth docker works on the system's Docker service through systemctl, so
    \\  systemd's rules (polkit) decide who may: usually your password, asked in
    \\  the terminal or by the desktop. Only when stdin, stdout and stderr are
    \\  all a terminal and there is no --json: otherwise nothing is asked and the
    \\  command fails instead. STATE is running, starting, stopping, stopped,
    \\  failed, on-demand (only docker.socket runs; the first use starts Docker),
    \\  masked, missing or broken. stop stops docker.socket and docker.service,
    \\  so nothing starts Docker again by using it; containerd.service keeps
    \\  running, as other things may use it. Containers stop with Docker (unless
    \\  its live-restore is on); those with BOOT yes start again when it does.
    \\  boot on enables docker.service; boot off disables docker.service and
    \\  docker.socket. MEMORY is dockerd's own, and containerd's while Docker
    \\  runs, counted as for containers. Only Docker run by systemd as
    \\  docker.service: not rootless Docker, Docker Desktop, or another
    \\  DOCKER_HOST.
    \\
    \\TUI keys:
    \\  Up/Down or j/k  move    Enter or Space  start, or stop when running
    \\  x  stop                 b  boot on/off (off when every policy is always)
    \\  d  start Docker, or stop it (asks first: y stops it, any other key keeps it)
    \\  r  refresh              q, Esc or Ctrl+C  quit (Ctrl+C mid-action cancels it,
    \\                          but not Docker's own start or stop: systemd finishes that)
    \\  Keys act only on the row shown highlighted: not on keys typed in the same
    \\  burst as a move, nor after the window changed size.
    \\
    \\For scripts and AI agents:
    \\  Use --json. list --json gives {"projects":[{"name","ref","loose","state","up",
    \\  "total","memory_bytes","boot","containers":[{"name","service","image","state",
    \\  "health","restart_policy","boot","memory_bytes"}]}]}; unknown values are
    \\  null; "ref" is the name to pass to commands. start, stop and boot give {"ok","results":[{"name","action","ok",
    \\  "changed","already","elapsed_ms","failures":[{"container","message"}]}]}
    \\  on stdout, failures included; stderr then stays empty. docker --json gives
    \\  {"state","boot","memory_bytes"}; docker start, stop and boot give the same
    \\  results as start, with "name":"docker" and the failing unit as "container".
    \\  With --json nothing ever asks a question (berth docker asks for a password
    \\  only at a terminal; see DOCKER). Starting what is up, or stopping what is
    \\  stopped, is not an error.
    \\
    \\Exit status:
    \\  0  done
    \\  1  something failed: see failures (or output could not be written)
    \\  2  bad usage, or a NAME that is not there; nothing changed
    \\  3  Docker could not be reached (is it running? are you in the docker group?)
    \\     For docker start, stop and boot: 1 when systemd said no or wants a password
    \\
    \\Environment:
    \\  DOCKER_HOST  unix:///path/to/docker.sock (only Unix sockets)
    \\  NO_COLOR     plain TUI, no colours
    \\
    \\Examples:
    \\  berth list
    \\  berth stop shop blog
    \\  berth boot off --all
    \\  berth start shop --json
    \\  berth docker stop
    \\
;

/// A bug must not leave the terminal in raw mode: put it back, then report as usual.
pub const panic = std.debug.FullPanic(struct {
    fn onPanic(msg: []const u8, address: ?usize) noreturn {
        tui.restore();
        std.debug.defaultPanic(msg, address);
    }
}.onPanic);

const Exit = enum(u8) { ok = 0, failed = 1, usage = 2, unreachable_docker = 3 };

pub fn main(init: std.process.Init.Minimal) u8 {
    // A closed pipe on stdout gives a write error (exit 1), never death by SIGPIPE.
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ignore, null);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args: std.ArrayList([]const u8) = .empty;
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |a| args.append(arena, a) catch return @backingInt(Exit.failed);

    service.environ = init.environ.block.slice.ptr;
    var docker_host: ?[]const u8 = null;
    var no_color = false;
    for (init.environ.block.slice) |entry| {
        const kv = std.mem.span(entry orelse continue);
        if (std.mem.startsWith(u8, kv, "DOCKER_HOST=")) docker_host = kv["DOCKER_HOST=".len..];
        if (std.mem.startsWith(u8, kv, "NO_COLOR=") and kv.len > "NO_COLOR=".len) no_color = true;
    }

    var o: out.Buf = .{ .gpa = arena };
    var err: out.Buf = .{ .gpa = arena };
    var exit = run(arena, args.items, docker_host, no_color, &o, &err);
    o.flush(1);
    err.flush(2);
    if (o.broken and exit == .ok) exit = .failed;
    return @backingInt(exit);
}

fn run(arena: std.mem.Allocator, args: []const []const u8, docker_host: ?[]const u8, no_color: bool, o: *out.Buf, err: *out.Buf) Exit {
    var json = false;
    var all = false;
    var words: std.ArrayList([]const u8) = .empty;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            o.text(usage);
            return .ok;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            o.text("berth " ++ version ++ "\n");
            return .ok;
        } else if (a.len > 1 and a[0] == '-') {
            err.print("berth: unknown option {s}. Try berth --help\n", .{a});
            return .usage;
        } else words.append(arena, a) catch return .failed;
    }

    const command = if (words.items.len > 0) words.items[0] else "";
    var names = if (words.items.len > 1) words.items[1..] else words.items[0..0];

    if (std.mem.eql(u8, command, "help")) {
        o.text(usage);
        return .ok;
    }

    var client = docker.Client.init(docker_host) catch {
        err.text("berth: DOCKER_HOST must be unix:///path/to/socket; other hosts are not supported\n");
        return .usage;
    };

    if (command.len == 0) {
        if (json or all) {
            err.text("berth: --json and --all go with a command. Try berth --help\n");
            return .usage;
        }
        // In a terminal, Docker switched off is fine: the TUI says so, and d starts it.
        client.negotiate(arena) catch |e| if (e != error.DockerUnreachable or !tui.canRun()) return loadFailed(arena, err, e, docker_host);
        if (tui.canRun()) {
            return switch (tui.run(client, no_color, systemDocker(docker_host))) {
                .ok => .ok,
                .unreachable_docker => unreachableDocker(arena, err, docker_host),
                .failed => .failed,
            };
        }
        return list(arena, client, o, err, false, docker_host);
    }

    if (std.mem.eql(u8, command, "list") or std.mem.eql(u8, command, "ls")) {
        if (names.len > 0 or all) {
            err.text("berth: list takes no names. Try berth list --json for details\n");
            return .usage;
        }
        client.negotiate(arena) catch |e| return loadFailed(arena, err, e, docker_host);
        return list(arena, client, o, err, json, docker_host);
    }

    if (std.mem.eql(u8, command, "docker")) {
        if (all) {
            err.text("berth: docker takes no --all. Try berth --help\n");
            return .usage;
        }
        return dockerCommand(arena, names, docker_host, json, o, err);
    }

    const Verb = enum { start, stop, boot_on, boot_off };
    var verb: Verb = undefined;
    if (std.mem.eql(u8, command, "start") or std.mem.eql(u8, command, "up")) {
        verb = .start;
    } else if (std.mem.eql(u8, command, "stop") or std.mem.eql(u8, command, "down")) {
        verb = .stop;
    } else if (std.mem.eql(u8, command, "boot")) {
        if (names.len == 0 or !(std.mem.eql(u8, names[0], "on") or std.mem.eql(u8, names[0], "off"))) {
            err.text("berth: boot needs on or off first: berth boot off NAME. Try berth --help\n");
            return .usage;
        }
        verb = if (std.mem.eql(u8, names[0], "on")) .boot_on else .boot_off;
        names = names[1..];
    } else {
        err.print("berth: unknown command {s}. Try berth --help\n", .{command});
        return .usage;
    }

    if (names.len == 0 and !all) {
        err.print("berth: {s} needs a name, or --all. berth list shows the names\n", .{command});
        return .usage;
    }
    if (names.len > 0 and all) {
        err.text("berth: give names or --all, not both\n");
        return .usage;
    }

    client.negotiate(arena) catch |e| return loadFailed(arena, err, e, docker_host);
    const snap = model.load(arena, client) catch |e| return loadFailed(arena, err, e, docker_host);
    var targets: std.ArrayList(*model.Project) = .empty;
    if (all) {
        for (snap.projects) |*p| targets.append(arena, p) catch return .failed;
    } else {
        var bad = false;
        for (names) |n| {
            if (snap.find(n)) |p| {
                targets.append(arena, p) catch return .failed;
            } else {
                err.print("berth: nothing called {s}\n", .{n});
                bad = true;
            }
        }
        if (bad) {
            err.text("Names:");
            for (snap.projects) |p| err.print(" {s}", .{p.ref});
            err.text("\n");
            return .usage;
        }
    }

    var done: std.ArrayList(out.Done) = .empty;
    var ok = true;
    for (targets.items) |p| {
        const outcome = switch (verb) {
            .start => actions.run(arena, client, p.*, .start),
            .stop => actions.run(arena, client, p.*, .stop),
            .boot_on => actions.boot(arena, client, p.*, true),
            .boot_off => actions.boot(arena, client, p.*, false),
        } catch return .failed;
        ok = ok and outcome.ok();
        const d: out.Done = .{ .name = p.ref, .action = switch (verb) {
            .start => "start",
            .stop => "stop",
            .boot_on => "boot-on",
            .boot_off => "boot-off",
        }, .outcome = outcome };
        done.append(arena, d) catch return .failed;
        if (!json) {
            if (outcome.ok()) out.doneText(o, d) else out.doneText(err, d);
            o.flush(1);
            err.flush(2);
        }
        if (docker.cancel.load(.acquire)) break;
    }
    if (json) out.doneJson(o, done.items);
    return if (ok) .ok else .failed;
}

fn list(arena: std.mem.Allocator, client: docker.Client, o: *out.Buf, err: *out.Buf, json: bool, docker_host: ?[]const u8) Exit {
    const snap = model.load(arena, client) catch |e| return loadFailed(arena, err, e, docker_host);
    if (json) out.listJson(o, snap) else out.listText(o, snap);
    return .ok;
}

fn loadFailed(arena: std.mem.Allocator, err: *out.Buf, e: docker.Error, docker_host: ?[]const u8) Exit {
    if (e == error.DockerUnreachable) return unreachableDocker(arena, err, docker_host);
    err.print("berth: {s}\n", .{if (e == error.DockerSaidNo) docker.lastMessage() else docker.describe(e)});
    return .failed;
}

fn unreachableDocker(arena: std.mem.Allocator, err: *out.Buf, docker_host: ?[]const u8) Exit {
    // Only the system's Docker is docker.service; another one's state is not to be guessed.
    const state: ?service.State = if (!systemDocker(docker_host)) null else if (service.status(arena)) |s| s.state else |_| null;
    err.text(if (state) |s| switch (s) {
        .stopped, .failed => "berth: Docker is not running. Start it with: berth docker start\n",
        .starting, .stopping => "berth: Docker is starting or stopping. Try again in a moment\n",
        .masked => "berth: docker.service is masked: systemd will not start Docker\n",
        .running, .on_demand => "berth: Docker runs, but its socket refused berth. Are you in the docker group?\n",
        .missing, .broken => "berth: cannot reach Docker. Is it running? Are you in the docker group?\n",
    } else "berth: cannot reach Docker. Is it running (systemctl status docker)? Are you in the docker group?\n");
    return .unreachable_docker;
}

/// berth docker [start|stop|boot on|off]: Docker's own service, through systemctl.
fn dockerCommand(arena: std.mem.Allocator, words: []const []const u8, docker_host: ?[]const u8, json: bool, o: *out.Buf, err: *out.Buf) Exit {
    // The service is the system's Docker; another daemon (rootless, remote socket) is not it.
    if (!systemDocker(docker_host)) {
        err.text("berth: DOCKER_HOST points to another Docker; berth docker manages only the system's docker.service\n");
        return .usage;
    }
    const verb = if (words.len > 0) words[0] else "status";
    var change: ?service.Change = null;
    var rest = if (words.len > 0) words[1..] else words;
    if (std.mem.eql(u8, verb, "status")) {
        change = null;
    } else if (std.mem.eql(u8, verb, "start") or std.mem.eql(u8, verb, "up")) {
        change = .start;
    } else if (std.mem.eql(u8, verb, "stop") or std.mem.eql(u8, verb, "down")) {
        change = .stop;
    } else if (std.mem.eql(u8, verb, "boot")) {
        if (rest.len == 0 or !(std.mem.eql(u8, rest[0], "on") or std.mem.eql(u8, rest[0], "off"))) {
            err.text("berth: docker boot needs on or off: berth docker boot off\n");
            return .usage;
        }
        change = if (std.mem.eql(u8, rest[0], "on")) .boot_on else .boot_off;
        rest = rest[1..];
    } else {
        err.print("berth: unknown docker command {s}. Try berth --help\n", .{verb});
        return .usage;
    }
    if (rest.len > 0) {
        err.text("berth: docker takes no names: it works on Docker itself. Try berth --help\n");
        return .usage;
    }

    const what = change orelse {
        const s = service.status(arena) catch |e| return serviceFailed(err, e);
        const memory = s.memoryNow();
        if (json) {
            o.print("{{\"state\":\"{s}\",\"boot\":\"{s}\",\"memory_bytes\":", .{ s.state.word(), s.boot.word() });
            if (memory) |m| o.print("{d}", .{m}) else o.text("null");
            o.text("}\n");
        } else {
            var buf: [16]u8 = undefined;
            o.print("DOCKER  {s}\nBOOT    {s}\nMEMORY  {s}\n", .{ s.state.word(), s.boot.word(), if (memory != null) out.megabytes(&buf, memory) else "-" });
        }
        return .ok;
    };

    // A person at a terminal can be asked for a password; scripts and --json never are.
    // All three standard streams must be the terminal: output captured means a script.
    const ask: service.Ask = if (!json and isTerminal(0) and isTerminal(1) and isTerminal(2)) .ask else .quiet;
    const r = service.change(arena, what, ask) catch |e| service.Result{ .ok = false, .message = switch (e) {
        error.OutOfMemory => "out of memory",
        error.Cancelled => "cancelled",
        error.NoSystemctl => "systemctl could not be run: berth docker needs systemd",
    } };
    const action = switch (what) {
        .start => "start",
        .stop => "stop",
        .boot_on => "boot-on",
        .boot_off => "boot-off",
    };
    if (json) {
        const failures: []const actions.Failure = if (r.ok) &.{} else blk: {
            const one = arena.alloc(actions.Failure, 1) catch return .failed;
            one[0] = .{ .container = r.unit, .message = r.message };
            break :blk one;
        };
        out.doneJson(o, &.{.{
            .name = "docker",
            .action = action,
            .outcome = .{
                // A stop can fail after a step that already took Docker down: that changed.
                .changed = @intFromBool(r.changed),
                .already = @intFromBool(r.ok and !r.changed),
                .failures = failures,
                .elapsed_ms = r.elapsed_ms,
            },
        }});
    } else if (!r.ok) {
        err.print("berth: docker {s} failed: {s}\n", .{ action, r.message });
        if (r.changed) err.text("Part of it was done: berth docker shows where Docker is now.\n");
        if (r.needs_password) err.text("Run it in a terminal to give your password (see DOCKER in berth --help).\n");
    } else if (!r.changed) {
        o.text(switch (what) {
            .start => "Docker: already running\n",
            .stop => "Docker: already stopped\n",
            .boot_on => "Docker: already set to start at boot\n",
            .boot_off => "Docker: already set not to start at boot\n",
        });
    } else {
        const secs = @as(f64, @floatFromInt(r.elapsed_ms)) / 1000;
        switch (what) {
            .start => o.print("Started Docker ({d:.1} s)\n", .{secs}),
            .stop => o.print("Stopped Docker ({d:.1} s)\n", .{secs}),
            .boot_on => o.text("Docker will start at boot\n"),
            .boot_off => o.text("Docker won't start at boot\n"),
        }
    }
    return if (r.ok) .ok else .failed;
}

fn serviceFailed(err: *out.Buf, e: service.Error) Exit {
    err.text(switch (e) {
        error.OutOfMemory => "berth: out of memory\n",
        error.Cancelled => "berth: cancelled\n",
        error.NoSystemctl => "berth: systemctl could not tell about Docker: berth docker needs systemd\n",
    });
    return .failed;
}

/// No DOCKER_HOST, or one naming the usual socket: the Docker that docker.service runs.
fn systemDocker(docker_host: ?[]const u8) bool {
    const host = docker_host orelse return true;
    const usual = [_][]const u8{ "", "unix:///var/run/docker.sock", "unix:///run/docker.sock" };
    for (usual) |u| if (std.mem.eql(u8, host, u)) return true;
    return false;
}

fn isTerminal(fd: i32) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

test {
    _ = docker;
    _ = model;
    _ = actions;
    _ = out;
    _ = tui;
    _ = service;
}
