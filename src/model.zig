//! What berth knows about: containers, grouped into projects, with the memory they hold and
//! whether they start at boot. Loading asks Docker once for the list and once per container
//! (up to 32 at a time) for the details, then reads memory from each container's cgroup.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const docker = @import("docker.zig");

pub const Boot = enum {
    yes,
    no,
    some,
    /// Docker would not say for at least one container.
    unknown,

    pub fn word(self: Boot) []const u8 {
        return @tagName(self);
    }
};

/// Compose `depends_on` conditions.
pub const Condition = enum {
    started,
    healthy,
    completed,

    fn parse(text: []const u8) ?Condition {
        if (std.mem.eql(u8, text, "service_started")) return .started;
        if (std.mem.eql(u8, text, "service_healthy")) return .healthy;
        if (std.mem.eql(u8, text, "service_completed_successfully")) return .completed;
        return null;
    }
};

pub const Dep = struct {
    service: []const u8,
    condition: Condition,
    /// Compose `required: false`: a missing service is fine. Compose writes this as the fourth
    /// field; older Compose writes three fields, meaning required.
    required: bool = true,
};

pub const Container = struct {
    id: []const u8,
    name: []const u8,
    /// The Compose service name, or the container name when there is none.
    service: []const u8,
    image: []const u8,
    /// Docker's state: running, exited, created, paused, restarting, removing or dead.
    state: []const u8,
    /// healthy, unhealthy or starting while it runs; null otherwise or without a health check.
    health: ?[]const u8 = null,
    /// It has a health check, whether or not it runs.
    has_health_check: bool = false,
    /// Docker's restart policy (no, always, unless-stopped, on-failure); null when unknown.
    policy: ?[]const u8 = null,
    /// Docker starts nothing at boot that never ran, whatever its policy.
    started_before: bool = false,
    pid: i32 = 0,
    /// The exit status, once it has exited; null when not exited or unknown.
    exit_code: ?i32 = null,
    /// Memory the container really holds (anonymous plus shared), not counting file cache.
    memory: ?u64 = null,
    depends: []const Dep = &.{},

    fn is(self: Container, state: []const u8) bool {
        return std.mem.eql(u8, self.state, state);
    }

    /// Holds a process and its memory: running, paused or restarting. These need a stop.
    pub fn up(self: Container) bool {
        return self.is("running") or self.is("paused") or self.is("restarting");
    }

    pub fn paused(self: Container) bool {
        return self.is("paused");
    }

    /// Running for real: not paused, not between restarts.
    pub fn ready(self: Container) bool {
        return self.is("running");
    }

    /// Whether Docker will start it when it starts, at boot.
    pub fn boots(self: Container) ?bool {
        const policy = self.policy orelse return null;
        if (!self.started_before) return false;
        if (std.mem.eql(u8, policy, "always")) return true;
        // Docker skips an unless-stopped container at boot if it was stopped by hand.
        if (std.mem.eql(u8, policy, "unless-stopped")) return self.up();
        return false;
    }

    /// Postgres, MySQL, Redis and the like: what the other services in a project lean on.
    pub fn isDataStore(self: Container) bool {
        const stores = [_][]const u8{ "postgres", "mysql", "mariadb", "redis", "valkey", "keydb", "mongo" };
        // Only the image's own name counts: "supabase/postgres-meta" is a helper, not a store.
        var name = self.image;
        if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name = name[slash + 1 ..];
        if (std.mem.indexOfAny(u8, name, ":@")) |tag| name = name[0..tag];
        for (stores) |store| if (std.mem.eql(u8, name, store)) return true;
        return false;
    }
};

