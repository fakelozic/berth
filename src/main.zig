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
    \\TUI keys:
    \\  Up/Down or j/k  move    Enter or Space  start, or stop when running
    \\  x  stop                 b  boot on/off (off when every policy is always)
    \\  r  refresh              q, Esc or Ctrl+C  quit (Ctrl+C mid-action cancels it)
    \\  Keys act only on the row shown highlighted: not on keys typed in the same
    \\  burst as a move, nor after the window changed size.
    \\
    \\For scripts and AI agents:
    \\  Use --json. list --json gives {"projects":[{"name","ref","loose","state","up",
    \\  "total","memory_bytes","boot","containers":[{"name","service","image","state",
    \\  "health","restart_policy","boot","memory_bytes"}]}]}; unknown values are
    \\  null; "ref" is the name to pass to commands. start, stop and boot give {"ok","results":[{"name","action","ok",
    \\  "changed","already","elapsed_ms","failures":[{"container","message"}]}]}
    \\  on stdout, failures included; stderr then stays empty. Commands never ask
    \\  questions. Starting what is up, or stopping what is stopped, is not an error.
    \\
    \\Exit status:
    \\  0  done
    \\  1  something failed: see failures (or output could not be written)
    \\  2  bad usage, or a NAME that is not there; nothing changed
    \\  3  Docker could not be reached (is it running? are you in the docker group?)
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
        client.negotiate(arena) catch |e| return loadFailed(err, e);
        if (tui.canRun()) {
            return switch (tui.run(client, no_color)) {
                .ok => .ok,
                .unreachable_docker => unreachableDocker(err),
                .failed => .failed,
            };
        }
        return list(arena, client, o, err, false);
    }

    if (std.mem.eql(u8, command, "list") or std.mem.eql(u8, command, "ls")) {
        if (names.len > 0 or all) {
            err.text("berth: list takes no names. Try berth list --json for details\n");
            return .usage;
        }
        client.negotiate(arena) catch |e| return loadFailed(err, e);
        return list(arena, client, o, err, json);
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

    client.negotiate(arena) catch |e| return loadFailed(err, e);
    const snap = model.load(arena, client) catch |e| return loadFailed(err, e);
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

fn list(arena: std.mem.Allocator, client: docker.Client, o: *out.Buf, err: *out.Buf, json: bool) Exit {
    const snap = model.load(arena, client) catch |e| return loadFailed(err, e);
    if (json) out.listJson(o, snap) else out.listText(o, snap);
    return .ok;
}

fn loadFailed(err: *out.Buf, e: docker.Error) Exit {
    if (e == error.DockerUnreachable) return unreachableDocker(err);
    err.print("berth: {s}\n", .{if (e == error.DockerSaidNo) docker.lastMessage() else docker.describe(e)});
    return .failed;
}

fn unreachableDocker(err: *out.Buf) Exit {
    err.text("berth: cannot reach Docker. Is it running (systemctl status docker)? Are you in the docker group?\n");
    return .unreachable_docker;
}

test {
    _ = docker;
    _ = model;
    _ = actions;
    _ = out;
    _ = tui;
}
