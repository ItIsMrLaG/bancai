//! Borrows the inner fetcher. All users share this wrapper and its spinlock.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../equation_fetcher.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

inner: EquationFetcher,
mutex: std.atomic.Mutex = .unlocked,

const vtable: EquationFetcher.VTable = .{
    .fetch = Self.fetch,
    .push = Self.push,
    .pushUrgent = Self.pushUrgent,
    .pushLazy = Self.pushLazy,
};

pub fn init(inner: EquationFetcher) Self {
    return .{ .inner = inner };
}

pub fn equationFetcher(self: *Self) EquationFetcher {
    return .{ .ptr = self, .vtable = &vtable };
}

pub fn getUser(self: *Self) EquationFetcher {
    return self.equationFetcher();
}

fn lock(self: *Self) void {
    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
}

fn fetch(ctx: *anyopaque) ?Equation {
    const self: *Self = @ptrCast(@alignCast(ctx));

    self.lock();
    defer self.mutex.unlock();

    return self.inner.fetch();
}

fn publish(ctx: *anyopaque, eq: Equation, comptime enqueue: anytype) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.lock();
    defer self.mutex.unlock();

    try enqueue(self.inner, eq);
}

fn push(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.push);
}

fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.pushUrgent);
}

fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.pushLazy);
}

const ThreeDequeEquationFetcher = @import("three_deque.zig");

test "LockedEquationFetcher users share all three queues" {
    var storage = ThreeDequeEquationFetcher.init(std.testing.allocator);
    defer storage.deinit();

    var locked = Self.init(storage.equationFetcher());
    const producer = locked.equationFetcher();
    const worker = locked.getUser();
    var agents: [4]Types.Agent = undefined;
    try producer.pushLazy(.{ .lhs = &agents[2], .rhs = &agents[3] });
    try worker.push(.{ .lhs = &agents[1], .rhs = &agents[3] });
    try producer.pushUrgent(.{ .lhs = &agents[0], .rhs = &agents[3] });

    try std.testing.expect(worker.fetch().?.lhs == &agents[0]);
    try std.testing.expect(producer.fetch().?.lhs == &agents[1]);
    try std.testing.expect(worker.fetch().?.lhs == &agents[2]);
    try std.testing.expect(producer.fetch() == null);
}

test "failed publications leave the queues accessible and empty" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var queues = ThreeDequeEquationFetcher.init(allocator.allocator());
    defer queues.deinit();

    var locked = Self.init(queues.equationFetcher());
    const worker = locked.getUser();
    var agents: [2]Types.Agent = undefined;
    const eq = Equation{ .lhs = &agents[0], .rhs = &agents[1] };

    allocator.fail_index = 0;
    try std.testing.expectError(error.OutOfMemory, worker.push(eq));
    try std.testing.expect(worker.fetch() == null);

    allocator.fail_index = 1;
    try worker.push(eq);
    try std.testing.expect(worker.fetch() != null);
    try std.testing.expectError(error.OutOfMemory, worker.pushUrgent(eq));
    try std.testing.expectError(error.OutOfMemory, worker.pushLazy(eq));
    try std.testing.expect(worker.fetch() == null);
}
