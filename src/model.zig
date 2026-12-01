//! What berth knows about: containers, grouped into projects, with the memory they hold and
//! whether they start at boot. Loading asks Docker once for the list and once per container
//! (all at the same time) for the restart policy and health, then reads memory from the kernel.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const docker = @import("docker.zig");

pub const Boot = enum {
    yes,
    no,
    some,

    pub fn word(self: Boot) []const u8 {
        return @tagName(self);
    }
};

pub const Dep = struct {
    service: []const u8,
    /// Compose `condition: service_healthy`: wait for the health check, not just the start.
    healthy: bool,
};

pub const Container = struct {
    id: []const u8,
    name: []const u8,
    /// The Compose service name, or the container name when there is none.
    service: []const u8,
    image: []const u8,
    /// Docker's state: running, exited, created, paused, restarting, removing or dead.
    state: []const u8,
    /// healthy, unhealthy or starting; null without a health check.
    health: ?[]const u8 = null,
    /// Docker's restart policy: no, always, unless-stopped or on-failure.
    policy: []const u8 = "no",
    /// Memory the container really holds (anonymous plus shared), not counting file cache.
    memory: ?u64 = null,
    depends: []const Dep = &.{},

    pub fn running(self: Container) bool {
        return std.mem.eql(u8, self.state, "running") or std.mem.eql(u8, self.state, "restarting");
    }

    /// Whether Docker will start it when it starts, at boot. `unless-stopped` follows the
    /// last start or stop, so a stopped one stays stopped.
    pub fn boots(self: Container) bool {
        if (std.mem.eql(u8, self.policy, "always")) return true;
        if (std.mem.eql(u8, self.policy, "unless-stopped")) return self.running();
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
    containers: []Container,

    pub fn runningCount(self: Project) usize {
        var n: usize = 0;
        for (self.containers) |c| n += @intFromBool(c.running());
        return n;
    }

    /// Null when the kernel did not say for any running container.
    pub fn memory(self: Project) ?u64 {
        var total: u64 = 0;
        var known = false;
        for (self.containers) |c| if (c.memory) |m| {
            total += m;
            known = true;
        };
        return if (known) total else null;
    }

    pub fn boot(self: Project) Boot {
        var yes: usize = 0;
        for (self.containers) |c| yes += @intFromBool(c.boots());
        if (yes == 0) return .no;
        if (yes == self.containers.len) return .yes;
        return .some;
    }

    pub fn state(self: Project) []const u8 {
        const n = self.runningCount();
        if (n == 0) return "stopped";
        if (n == self.containers.len) return "running";
        return "partial";
    }
};

pub const Snapshot = struct {
    projects: []Project,

    pub fn find(self: Snapshot, name: []const u8) ?*Project {
        for (self.projects) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
};

/// Asks Docker for every container and groups them. Everything lives in `arena`.
pub fn load(arena: Allocator, client: docker.Client) docker.Error!Snapshot {
    const reply = try client.call(arena, "GET", "/containers/json?all=1", null);
    if (reply.status != 200) {
        docker.remember(arena, reply);
        return error.DockerSaidNo;
    }
    const Listed = struct {
        Id: []const u8,
        Names: []const []const u8 = &.{},
        Image: []const u8 = "",
        State: []const u8 = "",
        Labels: ?std.json.ArrayHashMap([]const u8) = null,
    };
    const listed = std.json.parseFromSliceLeaky([]Listed, arena, reply.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadReply;

    const containers = try arena.alloc(Container, listed.len);
    const projects_of = try arena.alloc(?[]const u8, listed.len);
    for (listed, containers, projects_of) |l, *c, *project| {
        var name: []const u8 = if (l.Names.len > 0) l.Names[0] else l.Id;
        if (name.len > 0 and name[0] == '/') name = name[1..];
        project.* = null;
        var service = name;
        var depends: []const Dep = &.{};
        if (l.Labels) |labels| {
            if (labels.map.get("com.docker.compose.project")) |p| {
                if (p.len > 0) project.* = p;
            }
            if (labels.map.get("com.docker.compose.service")) |s| {
                if (s.len > 0) service = s;
            }
            if (labels.map.get("com.docker.compose.depends_on")) |d| depends = try parseDepends(arena, d);
        }
        c.* = .{ .id = l.Id, .name = name, .service = service, .image = l.Image, .state = l.State, .depends = depends };
    }

    try inspectAll(arena, client, containers);
    for (containers) |*c| {
        if (c.running()) c.memory = readMemory(c.id);
    }
    return .{ .projects = try group(arena, containers, projects_of) };
}

/// Restart policy and health come only from inspecting each container. All are asked at once.
fn inspectAll(arena: Allocator, client: docker.Client, containers: []Container) docker.Error!void {
    const fds = try arena.alloc(?i32, containers.len);
    for (containers, fds) |c, *fd| {
        var target: [128]u8 = undefined;
        fd.* = client.send("GET", std.fmt.bufPrint(&target, "/containers/{s}/json", .{c.id}) catch return error.BadReply, null) catch null;
    }
    const Inspected = struct {
        State: struct { Health: ?struct { Status: []const u8 = "" } = null } = .{},
        HostConfig: struct { RestartPolicy: struct { Name: []const u8 = "" } = .{} } = .{},
    };
    for (containers, fds) |*c, fd| {
        const reply = client.finish(arena, fd orelse continue) catch continue;
        if (reply.status != 200) continue;
        const info = std.json.parseFromSliceLeaky(Inspected, arena, reply.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (info.HostConfig.RestartPolicy.Name.len > 0) c.policy = info.HostConfig.RestartPolicy.Name;
        if (info.State.Health) |h| c.health = h.Status;
    }
}

/// Compose writes `service:condition:restart` pairs, comma separated.
pub fn parseDepends(arena: Allocator, label: []const u8) Allocator.Error![]const Dep {
    var list: std.ArrayList(Dep) = .empty;
    var items = std.mem.splitScalar(u8, label, ',');
    while (items.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " ");
        if (trimmed.len == 0) continue;
        var parts = std.mem.splitScalar(u8, trimmed, ':');
        const service = parts.first();
        if (service.len == 0) continue;
        const condition = parts.next() orelse "service_started";
        try list.append(arena, .{ .service = service, .healthy = std.mem.eql(u8, condition, "service_healthy") });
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
        try projects.append(arena, .{ .name = name, .loose = false, .containers = members.items });
    }
    var loose: std.ArrayList(Project) = .empty;
    for (containers, projects_of) |c, p| {
        if (p != null) continue;
        const one = try arena.alloc(Container, 1);
        one[0] = c;
        try loose.append(arena, .{ .name = c.name, .loose = true, .containers = one });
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

/// Memory from the container's cgroup: anon + shmem bytes. File cache is left out because the
/// kernel hands it back the moment anything else needs it.
pub fn readMemory(id: []const u8) ?u64 {
    const places = [_][]const u8{
        "/sys/fs/cgroup/system.slice/docker-{s}.scope/memory.stat",
        "/sys/fs/cgroup/docker/{s}/memory.stat",
    };
    inline for (places) |place| {
        var path: [256]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&path, place, .{id}, 0) catch return null;
        if (readStat(z)) |bytes| return bytes;
    }
    return null;
}

fn readStat(path: [:0]const u8) ?u64 {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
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
    return parseStat(buf[0..len]);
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
    return if (anon) |a| a + shmem else null;
}

/// Start order, as waves. Each wave starts together. Before a wave starts, the containers it
/// waits for must be healthy (when they have a health check) or at least running.
pub const Plan = struct {
    /// wave[i] lists container indexes.
    waves: [][]usize,
    /// Per container: wait for its health check before the next wave.
    wait_healthy: []bool,
};

/// Compose `depends_on` decides when any container in the project carries it. Without it,
/// data stores go first and must be healthy before the rest start: what a Supabase stack needs.
pub fn plan(arena: Allocator, containers: []const Container) Allocator.Error!Plan {
    const n = containers.len;
    const level = try arena.alloc(usize, n);
    const wait_healthy = try arena.alloc(bool, n);
    @memset(level, 0);
    @memset(wait_healthy, false);

    var any_depends = false;
    for (containers) |c| any_depends = any_depends or c.depends.len > 0;

    if (any_depends) {
        for (containers) |c| for (c.depends) |d| for (containers, 0..) |other, j| {
            if (d.healthy and std.mem.eql(u8, other.service, d.service)) wait_healthy[j] = true;
        };
        // Longest chain of dependencies; n rounds is enough without a cycle, and stops one.
        var round: usize = 0;
        while (round < n) : (round += 1) {
            var changed = false;
            for (containers, 0..) |c, i| for (c.depends) |d| for (containers, 0..) |other, j| {
                if (i != j and std.mem.eql(u8, other.service, d.service) and level[i] < level[j] + 1) {
                    level[i] = level[j] + 1;
                    changed = true;
                }
            };
            if (!changed) break;
        }
        for (level) |*l| l.* = @min(l.*, n);
    } else {
        var stores: usize = 0;
        for (containers) |c| stores += @intFromBool(c.isDataStore());
        if (stores > 0 and stores < n) {
            for (containers, 0..) |c, i| {
                if (c.isDataStore()) wait_healthy[i] = true else level[i] = 1;
            }
        }
    }

    var top: usize = 0;
    for (level) |l| top = @max(top, l);
    const waves = try arena.alloc([]usize, top + 1);
    for (waves, 0..) |*wave, w| {
        var members: std.ArrayList(usize) = .empty;
        for (level, 0..) |l, i| if (l == w) try members.append(arena, i);
        wave.* = members.items;
    }
    return .{ .waves = waves, .wait_healthy = wait_healthy };
}

test "memory leaves out file cache" {
    try std.testing.expectEqual(@as(?u64, 5414912 + 8192), parseStat("anon 5414912\nfile 40701952\nkernel 5849088\nshmem 8192\n"));
    try std.testing.expectEqual(@as(?u64, null), parseStat("file 1\n"));
    try std.testing.expectEqual(@as(?u64, null), parseStat(""));
}

test "compose depends_on label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const deps = try parseDepends(arena.allocator(), "redis:service_started:false,postgres:service_healthy:true, ,:x");
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expectEqualStrings("redis", deps[0].service);
    try std.testing.expect(!deps[0].healthy);
    try std.testing.expectEqualStrings("postgres", deps[1].service);
    try std.testing.expect(deps[1].healthy);
    try std.testing.expectEqual(@as(usize, 0), (try parseDepends(arena.allocator(), "")).len);
}

fn testContainer(name: []const u8, image: []const u8, depends: []const Dep) Container {
    return .{ .id = name, .name = name, .service = name, .image = image, .state = "exited", .depends = depends };
}

test "data stores first when compose says nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stack = [_]Container{
        testContainer("rest", "postgrest/postgrest:v14", &.{}),
        testContainer("db", "public.ecr.aws/supabase/postgres:17.6", &.{}),
        testContainer("meta", "supabase/postgres-meta:v0.1", &.{}),
    };
    const p = try plan(arena.allocator(), &stack);
    try std.testing.expectEqual(@as(usize, 2), p.waves.len);
    try std.testing.expectEqualSlices(usize, &.{1}, p.waves[0]);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, p.waves[1]);
    try std.testing.expect(p.wait_healthy[1]);
    try std.testing.expect(!p.wait_healthy[0]);
}