pub const Project = struct {
    name: []const u8,
    /// A container with no Compose project, shown under its own name.
    loose: bool,
    /// The name to show and to type: the name, or /NAME for a loose container whose name a
    /// Compose project also has. So every name `list` shows means exactly one thing.
    ref: []const u8,
    containers: []Container,

    pub fn upCount(self: Project) usize {
        var n: usize = 0;
        for (self.containers) |c| n += @intFromBool(c.up());
        return n;
    }

    /// Null unless the kernel said for every container that holds memory.
    pub fn memory(self: Project) ?u64 {
        var total: u64 = 0;
        for (self.containers) |c| {
            if (!c.up()) continue;
            total += c.memory orelse return null;
        }
        return total;
    }

    pub fn boot(self: Project) Boot {
        var yes: usize = 0;
        for (self.containers) |c| {
            const b = c.boots() orelse return .unknown;
            yes += @intFromBool(b);
        }
        if (yes == 0) return .no;
        if (yes == self.containers.len) return .yes;
        return .some;
    }

    /// A one-shot job (another service waits for it to complete) that finished with status 0.
    /// It is done, not down: a project whose jobs ran and whose services are up is running.
    pub fn finishedJob(self: Project, c: Container) bool {
        if ((c.exit_code orelse return false) != 0) return false;
        for (self.containers) |other| for (other.depends) |d| {
            if (d.condition == .completed and std.mem.eql(u8, d.service, c.service)) return true;
        };
        return false;
    }

    pub fn state(self: Project) []const u8 {
        if (self.upCount() == 0) return "stopped";
        for (self.containers) |c| if (!c.up() and !self.finishedJob(c)) return "partial";
        return "running";
    }

    /// What stays the same across reloads: a loose container's ID, or a project's name.
    /// Unlike `ref`, it does not change when a namesake appears.
    pub fn identity(self: Project) []const u8 {
        return if (self.loose) self.containers[0].id else self.name;
    }

    /// Every container's configured restart policy is `policy`.
    pub fn allPolicies(self: Project, policy: []const u8) bool {
        for (self.containers) |c| {
            const p = c.policy orelse return false;
            if (!std.mem.eql(u8, p, policy)) return false;
        }
        return true;
    }

    pub fn same(self: Project, loose: bool, name: []const u8) bool {
        return self.loose == loose and std.mem.eql(u8, self.name, name);
    }
};

pub const Snapshot = struct {
    projects: []Project,
    /// Every container answered its lookup.
    complete: bool = true,

    /// A name exactly as `list` shows it (see `Project.ref`), or /NAME for any loose container.
    pub fn find(self: Snapshot, name: []const u8) ?*Project {
        for (self.projects) |*p| if (std.mem.eql(u8, p.ref, name)) return p;
        if (name.len > 1 and name[0] == '/') {
            for (self.projects) |*p| if (p.same(true, name[1..])) return p;
        }
        return null;
    }
};

/// Asks Docker for every container and groups them. Everything lives in `arena`.
/// Every container and its labels, from Docker's container list. Listing is the expensive
/// request (with the containerd image store, Docker looks up each container's image for it);
/// looking up one container is nearly free. So the TUI lists only when containers come or go,
/// and refreshes everything else with `build`.
pub const Listing = struct {
    items: []const Listed,

    pub const Listed = struct {
        Id: []const u8,
        Names: []const []const u8 = &.{},
        Image: []const u8 = "",
        State: []const u8 = "",
        Labels: ?std.json.ArrayHashMap([]const u8) = null,
    };
};

