//! Start, stop and boot on/off for a whole project. Containers in the same wave are asked
//! at the same time (up to 32 at once); Docker does the work side by side.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const docker = @import("docker.zig");
const model = @import("model.zig");

/// How long a container another one waits on gets to become ready (healthy, running).
pub const ready_timeout_ms: u64 = 120_000;
/// How long a one-shot job (service_completed_successfully) gets to finish.
pub const job_timeout_ms: u64 = 600_000;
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

const Request = enum { start, unpause, stop, none };

pub fn run(arena: Allocator, client: docker.Client, project: model.Project, verb: Verb) Allocator.Error!Outcome {
    if (docker.cancelled()) return cancelledOutcome(arena, project);
    const began = docker.now();
    var out: Outcome = .{};
    var failures: std.ArrayList(Failure) = .empty;
    var problem: model.PlanProblem = .{};
    const p = model.plan(arena, project.containers, verb == .stop, &problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unplannable => {
            try failures.append(arena, .{ .container = problem.container, .message = problem.message });
            out.failures = failures.items;
            return out;
        },
    };
    const count = p.waves.len;
    // Conditions already seen true, so a container many others lean on is checked once.
    var met: std.ArrayList(model.Need) = .empty;
    var w: usize = 0;
    while (w < count) : (w += 1) {
        // Stop goes in reverse: what depends on something stops before it.
        const wave = p.waves[if (verb == .start) w else count - 1 - w];
        if (verb == .start) {
            for (wave) |i| for (p.needs[i]) |need| {
                if (failures.items.len > 0) break;
                const seen = for (met.items) |m| {
                    if (m.index == need.index and m.wait == need.wait) break true;
                } else false;
                if (seen) continue;
                const c = project.containers[need.index];
                waitFor(client, c, need.wait) catch |e| {
                    try failures.append(arena, .{ .container = c.name, .message = try std.fmt.allocPrint(arena, "{s}, so the rest was not started", .{whyNotReady(e)}) });
                    break;
                };
                try met.append(arena, need);
            };
            if (failures.items.len > 0) break;
        }
        try batch(arena, client, project.containers, wave, verb, &out, &failures);
        if (failures.items.len > 0) break;
    }
    out.failures = failures.items;
    out.elapsed_ms = docker.now() - began;
    return out;
}

fn requestFor(c: model.Container, verb: Verb) Request {
    return switch (verb) {
        .start => if (c.paused()) .unpause else if (c.up()) .none else .start,
        .stop => if (c.up()) .stop else .none,
    };
}

fn batch(arena: Allocator, client: docker.Client, containers: []const model.Container, wave: []const usize, verb: Verb, out: *Outcome, failures: *std.ArrayList(Failure)) Allocator.Error!void {
    var start: usize = 0;
    while (start < wave.len and !docker.cancelled()) : (start += docker.max_in_flight) {
        const part = wave[start..@min(start + docker.max_in_flight, wave.len)];
        const open = try docker.Batch.init(arena, part.len);
        defer open.closeRest();
        for (part, 0..) |i, k| {
            const c = containers[i];
            var target: [160]u8 = undefined;
            const path = switch (requestFor(c, verb)) {
                .none => {
                    out.already += 1;
                    continue;
                },
                .start => std.fmt.bufPrint(&target, "/containers/{s}/start", .{c.id}),
                .unpause => std.fmt.bufPrint(&target, "/containers/{s}/unpause", .{c.id}),
                .stop => std.fmt.bufPrint(&target, "/containers/{s}/stop?t={d}", .{ c.id, stop_grace_s }),
                // IDs are checked when loaded, so this always fits.
            } catch unreachable;
            open.fds[k] = client.send("POST", path, null) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = docker.describe(e) });
                // Cancelled: send nothing more. Already sent requests are still read below,
                // so the report says what Docker did with them.
                if (e == error.Cancelled) break;
                continue;
            };
        }
        for (part, 0..) |i, k| {
            const c = containers[i];
            const fd = open.take(k) orelse continue;
            const reply = client.finish(arena, fd, docker.timeout.slow) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = docker.describe(e) });
                continue;
            };
            docker.expectDone(arena, reply) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = try arena.dupe(u8, docker.describe(e)) });
                continue;
            };
            if (reply.status == 304) out.already += 1 else out.changed += 1;
        }
    }
}

const WaitError = error{ Unhealthy, NoHealthCheck, TimedOut, Stopped, Failed, Cancelled, Unreachable };

fn whyNotReady(e: WaitError) []const u8 {
    return switch (e) {
        error.Unhealthy => "reported unhealthy",
        error.NoHealthCheck => "has no health check to wait for",
        error.TimedOut => "was not ready in time",
        error.Stopped => "stopped while starting",
        error.Failed => "finished with an error",
        error.Cancelled => "cancelled",
        error.Unreachable => "could not be checked",
    };
}