test "compose depends_on decides the order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stack = [_]Container{
        testContainer("api", "app", &.{ .{ .service = "postgres", .healthy = true }, .{ .service = "cache", .healthy = false } }),
        testContainer("postgres", "postgres:18", &.{}),
        testContainer("cache", "redis:8", &.{}),
        testContainer("worker", "app", &.{.{ .service = "api", .healthy = false }}),
    };
    const p = try plan(arena.allocator(), &stack);
    try std.testing.expectEqual(@as(usize, 3), p.waves.len);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, p.waves[0]);
    try std.testing.expectEqualSlices(usize, &.{0}, p.waves[1]);
    try std.testing.expectEqualSlices(usize, &.{3}, p.waves[2]);
    try std.testing.expect(p.wait_healthy[1]);
    try std.testing.expect(!p.wait_healthy[2]);
}

test "a dependency cycle still ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stack = [_]Container{
        testContainer("a", "x", &.{.{ .service = "b", .healthy = false }}),
        testContainer("b", "x", &.{.{ .service = "a", .healthy = false }}),
    };
    const p = try plan(arena.allocator(), &stack);
    var total: usize = 0;
    for (p.waves) |w| total += w.len;
    try std.testing.expectEqual(@as(usize, 2), total);
}

test "only real data stores count" {
    try std.testing.expect(testContainer("a", "postgres:18.4-alpine", &.{}).isDataStore());
    try std.testing.expect(testContainer("a", "public.ecr.aws/supabase/postgres:17.6.1", &.{}).isDataStore());
    try std.testing.expect(testContainer("a", "redis@sha256:abc", &.{}).isDataStore());
    try std.testing.expect(!testContainer("a", "public.ecr.aws/supabase/postgres-meta:v0.1", &.{}).isDataStore());
    try std.testing.expect(!testContainer("a", "kong:2.8", &.{}).isDataStore());
}

test "boot follows the restart policy" {
    var c = testContainer("a", "x", &.{});
    c.policy = "always";
    try std.testing.expect(c.boots());
    c.policy = "unless-stopped";
    try std.testing.expect(!c.boots());
    c.state = "running";
    try std.testing.expect(c.boots());
    c.policy = "no";
    try std.testing.expect(!c.boots());
}