pub fn listAll(arena: Allocator, client: docker.Client) docker.Error!Listing {
    const reply = try client.call(arena, "GET", "/containers/json?all=1", null, docker.timeout.quick);
    if (reply.status != 200) {
        docker.remember(arena, reply);
        return error.DockerSaidNo;
    }
    const items = std.json.parseFromSliceLeaky([]Listing.Listed, arena, reply.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadReply;
    for (items) |l| if (!docker.validId(l.Id)) return error.BadReply;
    return .{ .items = items };
}

pub fn load(arena: Allocator, client: docker.Client) docker.Error!Snapshot {
    return build(arena, client, try listAll(arena, client));
}

/// The projects as they are now: each listed container looked up again for its state, health,
/// policy and memory. `Snapshot.complete` is false when one could not be looked up (removed,
/// say), so its state is the listing's, maybe old: time to list again.
pub fn build(arena: Allocator, client: docker.Client, listing: Listing) docker.Error!Snapshot {
    var containers: std.ArrayList(Container) = .empty;
    var projects_of: std.ArrayList(?[]const u8) = .empty;
    for (listing.items) |l| {
        var name: []const u8 = if (l.Names.len > 0) l.Names[0] else l.Id;
        if (name.len > 0 and name[0] == '/') name = name[1..];
        var project: ?[]const u8 = null;
        var service = name;
        var depends: []const Dep = &.{};
        if (l.Labels) |labels| {
            // `docker compose run` leaves one-off containers (migrations, shells). They are not
            // part of the project's services: starting them would run the job again.
            if (labels.map.get("com.docker.compose.oneoff")) |o| {
                if (std.ascii.eqlIgnoreCase(o, "true")) continue;
            }
            if (labels.map.get("com.docker.compose.project")) |p| {
                if (p.len > 0) project = p;
            }
            if (labels.map.get("com.docker.compose.service")) |s| {
                if (s.len > 0) service = s;
            }
            if (labels.map.get("com.docker.compose.depends_on")) |d| depends = try parseDepends(arena, d);
        }
        try containers.append(arena, .{ .id = l.Id, .name = name, .service = service, .image = l.Image, .state = l.State, .depends = depends });
        try projects_of.append(arena, project);
    }

    const complete = try inspectAll(arena, client, containers.items);
    for (containers.items) |*c| {
        if (c.up()) c.memory = readMemory(c.pid, c.id);
    }
    return .{ .projects = try group(arena, containers.items, projects_of.items), .complete = complete };
}

pub const Inspected = struct {
    State: struct {
        Status: []const u8 = "",
        Running: bool = false,
        Paused: bool = false,
        Restarting: bool = false,
        Pid: i32 = 0,
        ExitCode: i32 = 0,
        StartedAt: []const u8 = "",
        Health: ?struct { Status: []const u8 = "" } = null,
    } = .{},
    Config: struct { Healthcheck: ?struct { Test: ?[]const []const u8 = null } = null } = .{},
    HostConfig: ?struct { RestartPolicy: ?struct { Name: ?[]const u8 = null } = null } = null,
};

pub fn parseInspected(arena: Allocator, body: []const u8) ?Inspected {
    return std.json.parseFromSliceLeaky(Inspected, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

/// Restart policy, health and the process come only from inspecting each container.
/// A container Docker would not describe keeps its policy unknown, never a guess.
/// Looks every container up again. True when all answered.
fn inspectAll(arena: Allocator, client: docker.Client, containers: []Container) docker.Error!bool {
    var complete = true;
    var start: usize = 0;
    while (start < containers.len) : (start += docker.max_in_flight) {
        const part = containers[start..@min(start + docker.max_in_flight, containers.len)];
        const batch = try docker.Batch.init(arena, part.len);
        defer batch.closeRest();
        for (part, 0..) |c, i| {
            var target: [128]u8 = undefined;
            const path = std.fmt.bufPrint(&target, "/containers/{s}/json", .{c.id}) catch unreachable;
            batch.fds[i] = client.send("GET", path, null) catch null;
        }
        for (part, 0..) |*c, i| {
            complete = complete and batch.fds[i] != null;
            const fd = batch.take(i) orelse continue;
            const reply = client.finish(arena, fd, docker.timeout.quick) catch |e| switch (e) {
                error.Cancelled, error.OutOfMemory => |x| return x,
                else => {
                    complete = false;
                    continue;
                },
            };
            if (reply.status != 200) {
                complete = false;
                continue;
            }
            const info = parseInspected(arena, reply.body) orelse {
                complete = false;
                continue;
            };
            if (info.State.Status.len > 0) c.state = info.State.Status;
            // Only what Docker said counts. A reply without the field leaves it unknown, so
            // boot off can never skip a container whose policy it did not see.
            if (info.HostConfig) |h| if (h.RestartPolicy) |r| if (r.Name) |name| {
                c.policy = if (name.len > 0) name else "no";
            };
            c.started_before = info.State.StartedAt.len > 0 and !std.mem.startsWith(u8, info.State.StartedAt, "0001-");
            c.pid = info.State.Pid;
            if (std.mem.eql(u8, info.State.Status, "exited")) c.exit_code = info.State.ExitCode;
            if (info.State.Health) |h| c.health = h.Status;
            if (info.Config.Healthcheck) |h| if (h.Test) |t| {
                c.has_health_check = t.len > 0 and !std.mem.eql(u8, t[0], "NONE");
            };
        }
    }
    return complete;
}

/// Compose writes `service:condition:restart[:required]` items, comma separated.
pub fn parseDepends(arena: Allocator, label: []const u8) Allocator.Error![]const Dep {
    var list: std.ArrayList(Dep) = .empty;
    var items = std.mem.splitScalar(u8, label, ',');
    while (items.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " ");
        if (trimmed.len == 0) continue;
        var parts = std.mem.splitScalar(u8, trimmed, ':');
        const service = parts.first();
        if (service.len == 0) continue;
        // An unknown condition is treated as the strictest berth knows how to wait for.
        const condition = if (parts.next()) |c| Condition.parse(c) orelse .healthy else .started;
        _ = parts.next();
        const required = if (parts.next()) |r| !std.ascii.eqlIgnoreCase(r, "false") else true;
        try list.append(arena, .{ .service = service, .condition = condition, .required = required });
    }
    return list.toOwnedSlice(arena);
}

/// Compose projects in name order, then loose containers in name order.
pub fn group(arena: Allocator, containers: []Container, projects_of: []const ?[]const u8) Allocator.Error![]Project {
    var names: std.ArrayList([]const u8) = .empty;
    for (projects_of) |p| if (p) |name| {
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try names.append(arena, name);
    };
    std.mem.sort([]const u8, names.items, {}, lessText);

    var projects: std.ArrayList(Project) = .empty;
    for (names.items) |name| {
        var members: std.ArrayList(Container) = .empty;
        for (containers, projects_of) |c, p| {
            if (p != null and std.mem.eql(u8, p.?, name)) try members.append(arena, c);
        }
        std.mem.sort(Container, members.items, {}, lessContainer);
        try projects.append(arena, .{ .name = name, .loose = false, .ref = name, .containers = members.items });
    }
    var loose: std.ArrayList(Project) = .empty;
    for (containers, projects_of) |c, p| {
        if (p != null) continue;
        const one = try arena.alloc(Container, 1);
        one[0] = c;
        const clash = for (names.items) |n| {
            if (std.mem.eql(u8, n, c.name)) break true;
        } else false;
        const ref = if (clash) try std.fmt.allocPrint(arena, "/{s}", .{c.name}) else c.name;
        try loose.append(arena, .{ .name = c.name, .loose = true, .ref = ref, .containers = one });
    }
    std.mem.sort(Project, loose.items, {}, lessProject);
    try projects.appendSlice(arena, loose.items);
    return projects.items;
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn lessContainer(_: void, a: Container, b: Container) bool {
    return lessText({}, a.name, b.name);
}

fn lessProject(_: void, a: Project, b: Project) bool {
    return lessText({}, a.name, b.name);
}

/// Memory from the container's own cgroup (cgroup v2), found through its main process, so a
/// custom cgroup parent or rootless Docker works too. Anon + shmem bytes: file cache is left
/// out because the kernel hands it back the moment anything else needs it.
pub fn readMemory(pid: i32, id: []const u8) ?u64 {
    if (pid > 0) {
        var path: [64]u8 = undefined;
        var text: [4096]u8 = undefined;
        const proc = std.fmt.bufPrintSentinel(&path, "/proc/{d}/cgroup", .{pid}, 0) catch return null;
        if (readFile(proc, &text)) |lines| {
            if (containerCgroup(lines, id)) |rel| {
                var stat: [512]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&stat, "/sys/fs/cgroup{s}/memory.stat", .{rel}, 0) catch return null;
                var buf: [8192]u8 = undefined;
                if (readFile(z, &buf)) |s| if (parseStat(s)) |bytes| return bytes;
            }
        }
    }
    // The process is gone or hidden: try where Docker puts containers by default.
    const places = [_][]const u8{
        "/sys/fs/cgroup/system.slice/docker-{s}.scope/memory.stat",
        "/sys/fs/cgroup/docker/{s}/memory.stat",
    };
    inline for (places) |place| {
        var path: [256]u8 = undefined;
        var buf: [8192]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&path, place, .{id}, 0) catch return null;
        if (readFile(z, &buf)) |s| if (parseStat(s)) |bytes| return bytes;
    }
    return null;
}

/// The container's own cgroup from the `0::/path` line of /proc/PID/cgroup: the path up to
/// and including the part that names the container ID. A PID that does not lead to a cgroup
/// with this container's ID (another PID namespace, a reused PID) gives null, never someone
/// else's memory; a process that moved into a child cgroup still counts the whole container.
pub fn containerCgroup(text: []const u8, id: []const u8) ?[]const u8 {
    if (id.len < 12) return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0::/")) continue;
        const rel = line[3..];
        if (std.mem.indexOf(u8, rel, "..") != null) return null;
        // The group whose whole name is the container's: "<id>" (cgroupfs driver) or
        // "docker-<id>.scope" (systemd driver). A group merely containing the id is not it.
        var end: usize = 0;
        var parts = std.mem.splitScalar(u8, rel, '/');
        while (parts.next()) |part| {
            end += part.len + 1;
            if (isContainerGroup(part, id)) return rel[0 .. end - 1];
        }
        return null;
    }
    return null;
}

