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
    switch (verb) {
        .start => try startAll(arena, client, project, p, &out, &failures),
        // Stop goes by waves in reverse: what depends on something stops before it.
        .stop => {
            var w = p.waves.len;
            while (w > 0 and failures.items.len == 0) {
                w -= 1;
                try batch(arena, client, project.containers, p.waves[w], .stop, &out, &failures);
            }
        },
    }
    out.failures = failures.items;
    out.elapsed_ms = docker.now() - began;
    return out;
}

/// Starts each container as soon as everything it needs holds, checking each need again right
/// before it is sent: a service waiting for a job to finish and another waiting for the same
/// container to be healthy each start at their own moment, and nothing starts on a condition
/// that has since stopped being true.
fn startAll(arena: Allocator, client: docker.Client, project: model.Project, p: model.Plan, out: *Outcome, failures: *std.ArrayList(Failure)) Allocator.Error!void {
    const cs = project.containers;
    const sent = try arena.alloc(bool, cs.len);
    @memset(sent, false);
    // When each container's wait ends: its limit after everything it needs was asked to start.
    const until = try arena.alloc(?u64, cs.len);
    @memset(until, null);
    var remaining = cs.len;
    var ready: std.ArrayList(usize) = .empty;
    var checked: std.ArrayList(struct { need: model.Need, result: Check }) = .empty;
    var poll_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer poll_arena.deinit();
    while (remaining > 0) {
        if (docker.cancelled()) {
            try failures.append(arena, .{ .container = project.ref, .message = "cancelled, so the rest was not started" });
            return;
        }
        _ = poll_arena.reset(.retain_capacity);
        const a = poll_arena.allocator();
        ready.clearRetainingCapacity();
        checked.clearRetainingCapacity();
        for (cs, 0..) |_, i| {
            if (sent[i]) continue;
            const asked = for (p.needs[i]) |need| {
                if (!sent[need.index]) break false;
            } else true;
            if (!asked) continue;
            const deadline = until[i] orelse blk: {
                var limit = ready_timeout_ms;
                for (p.needs[i]) |need| if (need.wait == .completed) {
                    limit = job_timeout_ms;
                };
                break :blk docker.now() + limit;
            };
            until[i] = deadline;
            var waiting_on: ?usize = null;
            for (p.needs[i]) |need| {
                // Each container is asked about once a round, however many wait on it.
                const result = for (checked.items) |seen| {
                    if (seen.need.index == need.index and seen.need.wait == need.wait) break seen.result;
                } else blk: {
                    const r = check(client, a, cs[need.index], need.wait, deadline);
                    try checked.append(arena, .{ .need = need, .result = r });
                    break :blk r;
                };
                switch (result) {
                    .met => {},
                    .waiting => waiting_on = waiting_on orelse need.index,
                    .failed => |e| {
                        try failures.append(arena, .{ .container = cs[need.index].name, .message = try std.fmt.allocPrint(arena, "{s}, so the rest was not started", .{whyNotReady(e)}) });
                        return;
                    },
                }
            }
            if (waiting_on) |w| {
                if (docker.now() >= deadline) {
                    try failures.append(arena, .{ .container = cs[w].name, .message = "was not ready in time, so the rest was not started" });
                    return;
                }
            } else try ready.append(arena, i);
        }
        if (ready.items.len > 0) {
            const n = try dispatch(arena, client, cs, p, ready.items, until, sent, out, failures);
            remaining -= n;
            if (failures.items.len > 0) return;
            // Nothing went out when every one stopped being ready at the last look: wait.
            if (n > 0) continue;
        }
        sleepMs(250);
    }
}

/// Sends the starts for `ready`, each right after a fresh look at everything it needs, so the
/// time between "ready" and the request is one reply, not a whole round. One that is no longer
/// ready waits for the next round. Returns how many were sent (or were already up).
fn dispatch(arena: Allocator, client: docker.Client, cs: []const model.Container, p: model.Plan, ready: []const usize, until: []const ?u64, sent: []bool, out: *Outcome, failures: *std.ArrayList(Failure)) Allocator.Error!usize {
    var done: usize = 0;
    var poll_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer poll_arena.deinit();
    var start: usize = 0;
    while (start < ready.len and failures.items.len == 0 and !docker.cancelled()) : (start += docker.max_in_flight) {
        const part = ready[start..@min(start + docker.max_in_flight, ready.len)];
        const open = try docker.Batch.init(arena, part.len);
        defer open.closeRest();
        for (part, 0..) |i, k| {
            _ = poll_arena.reset(.retain_capacity);
            const look = try checkAll(poll_arena.allocator(), client, cs, p.needs[i], until[i].?);
            const still = switch (look.result) {
                .met => true,
                .waiting => false,
                .failed => |e| blk: {
                    try failures.append(arena, .{ .container = cs[look.index].name, .message = try std.fmt.allocPrint(arena, "{s}, so the rest was not started", .{whyNotReady(e)}) });
                    break :blk false;
                },
            };
            if (failures.items.len > 0) break;
            if (!still) continue;
            sent[i] = true;
            done += 1;
            const c = cs[i];
            var target: [160]u8 = undefined;
            const path = switch (requestFor(c, .start)) {
                .none => {
                    out.already += 1;
                    continue;
                },
                .start => std.fmt.bufPrint(&target, "/containers/{s}/start", .{c.id}),
                .unpause => std.fmt.bufPrint(&target, "/containers/{s}/unpause", .{c.id}),
                .stop => unreachable,
            } catch unreachable;
            open.fds[k] = client.send("POST", path, null) catch |e| {
                try failures.append(arena, .{ .container = c.name, .message = docker.describe(e) });
                break;
            };
        }
        try finishAll(arena, client, cs, part, open, out, failures);
    }
    return done;
}

