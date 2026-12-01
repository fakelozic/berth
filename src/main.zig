//! berth: start and stop your Docker projects, and choose which start at boot.
//! With no command, in a terminal, it opens the TUI. Everything the TUI does is also a command.

const std = @import("std");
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
    \\  berth                       Open the TUI (in a terminal; otherwise same as list)
    \\  berth list [--json]         Show every project: state, memory, boot
    \\  berth start NAME... [--json]   Start projects (data stores first, see ORDER)
    \\  berth stop NAME... [--json]    Stop projects
    \\  berth boot on|off NAME... [--json]
    \\                              Start, or don't start, these projects at boot
    \\  berth help                  This text (also -h, --help)
    \\  berth --version
    \\
    \\  NAME is a project name as list shows it. --all instead of names means every
    \\  project. Several names are done one after another.
    \\
    \\Projects:
    \\  A project is a Docker Compose project (the com.docker.compose.project label,
    \\  which Supabase's CLI sets too). A container outside any project is a project
    \\  of its own, under its container name.
    \\
    \\Columns:
    \\  STATE    running (all), partial (some), stopped (none)
    \\  RUNNING  running containers / all containers
    \\  MEMORY   memory the running containers really hold (anon + shmem from the
    \\           cgroup). File cache is left out: the kernel takes it back as needed.
    \\  BOOT     yes / no / some: will Docker start it when the computer starts.
    \\
    \\ORDER:
    \\  start follows Compose depends_on when the project has it. Without it, data
    \\  stores (postgres, mysql, mariadb, redis, valkey, keydb, mongo images) start
    \\  first, and the rest start once they are healthy (or running, without a
    \\  health check; at most 120 s). stop goes in reverse, 10 s grace per container.
    \\
    \\BOOT:
    \\  boot on sets each container's restart policy to always, boot off to no.
    \\  unless-stopped counts as yes while running: Docker starts it again at boot
    \\  unless it was stopped. Note: with no, a crashed container stays down.
    \\
    \\TUI keys:
    \\  Up/Down or j/k  move    Enter or Space  start/stop    b  boot on/off
    \\  r  refresh              q, Esc or Ctrl+C  quit
    \\
    \\For scripts and AI agents:
    \\  Use --json. list --json gives {"projects":[{"name","loose","state","running",
    \\  "total","memory_bytes","boot","containers":[{"name","service","image","state",
    \\  "health","restart_policy","boot","memory_bytes"}]}]}. start, stop and boot
    \\  give {"ok","results":[{"name","action","ok","changed","already",
    \\  "elapsed_ms","failures":[{"container","message"}]}]}.
    \\  Commands never ask questions and never open the TUI unless run bare in a
    \\  terminal. Starting what runs, or stopping what is stopped, is not an error.
    \\
    \\Exit status:
    \\  0  done    1  something failed (see failures)    2  bad usage or unknown NAME
    \\  3  Docker unreachable (is it running? are you in the docker group?)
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

const Exit = enum(u8) { ok = 0, failed = 1, usage = 2, unreachable_docker = 3 };

pub fn main(init: std.process.Init.Minimal) u8 {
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
    return @backingInt(run(arena, args.items, docker_host, no_color));
}

fn run(arena: std.mem.Allocator, args: []const []const u8, docker_host: ?[]const u8, no_color: bool) Exit {
    var o: out.Buf = .{ .gpa = arena };
    var err: out.Buf = .{ .gpa = arena };
    defer {
        o.flush(1);
        err.flush(2);
    }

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

    const client = docker.Client.init(docker_host) catch {
        err.text("berth: DOCKER_HOST must be unix:///path/to/socket; other hosts are not supported\n");
        return .usage;
    };

    if (command.len == 0) {
        if (json or all) {
            err.text("berth: --json and --all go with a command. Try berth --help\n");
            return .usage;
        }
        if (tui.canRun()) {
            o.flush(1);
            return switch (tui.run(client, no_color)) {
                .ok => .ok,
                .unreachable_docker => unreachableDocker(&err),
                .failed => .failed,
            };
        }
        return list(arena, client, &o, &err, false);
    }

    if (std.mem.eql(u8, command, "list") or std.mem.eql(u8, command, "ls")) {
        if (names.len > 0 or all) {
            err.text("berth: list takes no names. Try berth list --json for details\n");
            return .usage;
        }
        return list(arena, client, &o, &err, json);
    }

    var verb: enum { start, stop, boot_on, boot_off } = undefined;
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
        err.print("berth: {s} needs a project name, or --all. berth list shows the names\n", .{command});
        return .usage;
    }
    if (names.len > 0 and all) {
        err.text("berth: give names or --all, not both\n");
        return .usage;
    }

    const snap = model.load(arena, client) catch |e| return loadFailed(&err, e);
    var targets: std.ArrayList(*model.Project) = .empty;
    if (all) {
        for (snap.projects) |*p| targets.append(arena, p) catch return .failed;
    } else {
        var unknown = false;
        for (names) |n| {
            if (snap.find(n)) |p| {
                targets.append(arena, p) catch return .failed;
            } else {
                err.print("berth: no project called {s}\n", .{n});
                unknown = true;
            }
        }
        if (unknown) {
            err.text("Projects:");
            for (snap.projects) |p| err.print(" {s}", .{p.name});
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
        const d: out.Done = .{ .name = p.name, .action = switch (verb) {
            .start => "start",
            .stop => "stop",
            .boot_on => "boot-on",
            .boot_off => "boot-off",
        }, .outcome = outcome };
        done.append(arena, d) catch return .failed;
        if (!json) {
            if (outcome.ok()) out.doneText(&o, d) else out.doneText(&err, d);
            o.flush(1);
            err.flush(2);
        }
    }
    if (json) out.doneJson(&o, done.items);
    return if (ok) .ok else .failed;
}

fn list(arena: std.mem.Allocator, client: docker.Client, o: *out.Buf, err: *out.Buf, json: bool) Exit {
    const snap = model.load(arena, client) catch |e| return loadFailed(err, e);
    if (json) out.listJson(o, snap) else out.listText(o, snap);
    return .ok;
}

fn loadFailed(err: *out.Buf, e: docker.Error) Exit {
    return switch (e) {
        error.DockerUnreachable => unreachableDocker(err),
        error.DockerSaidNo => blk: {
            err.print("berth: Docker said: {s}\n", .{docker.lastMessage()});
            break :blk .failed;
        },
        error.BadReply, error.NoSuchContainer => blk: {
            err.text("berth: Docker's reply did not make sense\n");
            break :blk .failed;
        },
        error.OutOfMemory => blk: {
            err.text("berth: out of memory\n");
            break :blk .failed;
        },
    };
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