fn isContainerGroup(part: []const u8, id: []const u8) bool {
    if (std.mem.eql(u8, part, id)) return true;
    const pre = "docker-";
    const post = ".scope";
    return part.len == pre.len + id.len + post.len and std.mem.startsWith(u8, part, pre) and
        std.mem.endsWith(u8, part, post) and std.mem.eql(u8, part[pre.len .. pre.len + id.len], id);
}

pub fn readFile(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

pub fn parseStat(text: []const u8) ?u64 {
    var anon: ?u64 = null;
    var shmem: u64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const key = fields.next() orelse continue;
        const value = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, key, "anon")) anon = value;
        if (std.mem.eql(u8, key, "shmem")) shmem = value;
    }
    const a = anon orelse return null;
    return std.math.add(u64, a, shmem) catch null;
}

/// What must be true of a container before one that depends on it starts.
pub const Wait = enum {
    /// Running (not paused, not restarting).
    running,
    /// Its health check says healthy.
    healthy,
    /// Healthy when it has a health check, else running: for data stores found by image name.
    healthy_if_checked,
    /// Exited with code 0.
    completed,
};

/// One dependency edge: container `index` must be as `wait` says.
pub const Need = struct {
    index: usize,
    wait: Wait,
};

/// Start order, as waves. Each wave starts together, once every container in it has what it
/// needs, edge by edge: one service waiting for a job to finish never releases another that
/// waits for the same container to be healthy.
pub const Plan = struct {
    /// waves[i] lists container indexes.
    waves: [][]usize,
    /// needs[i]: what must hold before container i starts.
    needs: []const []const Need,
};

