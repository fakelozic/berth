//! Start, stop and boot on/off for a whole project. Containers in the same wave are asked
//! at the same time; Docker does the work side by side.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const docker = @import("docker.zig");
const model = @import("model.zig");

/// How long a data store gets to report healthy before the rest of the project starts anyway
/// is refused. Postgres needs a few seconds; a cold Supabase database up to about a minute.
pub const health_timeout_ms: u64 = 120_000;
/// Seconds Docker waits after SIGTERM before SIGKILL, as `docker stop` does.
pub const stop_grace_s: u32 = 10;

pub const Failure = struct {
    container: []const u8,
    message: []const u8,
};

pub const Outcome = struct {
    /// Containers that changed.
    changed: usize = 0,
    /// Containers already as asked.
    already: usize = 0,
    failures: []const Failure = &.{},
    elapsed_ms: u64 = 0,

    pub fn ok(self: Outcome) bool {
        return self.failures.len == 0;
    }
};

pub const Verb = enum { start, stop };

pub fn run(arena: Allocator, client: docker.Client, project: model.Project, verb: Verb) Allocator.Error!Outcome {
    const began = now();
    var out: Outcome = .{};
    var failures: std.ArrayList(Failure) = .empty;
    const p = try model.plan(arena, project.containers);
    const count = p.waves.len;
    var w: usize = 0;
    while (w < count) : (w += 1) {
        // Stop goes in reverse: what depends on something stops before it.
        const wave = p.waves[if (verb == .start) w else count - 1 - w];
        try batch(arena, client, project.containers, wave, verb, &out, &failures);
        if (failures.items.len > 0) break;
        if (verb == .start and w + 1 < count) {
            for (wave) |i| {
                if (!p.wait_healthy[i]) continue;
                const c = project.containers[i];
                waitReady(arena, client, c) catch |e| {
                    try failures.append(arena, .{ .container = c.name, .message = switch (e) {
                        error.Unhealthy => "reported unhealthy, so the rest was not started",
                        error.TimedOut => "was not healthy after 120 s, so the rest was not started",
                        error.Stopped => "stopped while starting, so the rest was not started",
                        else => "could not be checked, so the rest was not started",
                    } });
                    break;
                };
            }
            if (failures.items.len > 0) break;
        }
    }
    out.failures = failures.items;
    out.elapsed_ms = now() - began;
    return out;
}

fn batch(arena: Allocator, client: docker.Client, containers: []const model.Container, wave: []const usize, verb: Verb, out: *Outcome, failures: *std.ArrayList(Failure)) Allocator.Error!void {
    const fds = try arena.alloc(?i32, wave.len);
    for (wave, fds) |i, *fd| {
        const c = containers[i];
        fd.* = null;
        if (c.running() == (verb == .start)) {
            out.already += 1;
            continue;
        }
        var target: [160]u8 = undefined;
        const path = switch (verb) {
            .start => std.fmt.bufPrint(&target, "/containers/{s}/start", .{c.id}),
            .stop => std.fmt.bufPrint(&target, "/containers/{s}/stop?t={d}", .{ c.id, stop_grace_s }),
        } catch unreachable;
        fd.* = client.send("POST", path, null) catch {
            try failures.append(arena, .{ .container = c.name, .message = "Docker could not be reached" });
            continue;
        };
    }
    for (wave, fds) |i, fd| {
        const c = containers[i];
        const reply = client.finish(arena, fd orelse continue) catch {
            try failures.append(arena, .{ .container = c.name, .message = "Docker did not answer" });
            continue;
        };
        docker.expectDone(arena, reply) catch {
            try failures.append(arena, .{ .container = c.name, .message = try arena.dupe(u8, docker.lastMessage()) });
            continue;
        };
        if (reply.status == 304) out.already += 1 else out.changed += 1;
    }
}

const WaitError = error{ Unhealthy, TimedOut, Stopped, Unreachable };

/// Waits until a container is healthy, or running when it has no health check.
fn waitReady(arena: Allocator, client: docker.Client, c: model.Container) WaitError!void {
    const deadline = now() + health_timeout_ms;
    var target: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&target, "/containers/{s}/json", .{c.id}) catch unreachable;
    const Inspected = struct {
        State: struct {
            Running: bool = false,
            Health: ?struct { Status: []const u8 = "" } = null,
        } = .{},
    };
    while (true) {
        const reply = client.call(arena, "GET", path, null) catch return error.Unreachable;
        if (reply.status != 200) return error.Unreachable;
        const info = std.json.parseFromSliceLeaky(Inspected, arena, reply.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.Unreachable;
        if (!info.State.Running) return error.Stopped;
        const health = info.State.Health orelse return;
        if (std.mem.eql(u8, health.Status, "healthy")) return;
        if (std.mem.eql(u8, health.Status, "unhealthy")) return error.Unhealthy;
        if (now() >= deadline) return error.TimedOut;
        sleepMs(250);
    }
}

/// Sets every container's restart policy: `always` starts it with Docker at boot, `no` never.
pub fn boot(arena: Allocator, client: docker.Client, project: model.Project, on: bool) Allocator.Error!Outcome {
    const began = now();
    var out: Outcome = .{};
    var failures: std.ArrayList(Failure) = .empty;
    const body = if (on) "{\"RestartPolicy\":{\"Name\":\"always\"}}" else "{\"RestartPolicy\":{\"Name\":\"no\"}}";
    const want = if (on) "always" else "no";
    const fds = try arena.alloc(?i32, project.containers.len);
    for (project.containers, fds) |c, *fd| {
        fd.* = null;
        if (std.mem.eql(u8, c.policy, want)) {
            out.already += 1;
            continue;
        }
        var target: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&target, "/containers/{s}/update", .{c.id}) catch unreachable;
        fd.* = client.send("POST", path, body) catch {
            try failures.append(arena, .{ .container = c.name, .message = "Docker could not be reached" });
            continue;
        };
    }
    for (project.containers, fds) |c, fd| {
        const reply = client.finish(arena, fd orelse continue) catch {
            try failures.append(arena, .{ .container = c.name, .message = "Docker did not answer" });
            continue;
        };
        docker.expectDone(arena, reply) catch {
            try failures.append(arena, .{ .container = c.name, .message = try arena.dupe(u8, docker.lastMessage()) });
            continue;
        };
        out.changed += 1;
    }
    out.failures = failures.items;
    out.elapsed_ms = now() - began;
    return out;
}

pub fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn sleepMs(ms: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    while (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) {}
}
