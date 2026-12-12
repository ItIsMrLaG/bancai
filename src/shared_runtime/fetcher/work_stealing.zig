//! Each worker owns its search cursor and shares its locked queues with peers.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../equation_fetcher.zig");
const ThreeDequeEquationFetcher = @import("three_deque.zig");
const LockedEquationFetcher = @import("locked.zig");
const Selector = @import("../selection/selector.zig").Selector;
const RoundRobin = @import("../selection/round_robin.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();
const Selection = Selector(EquationFetcher, RoundRobin);

gpa: std.mem.Allocator,
locals: []Local,
fetchers: []EquationFetcher,
users: []User,

const Local = struct {
    storage: ThreeDequeEquationFetcher,
    locked: LockedEquationFetcher,
};

const User = struct {
    index: usize,
    fetchers: []const EquationFetcher,
    selector: Selection,

    const vtable: EquationFetcher.VTable = .{
        .fetch = fetch,
        .push = push,
        .pushUrgent = pushUrgent,
        .pushLazy = pushLazy,
    };

    fn fetch(ctx: *anyopaque) ?Equation {
        const self: *User = @ptrCast(@alignCast(ctx));
        return self.fetchers[self.index].fetch() orelse self.steal();
    }

    fn steal(self: *User) ?Equation {
        var candidates = self.selector.candidates(self.fetchers);

        while (candidates.next()) |candidate| {
            if (candidate == &self.fetchers[self.index]) continue;
            if (candidate.fetch()) |eq| return eq;
        }

        return null;
    }

    fn local(ctx: *anyopaque) EquationFetcher {
        const self: *User = @ptrCast(@alignCast(ctx));
        return self.fetchers[self.index];
    }

    fn push(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).push(eq);
    }

    fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).pushUrgent(eq);
    }

    fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).pushLazy(eq);
    }
};

/// The caller owns the pool. Concurrent growth of different slots requires
/// a thread-safe allocator.
pub fn init(gpa: std.mem.Allocator, count: usize) !*Self {
    if (count == 0) return error.InvalidSlotCount;

    const self = try gpa.create(Self);
    errdefer gpa.destroy(self);

    const locals = try gpa.alloc(Local, count);
    errdefer gpa.free(locals);

    const fetchers = try gpa.alloc(EquationFetcher, count);
    errdefer gpa.free(fetchers);

    const users = try gpa.alloc(User, count);
    errdefer gpa.free(users);

    // Link only final addresses. Peers must fetch directly from the locked
    // storage so a miss cannot start another user's search.
    for (locals, 0..) |*local, index| {
        local.storage = .init(gpa);
        local.locked = .init(local.storage.equationFetcher());
        fetchers[index] = local.locked.equationFetcher();
        users[index] = .{
            .index = index,
            .fetchers = fetchers,
            .selector = .init(.{ .start = index + 1 }),
        };
    }

    self.* = .{
        .gpa = gpa,
        .locals = locals,
        .fetchers = fetchers,
        .users = users,
    };
    return self;
}

/// Stop all users before releasing the pool and its queues.
pub fn deinit(self: *Self) void {
    const gpa = self.gpa;

    for (self.locals) |*local| local.storage.deinit();

    gpa.free(self.users);
    gpa.free(self.fetchers);
    gpa.free(self.locals);
    gpa.destroy(self);
}

/// Copies borrow the same cursor. Use one worker thread per index.
pub fn getUser(self: *Self, index: usize) EquationFetcher {
    return .{ .ptr = &self.users[index], .vtable = &User.vtable };
}

/// Borrows slot zero without accessing its worker's cursor.
pub fn getVmUser(self: *Self) EquationFetcher {
    return self.fetchers[0];
}

const testing = std.testing;

test "a pool needs at least one slot" {
    try testing.expectError(error.InvalidSlotCount, init(testing.allocator, 0));
}

test "one slot never steals from itself" {
    const pool = try init(testing.allocator, 1);
    defer pool.deinit();

    const user = pool.getUser(0);
    try testing.expect(user.fetch() == null);

    var agents: [2]Types.Agent = undefined;
    try user.push(.{ .lhs = &agents[0], .rhs = &agents[1] });
    try testing.expect(pool.users[0].steal() == null);
    try testing.expect(user.fetch().?.lhs == &agents[0]);
    try testing.expect(user.fetch() == null);
}

test "local FIFO queues take priority over urgent work at a peer" {
    const pool = try init(testing.allocator, 2);
    defer pool.deinit();

    const user = pool.getUser(1);
    var agents: [8]Types.Agent = undefined;
    try pool.getUser(0).pushUrgent(.{ .lhs = &agents[6], .rhs = &agents[7] });

    for (0..2) |i| {
        try user.pushLazy(.{ .lhs = &agents[4 + i], .rhs = &agents[7] });
        try user.push(.{ .lhs = &agents[2 + i], .rhs = &agents[7] });
        try user.pushUrgent(.{ .lhs = &agents[i], .rhs = &agents[7] });
    }

    for (agents[0..7]) |*agent| {
        const eq = user.fetch() orelse return error.MissingEquation;
        try testing.expectEqual(agent, eq.lhs);
        try testing.expectEqual(&agents[7], eq.rhs);
    }

    try testing.expect(user.fetch() == null);
}