pub const PlanProblem = struct {
    container: []const u8 = "",
    message: []const u8 = "",
};

pub const PlanError = error{ Unplannable, OutOfMemory };

/// Compose `depends_on` decides when any container in the project carries it, checked up front:
/// a required service with no container, a health condition on a service with no health check,
/// or a cycle refuses the whole start before anything changes. Without `depends_on`, data stores
/// go first, and the rest start once they are healthy: what a Supabase stack needs.
/// With `lenient` (for stop) problems are ignored and every container still gets a wave.
pub fn plan(arena: Allocator, containers: []const Container, lenient: bool, problem: *PlanProblem) PlanError!Plan {
    const n = containers.len;
    const needs = try arena.alloc(std.ArrayList(Need), n);
    for (needs) |*l| l.* = .empty;

    var any_depends = false;
    for (containers) |c| any_depends = any_depends or c.depends.len > 0;

    if (any_depends) {
        for (containers, 0..) |c, i| for (c.depends) |d| {
            var found = false;
            for (containers, 0..) |other, j| {
                if (i == j or !std.mem.eql(u8, other.service, d.service)) continue;
                found = true;
                if (d.condition == .healthy and !other.has_health_check and !lenient) {
                    problem.* = .{ .container = c.name, .message = try std.fmt.allocPrint(arena, "waits for {s} to be healthy, but {s} has no health check", .{ d.service, other.name }) };
                    return error.Unplannable;
                }
                try needs[i].append(arena, .{ .index = j, .wait = switch (d.condition) {
                    .started => .running,
                    .healthy => .healthy,
                    .completed => .completed,
                } });
            }
            if (!found and d.required and !lenient) {
                problem.* = .{ .container = c.name, .message = try std.fmt.allocPrint(arena, "needs service {s}, which has no container", .{d.service}) };
                return error.Unplannable;
            }
        };
    } else {
        var stores: usize = 0;
        for (containers) |c| stores += @intFromBool(c.isDataStore());
        if (stores > 0 and stores < n) {
            for (containers, 0..) |c, i| {
                if (c.isDataStore()) continue;
                for (containers, 0..) |other, j| if (other.isDataStore()) try needs[i].append(arena, .{ .index = j, .wait = .healthy_if_checked });
            }
        }
    }

    // Kahn's algorithm in rounds: each round is a wave of everything whose needs are placed.
    const placed = try arena.alloc(bool, n);
    @memset(placed, false);
    var waves: std.ArrayList([]usize) = .empty;
    var left = n;
    while (left > 0) {
        var wave: std.ArrayList(usize) = .empty;
        for (needs, 0..) |need, i| {
            if (placed[i]) continue;
            const free = for (need.items) |d| {
                if (!placed[d.index]) break false;
            } else true;
            if (free) try wave.append(arena, i);
        }
        if (wave.items.len == 0) {
            if (!lenient) {
                for (containers, 0..) |c, i| if (!placed[i]) {
                    problem.* = .{ .container = c.name, .message = "is part of a depends_on cycle" };
                    break;
                };
                return error.Unplannable;
            }
            // Lenient: whatever is left goes last, together.
            for (placed, 0..) |p, i| if (!p) try wave.append(arena, i);
        }
        for (wave.items) |i| placed[i] = true;
        left -= wave.items.len;
        try waves.append(arena, wave.items);
    }
    const frozen = try arena.alloc([]const Need, n);
    for (frozen, needs) |*f, l| f.* = l.items;
    return .{ .waves = waves.items, .needs = frozen };
}