/// Polls one container until it is as `want` says. Each poll has its own small arena, so a
/// long wait holds one reply at a time.
fn waitFor(client: docker.Client, c: model.Container, want: model.Wait) WaitError!void {
    const deadline = docker.now() + if (want == .completed) job_timeout_ms else ready_timeout_ms;
    var target: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&target, "/containers/{s}/json", .{c.id}) catch unreachable;
    var poll_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer poll_arena.deinit();
    while (true) {
        _ = poll_arena.reset(.retain_capacity);
        const a = poll_arena.allocator();
        // Each check gets only the time that is left, so the deadline holds.
        const left = @max(deadline -| docker.now(), 1);
        const reply = client.call(a, "GET", path, null, @min(left, docker.timeout.quick)) catch |e| switch (e) {
            error.TimedOut => return error.TimedOut,
            error.Cancelled => return error.Cancelled,
            else => return error.Unreachable,
        };
        if (reply.status != 200) return error.Unreachable;
        const info = model.parseInspected(a, reply.body) orelse return error.Unreachable;
        const s = info.State;
        const running = s.Running and !s.Paused and !s.Restarting;
        switch (want) {
            .completed => {
                if (std.mem.eql(u8, s.Status, "exited")) return if (s.ExitCode == 0) {} else error.Failed;
                if (std.mem.eql(u8, s.Status, "dead")) return error.Failed;
            },
            .running => {
                if (running) return;
                if (!s.Running and !s.Restarting) return error.Stopped;
            },
            .healthy, .healthy_if_checked => {
                if (!s.Running and !s.Restarting) return error.Stopped;
                if (s.Health) |h| {
                    if (running and std.mem.eql(u8, h.Status, "healthy")) return;
                    if (std.mem.eql(u8, h.Status, "unhealthy")) return error.Unhealthy;
                } else if (want == .healthy) {
                    return error.NoHealthCheck;
                } else if (running) return;
            },
        }
        if (docker.now() >= deadline) return error.TimedOut;
        if (docker.cancelled()) return error.Cancelled;
        sleepMs(@min(250, deadline -| docker.now()));
    }
}

/// Sets every container's restart policy: `always` lets Docker start it at boot, `no` never.
/// A policy berth could not read is always written, so "already" is only ever said when true.
fn cancelledOutcome(arena: Allocator, project: model.Project) Allocator.Error!Outcome {
    const f = try arena.alloc(Failure, 1);
    f[0] = .{ .container = project.ref, .message = "cancelled before anything was sent" };
    return .{ .failures = f };
}

pub fn boot(arena: Allocator, client: docker.Client, project: model.Project, on: bool) Allocator.Error!Outcome {
    if (docker.cancelled()) return cancelledOutcome(arena, project);
    const began = docker.now();
    var out: Outcome = .{};
    var failures: std.ArrayList(Failure) = .empty;
    const body = if (on) "{\"RestartPolicy\":{\"Name\":\"always\"}}" else "{\"RestartPolicy\":{\"Name\":\"no\"}}";
    const want = if (on) "always" else "no";
    const cs = project.containers;
    var start: usize = 0;
    while (start < cs.len and !docker.cancelled()) : (start += docker.max_in_flight) {
        const part = cs[start..@min(start + docker.max_in_flight, cs.len)];
        const open = try docker.Batch.init(arena, part.len);
        defer open.closeRest();
        for (part, 0..) |c, k| {
            if (c.policy) |policy| if (std.mem.eql(u8, policy, want)) {
                out.already += 1;
                continue;
            };
            var target: [128]u8 = undefined;
            const path = std.fmt.bufPrint(&target, "/containers/{s}/update", .{c.id}) catch unreachable;
            open.fds[k] = client.send("POST", path, body) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = docker.describe(e) });
                if (e == error.Cancelled) break;
                continue;
            };
        }
        for (part, 0..) |c, k| {
            const fd = open.take(k) orelse continue;
            const reply = client.finish(arena, fd, docker.timeout.quick) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = docker.describe(e) });
                continue;
            };
            docker.expectDone(arena, reply) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = try arena.dupe(u8, docker.describe(e)) });
                continue;
            };
            out.changed += 1;
        }
    }
    out.failures = failures.items;
    out.elapsed_ms = docker.now() - began;
    return out;
}

pub fn sleepMs(ms: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    while (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) {
        if (docker.cancelled()) return;
    }
}

test "what each container needs" {
    var c: model.Container = .{ .id = "a", .name = "a", .service = "a", .image = "x", .state = "paused" };
    try std.testing.expectEqual(Request.unpause, requestFor(c, .start));
    try std.testing.expectEqual(Request.stop, requestFor(c, .stop));
    c.state = "restarting";
    try std.testing.expectEqual(Request.none, requestFor(c, .start));
    try std.testing.expectEqual(Request.stop, requestFor(c, .stop));
    c.state = "created";
    try std.testing.expectEqual(Request.start, requestFor(c, .start));
    try std.testing.expectEqual(Request.none, requestFor(c, .stop));
    c.state = "running";
    try std.testing.expectEqual(Request.none, requestFor(c, .start));
}