/// Reads the replies of a batch: what changed, what already was, what failed.
fn finishAll(arena: Allocator, client: docker.Client, cs: []const model.Container, part: []const usize, open: docker.Batch, out: *Outcome, failures: *std.ArrayList(Failure)) Allocator.Error!void {
    for (part, 0..) |i, k| {
        const c = cs[i];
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
        try finishAll(arena, client, containers, part, open, out, failures);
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

const Check = union(enum) { met, waiting, failed: WaitError };

fn inspectPath(buf: []u8, c: model.Container) []const u8 {
    // IDs are checked when loaded, so this always fits.
    return std.fmt.bufPrint(buf, "/containers/{s}/json", .{c.id}) catch unreachable;
}

fn waitError(e: docker.Error) WaitError {
    return switch (e) {
        error.TimedOut => error.TimedOut,
        error.Cancelled => error.Cancelled,
        else => error.Unreachable,
    };
}

/// Asks Docker once whether container `c` is as `want` says. The call gets only the time
/// left before `deadline`, so a slow Docker cannot stretch the wait.
fn check(client: docker.Client, a: Allocator, c: model.Container, want: model.Wait, deadline: u64) Check {
    var target: [128]u8 = undefined;
    const reply = client.callBy(a, "GET", inspectPath(&target, c), null, @min(deadline, docker.now() + docker.timeout.quick)) catch |e|
        return .{ .failed = waitError(e) };
    return judge(a, reply, want);
}

/// Asks about everything in `needs` at the same moment (all requests out, then all replies
/// read), so no answer is older than the slowest reply. The first not met says which.
fn checkAll(a: Allocator, client: docker.Client, cs: []const model.Container, needs: []const model.Need, deadline: u64) Allocator.Error!struct { result: Check, index: usize } {
    const by = @min(deadline, docker.now() + docker.timeout.quick);
    const open = try docker.Batch.init(a, needs.len);
    defer open.closeRest();
    for (needs, 0..) |need, k| {
        var target: [128]u8 = undefined;
        open.fds[k] = client.sendBy("GET", inspectPath(&target, cs[need.index]), null, by) catch |e|
            return .{ .result = .{ .failed = waitError(e) }, .index = need.index };
    }
    var first_waiting: ?usize = null;
    for (needs, 0..) |need, k| {
        const reply = client.finishBy(a, open.take(k).?, by) catch |e|
            return .{ .result = .{ .failed = waitError(e) }, .index = need.index };
        switch (judge(a, reply, need.wait)) {
            .met => {},
            .waiting => first_waiting = first_waiting orelse need.index,
            .failed => |e| return .{ .result = .{ .failed = e }, .index = need.index },
        }
    }
    if (first_waiting) |i| return .{ .result = .waiting, .index = i };
    return .{ .result = .met, .index = 0 };
}

/// What one inspect reply says about `want`.
fn judge(a: Allocator, reply: docker.Reply, want: model.Wait) Check {
    if (reply.status != 200) return .{ .failed = error.Unreachable };
    const info = model.parseInspected(a, reply.body) orelse return .{ .failed = error.Unreachable };
    const s = info.State;
    const running = s.Running and !s.Paused and !s.Restarting;
    switch (want) {
        .completed => {
            if (std.mem.eql(u8, s.Status, "exited")) return if (s.ExitCode == 0) .met else .{ .failed = error.Failed };
            if (std.mem.eql(u8, s.Status, "dead")) return .{ .failed = error.Failed };
        },
        .running => {
            if (running) return .met;
            if (!s.Running and !s.Restarting) return .{ .failed = error.Stopped };
        },
        .healthy, .healthy_if_checked => {
            if (!s.Running and !s.Restarting) return .{ .failed = error.Stopped };
            if (s.Health) |h| {
                if (running and std.mem.eql(u8, h.Status, "healthy")) return .met;
                if (std.mem.eql(u8, h.Status, "unhealthy")) return .{ .failed = error.Unhealthy };
            } else if (want == .healthy) {
                return .{ .failed = error.NoHealthCheck };
            } else if (running) return .met;
        },
    }
    return .waiting;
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