const testing = std.testing;

test "memory leaves out file cache" {
    try testing.expectEqual(@as(?u64, 5414912 + 8192), parseStat("anon 5414912\nfile 40701952\nkernel 5849088\nshmem 8192\n"));
    try testing.expectEqual(@as(?u64, null), parseStat("file 1\n"));
    try testing.expectEqual(@as(?u64, null), parseStat(""));
    try testing.expectEqual(@as(?u64, null), parseStat("anon 18446744073709551615\nshmem 1\n"));
}

test "the container's own cgroup, and nobody else's" {
    const id = "4f1e0c2a9b7d0000000000000000000000000000000000000000000000000000";
    try testing.expectEqualStrings("/system.slice/docker-" ++ id ++ ".scope", containerCgroup("0::/system.slice/docker-" ++ id ++ ".scope\n", id).?);
    try testing.expectEqualStrings("/custom/" ++ id, containerCgroup("0::/custom/" ++ id ++ "/init.scope\n", id).?);
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("0::/user.slice/user-1000.slice/session-2.scope\n", id));
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("12:memory:/docker/" ++ id ++ "\n", id));
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("0::/../" ++ id ++ "\n", id));
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("0::/x\n", "abc"));
    // A group that merely contains the id (a reused PID elsewhere) is not the container's.
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("0::/backup-" ++ id ++ "\n", id));
    try testing.expectEqual(@as(?[]const u8, null), containerCgroup("0::/system.slice/docker-" ++ id ++ ".scope.bak\n", id));
}

