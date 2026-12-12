//! Interface for fetching equations to the worker.
const std = @import("std");
const Types = @import("types.zig");
const Equation = Types.Equation;

const Error = std.mem.Allocator.Error;

pub const EquationFetcher = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    fetch: *const fn (*anyopaque) ?Equation,
    push: *const fn (*anyopaque, Equation) Error!void,
    pushUrgent: *const fn (*anyopaque, Equation) Error!void,
    pushLazy: *const fn (*anyopaque, Equation) Error!void,
};

pub inline fn fetch(self: EquationFetcher) ?Equation {
    return self.vtable.fetch(self.ptr);
}

pub inline fn push(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.push(self.ptr, eq);
}

pub inline fn pushUrgent(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.pushUrgent(self.ptr, eq);
}

pub inline fn pushLazy(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.pushLazy(self.ptr, eq);
}

const ThreeDequeEquationFetcher = @import("fetcher/three_deque.zig");
const LockedEquationFetcher = @import("fetcher/locked.zig");
const WorkStealingFetcher = @import("fetcher/work_stealing.zig");

/// Owns one FIFO set per user. Multiple users share access through per-slot
/// locks and work stealing. Stop all users before deinitializing the pool.
pub const Pool = union(enum) {
    single: *ThreeDequeEquationFetcher,
    multi: *Multi,

    const Multi = struct {
        locals: []Local,
        fetchers: []EquationFetcher,
        stealing: WorkStealingFetcher,
    };

    const Local = struct {
        storage: ThreeDequeEquationFetcher,
        locked: LockedEquationFetcher,
    };

    pub fn init(gpa: std.mem.Allocator, count: usize) !Pool {
        if (count == 0) return error.InvalidSlotCount;

        if (count == 1) {
            const single = try gpa.create(ThreeDequeEquationFetcher);
            single.* = .init(gpa);
            return .{ .single = single };
        }

        const multi = try gpa.create(Multi);
        errdefer gpa.destroy(multi);

        const locals = try gpa.alloc(Local, count);
        errdefer gpa.free(locals);

        const fetchers = try gpa.alloc(EquationFetcher, count);
        errdefer gpa.free(fetchers);

        // Each lock borrows its storage at its final address. Different
        // slots can grow concurrently, so the allocator must be thread-safe.
        for (locals, fetchers) |*local, *fetcher| {
            local.storage = .init(gpa);
            local.locked = .init(local.storage.equationFetcher());
            fetcher.* = local.locked.equationFetcher();
        }
        errdefer for (locals) |*local| local.storage.deinit();

        multi.* = .{
            .locals = locals,
            .fetchers = fetchers,
            .stealing = try .init(gpa, fetchers),
        };
        return .{ .multi = multi };
    }

    pub fn deinit(self: Pool, gpa: std.mem.Allocator) void {
        switch (self) {
            .single => |single| {
                single.deinit();
                gpa.destroy(single);
            },
            .multi => |multi| {
                multi.stealing.deinit(gpa);
                gpa.free(multi.fetchers);

                for (multi.locals) |*local| local.storage.deinit();

                gpa.free(multi.locals);
                gpa.destroy(multi);
            },
        }
    }

    pub fn getUser(self: Pool, index: usize) EquationFetcher {
        return switch (self) {
            .single => |single| blk: {
                std.debug.assert(index == 0);
                break :blk single.equationFetcher();
            },
            .multi => |multi| multi.stealing.getUser(index),
        };
    }

    pub fn getVmUser(self: Pool) EquationFetcher {
        return switch (self) {
            .single => |single| single.equationFetcher(),
            .multi => |multi| multi.stealing.getVmUser(),
        };
    }
};

const Agent = Types.Agent;

test "a pool needs at least one user" {
    try std.testing.expectError(error.InvalidSlotCount, Pool.init(std.testing.allocator, 0));
}

fn testStorageAllocation(gpa: std.mem.Allocator, count: usize) !void {
    const storage = try Pool.init(gpa, count);
    defer storage.deinit(gpa);

    var agents: [2]Agent = undefined;
    const eq = Types.Equation{ .lhs = &agents[0], .rhs = &agents[1] };
    try storage.getVmUser().push(eq);

    for (0..count) |index| {
        const user = storage.getUser(index);
        try user.pushUrgent(eq);
        try user.pushLazy(eq);
    }
}

test "fetcher storage releases partial allocations and populated queues" {
    for ([_]usize{ 1, 4 }) |count| {
        try std.testing.checkAllAllocationFailures(
            std.testing.allocator,
            testStorageAllocation,
            .{count},
        );
    }
}

test "workers grow independent local queues concurrently" {
    const Writer = struct {
        user: EquationFetcher,
        agent: Agent = undefined,
        result: std.mem.Allocator.Error!void = {},

        fn run(self: *@This(), start: *std.Io.Event) void {
            start.waitUncancelable(std.testing.io);
            const eq = Types.Equation{ .lhs = &self.agent, .rhs = &self.agent };

            for (0..256) |_| {
                self.user.push(eq) catch |err| {
                    self.result = err;
                    return;
                };
            }
        }
    };

    const gpa = std.testing.allocator;
    const storage = try Pool.init(gpa, 2);
    defer storage.deinit(gpa);

    var first = Writer{ .user = storage.getUser(0) };
    var second = Writer{ .user = storage.getUser(1) };
    var start: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Writer.run, .{ &second, &start });
    start.set(std.testing.io);
    first.run(&start);
    thread.join();
    try first.result;
    try second.result;

    const agents = [_]*Agent{ &first.agent, &second.agent };

    for (storage.multi.fetchers, agents) |queue, agent| {
        for (0..256) |_| {
            const eq = queue.fetch() orelse return error.MissingEquation;
            try std.testing.expectEqual(agent, eq.lhs);
        }

        try std.testing.expect(queue.fetch() == null);
    }
}