test "each user rotates peers after early success and wraps past its own slot" {
    const pool = try init(testing.allocator, 4);
    defer pool.deinit();

    var agents: [5]Types.Agent = undefined;

    for ([_]usize{ 0, 2, 3 }) |index| {
        const eq = Equation{ .lhs = &agents[index], .rhs = &agents[4] };
        try pool.getUser(index).push(eq);
        try pool.getUser(index).push(eq);
    }

    const user = pool.getUser(1);

    for ([_]usize{ 2, 3, 0, 2, 3, 0 }) |index| {
        const eq = user.fetch() orelse return error.MissingEquation;
        try testing.expectEqual(&agents[index], eq.lhs);
    }

    try testing.expect(user.fetch() == null);
}

test "VM only accesses slot zero and a worker can steal its publications" {
    const pool = try init(testing.allocator, 3);
    defer pool.deinit();

    var agents: [3]Types.Agent = undefined;
    const vm = pool.getVmUser();
    const user = pool.getUser(1);
    try user.push(.{ .lhs = &agents[0], .rhs = &agents[2] });
    try testing.expect(vm.fetch() == null);
    try testing.expect(user.fetch().?.lhs == &agents[0]);

    try vm.push(.{ .lhs = &agents[1], .rhs = &agents[2] });
    try testing.expect(user.fetch().?.lhs == &agents[1]);
    try testing.expect(vm.fetch() == null);
}

fn allocateAndPublish(gpa: std.mem.Allocator) !void {
    const pool = try init(gpa, 3);
    defer pool.deinit();

    var agents: [2]Types.Agent = undefined;
    const eq = Equation{ .lhs = &agents[0], .rhs = &agents[1] };

    for (0..3) |index| {
        const user = pool.getUser(index);
        try user.push(eq);
        try user.pushUrgent(eq);
        try user.pushLazy(eq);
    }
}

test "allocation failures release partial pools and populated queues" {
    try testing.checkAllAllocationFailures(testing.allocator, allocateAndPublish, .{});
}

test "failed insertion leaves existing work available to peers" {
    var allocator = testing.FailingAllocator.init(testing.allocator, .{});
    const pool = try init(allocator.allocator(), 2);
    defer pool.deinit();

    var agents: [3]Types.Agent = undefined;
    const user = pool.getUser(0);
    try user.push(.{ .lhs = &agents[0], .rhs = &agents[2] });
    allocator.fail_index = allocator.alloc_index;
    try testing.expectError(error.OutOfMemory, user.pushUrgent(.{
        .lhs = &agents[1],
        .rhs = &agents[2],
    }));

    try testing.expect(pool.getUser(1).fetch().?.lhs == &agents[0]);
    try testing.expect(user.fetch() == null);
}

fn raceForWork(comptime count: usize) !void {
    const Start = struct {
        ready: std.atomic.Value(usize) = .init(0),
        go: std.Io.Event = .unset,
    };
    const Worker = struct {
        counts: [count]usize = @splat(0),

        fn run(self: *@This(), user: EquationFetcher, start: *Start) void {
            _ = start.ready.fetchAdd(1, .release);
            start.go.waitUncancelable(testing.io);
            self.drain(user);
        }

        fn drain(self: *@This(), user: EquationFetcher) void {
            while (user.fetch()) |eq| {
                self.counts[eq.lhs.id] += 1;
            }
        }
    };

    var workers: [4]Worker = @splat(.{});
    const pool = try init(testing.allocator, workers.len);
    defer pool.deinit();

    var agents: [count]Types.Agent = undefined;

    for (&agents, 0..) |*agent, index| {
        agent.* = .{ .id = @intCast(index) };
    }

    const owner = pool.getUser(0);
    const initial = (count + 1) / 2;

    for (agents[0..initial]) |*agent| {
        try owner.push(.{ .lhs = agent, .rhs = &agents[0] });
    }

    var start: Start = .{};
    var threads: [workers.len - 1]std.Thread = undefined;
    var spawned: usize = 0;

    {
        defer {
            // Release any waiting threads even if a later spawn failed.
            start.go.set(testing.io);

            for (threads[0..spawned]) |thread| thread.join();
        }

        for (&threads, 1..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{
                &workers[index], pool.getUser(index), &start,
            });
            spawned += 1;
        }

        while (start.ready.load(.acquire) != spawned) std.atomic.spinLoopHint();

        start.go.set(testing.io);

        // Publish the remaining pairs while peers drain the first batch.
        for (agents[initial..]) |*agent| {
            try owner.push(.{ .lhs = agent, .rhs = &agents[0] });
        }

        workers[0].drain(owner);
    }

    for (0..count) |index| {
        var total: usize = 0;

        for (&workers) |*worker| total += worker.counts[index];

        try testing.expectEqual(1, total);
    }

    try testing.expect(owner.fetch() == null);
}

test "only one worker gets the last equation" {
    try raceForWork(1);
}

test "concurrent publication and stealing deliver every equation exactly once" {
    try raceForWork(1024);
}