test "compose depends_on label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const deps = try parseDepends(arena.allocator(), "redis:service_started:false,postgres:service_healthy:true, ,:x,migrate:service_completed_successfully:false:false,odd:service_whatever");
    try testing.expectEqual(@as(usize, 4), deps.len);
    try testing.expectEqualStrings("redis", deps[0].service);
    try testing.expectEqual(Condition.started, deps[0].condition);
    try testing.expectEqual(Condition.healthy, deps[1].condition);
    try testing.expectEqual(Condition.completed, deps[2].condition);
    try testing.expect(!deps[2].required);
    try testing.expect(deps[1].required);
    try testing.expectEqual(Condition.healthy, deps[3].condition);
    try testing.expectEqual(@as(usize, 0), (try parseDepends(arena.allocator(), "")).len);
}

fn testContainer(name: []const u8, image: []const u8, depends: []const Dep) Container {
    return .{ .id = name, .name = name, .service = name, .image = image, .state = "exited", .depends = depends, .has_health_check = true };
}

fn testPlan(arena: Allocator, stack: []const Container) PlanError!Plan {
    var problem: PlanProblem = .{};
    return plan(arena, stack, false, &problem);
}

test "data stores first when compose says nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stack = [_]Container{
        testContainer("rest", "postgrest/postgrest:v14", &.{}),
        testContainer("db", "public.ecr.aws/supabase/postgres:17.6", &.{}),
        testContainer("meta", "supabase/postgres-meta:v0.1", &.{}),
    };
    const p = try testPlan(arena.allocator(), &stack);
    try testing.expectEqual(@as(usize, 2), p.waves.len);
    try testing.expectEqualSlices(usize, &.{1}, p.waves[0]);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, p.waves[1]);
    try testing.expectEqual(@as(usize, 0), p.needs[1].len);
    try testing.expectEqualSlices(Need, &.{.{ .index = 1, .wait = .healthy_if_checked }}, p.needs[0]);
}

test "compose depends_on decides the order and the waits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stack = [_]Container{
        testContainer("api", "app", &.{ .{ .service = "postgres", .condition = .healthy }, .{ .service = "cache", .condition = .started }, .{ .service = "migrate", .condition = .completed } }),
        testContainer("postgres", "postgres:18", &.{}),
        testContainer("cache", "redis:8", &.{}),
        testContainer("worker", "app", &.{.{ .service = "api", .condition = .started }}),
        testContainer("migrate", "app", &.{.{ .service = "postgres", .condition = .healthy }}),
    };
    const p = try testPlan(arena.allocator(), &stack);
    try testing.expectEqual(@as(usize, 4), p.waves.len);
    try testing.expectEqualSlices(usize, &.{ 1, 2 }, p.waves[0]);
    try testing.expectEqualSlices(usize, &.{4}, p.waves[1]);
    try testing.expectEqualSlices(usize, &.{0}, p.waves[2]);
    try testing.expectEqualSlices(usize, &.{3}, p.waves[3]);
    try testing.expectEqualSlices(Need, &.{ .{ .index = 1, .wait = .healthy }, .{ .index = 2, .wait = .running }, .{ .index = 4, .wait = .completed } }, p.needs[0]);
    try testing.expectEqualSlices(Need, &.{.{ .index = 0, .wait = .running }}, p.needs[3]);
    try testing.expectEqualSlices(Need, &.{.{ .index = 1, .wait = .healthy }}, p.needs[4]);
}

test "problems refuse the start before anything changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: PlanProblem = .{};
    const cycle = [_]Container{
        testContainer("a", "x", &.{.{ .service = "b", .condition = .started }}),
        testContainer("b", "x", &.{.{ .service = "a", .condition = .started }}),
    };
    try testing.expectError(error.Unplannable, plan(a, &cycle, false, &problem));
    try testing.expectEqualStrings("is part of a depends_on cycle", problem.message);
    const lenient = try plan(a, &cycle, true, &problem);
    var total: usize = 0;
    for (lenient.waves) |w| total += w.len;
    try testing.expectEqual(@as(usize, 2), total);

    const missing = [_]Container{testContainer("api", "x", &.{.{ .service = "db", .condition = .started }})};
    try testing.expectError(error.Unplannable, plan(a, &missing, false, &problem));
    const optional = [_]Container{testContainer("api", "x", &.{.{ .service = "db", .condition = .started, .required = false }})};
    _ = try plan(a, &optional, false, &problem);

    var unchecked = testContainer("db", "x", &.{});
    unchecked.has_health_check = false;
    const no_check = [_]Container{ testContainer("api", "x", &.{.{ .service = "db", .condition = .healthy }}), unchecked };
    try testing.expectError(error.Unplannable, plan(a, &no_check, false, &problem));
}

test "only real data stores count" {
    try testing.expect(testContainer("a", "postgres:18.4-alpine", &.{}).isDataStore());
    try testing.expect(testContainer("a", "public.ecr.aws/supabase/postgres:17.6.1", &.{}).isDataStore());
    try testing.expect(testContainer("a", "redis@sha256:abc", &.{}).isDataStore());
    try testing.expect(!testContainer("a", "public.ecr.aws/supabase/postgres-meta:v0.1", &.{}).isDataStore());
    try testing.expect(!testContainer("a", "kong:2.8", &.{}).isDataStore());
}

test "boot follows the restart policy, and never-started containers do not boot" {
    var c = testContainer("a", "x", &.{});
    try testing.expectEqual(@as(?bool, null), c.boots());
    c.policy = "always";
    try testing.expectEqual(@as(?bool, false), c.boots());
    c.started_before = true;
    try testing.expectEqual(@as(?bool, true), c.boots());
    c.policy = "unless-stopped";
    try testing.expectEqual(@as(?bool, false), c.boots());
    c.state = "paused";
    try testing.expectEqual(@as(?bool, true), c.boots());
    c.policy = "no";
    try testing.expectEqual(@as(?bool, false), c.boots());
}

test "names: projects, loose containers and the same name for both" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cs = [_]Container{ testContainer("shop", "x", &.{}), testContainer("shop-db", "x", &.{}), testContainer("solo", "x", &.{}) };
    const of = [_]?[]const u8{ null, "shop", null };
    const snap: Snapshot = .{ .projects = try group(arena.allocator(), &cs, &of) };
    try testing.expect(!snap.find("shop").?.loose);
    try testing.expect(snap.find("/shop").?.loose);
    try testing.expectEqualStrings("/shop", snap.find("/shop").?.ref);
    try testing.expect(snap.find("solo").?.loose);
    try testing.expectEqualStrings("solo", snap.find("/solo").?.ref);
    try testing.expectEqual(@as(?*Project, null), snap.find("/shop-db"));
    try testing.expectEqual(@as(?*Project, null), snap.find("nope"));
}
