//! Interface for fetching equations to the worker.
const std = @import("std");
const Types = @import("types.zig");
const Equation = Types.Equation;

const Error = std.mem.Allocator.Error;

pub const EquationFetcher = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const FetchResult = union(enum) {
    equation: Equation,
    retry,
    done,
};

pub const VTable = struct {
    fetch: *const fn (*anyopaque) FetchResult,
    push: *const fn (*anyopaque, Equation) Error!void,
    pushUrgent: *const fn (*anyopaque, Equation) Error!void,
    pushLazy: *const fn (*anyopaque, Equation) Error!void,
    completeEquation: *const fn (*anyopaque) void,
};

pub inline fn fetch(self: EquationFetcher) FetchResult {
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

/// Call once after a successful reduction, including a requeue via pushLazy.
pub inline fn completeEquation(self: EquationFetcher) void {
    self.vtable.completeEquation(self.ptr);
}

pub const LockedEquationFetcher = struct {
    const Self = @This();

    inner: EquationFetcher,
    mutex: std.atomic.Mutex = .unlocked,

    const vtable: VTable = .{
        .fetch = Self.fetch,
        .push = Self.push,
        .pushUrgent = Self.pushUrgent,
        .pushLazy = Self.pushLazy,
        .completeEquation = Self.completeEquation,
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

    // std.atomic.Mutex is lock-free (tryLock/unlock only) - spin until we
    // get it.
    fn lock(self: *Self) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn fetch(ctx: *anyopaque) FetchResult {
        const self: *Self = @ptrCast(@alignCast(ctx));

        self.lock();
        defer self.mutex.unlock();

        return self.inner.fetch();
    }

    fn push(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        self.lock();
        defer self.mutex.unlock();

        return self.inner.push(eq);
    }

    fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        self.lock();
        defer self.mutex.unlock();

        return self.inner.pushUrgent(eq);
    }

    fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        self.lock();
        defer self.mutex.unlock();

        return self.inner.pushLazy(eq);
    }

    fn completeEquation(_: *anyopaque) void {}
};

/// Works like a queue. Single-threaded only on its own - see
/// LockedEquationFetcher for sharing one across cores.
pub const ThreeDequeEquationFetcher = struct {
    const Self = @This();

    equation_deque: std.Deque(Equation),
    urgent_deque: std.Deque(Equation),
    lazy_deque: std.Deque(Equation),
    gpa: std.mem.Allocator,

    const vtable: VTable = .{
        .fetch = Self.fetch,
        .push = Self.push,
        .pushUrgent = Self.pushUrgent,
        .pushLazy = Self.pushLazy,
        .completeEquation = Self.completeEquation,
    };

    pub fn equationFetcher(self: *Self) EquationFetcher {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn fetch(ctx: *anyopaque) FetchResult {
        const self: *Self = @ptrCast(@alignCast(ctx));

        const eq = self.urgent_deque.popFront() orelse
            self.equation_deque.popFront() orelse
            self.lazy_deque.popFront() orelse return .done;

        return .{ .equation = eq };
    }

    pub fn completeEquation(_: *anyopaque) void {}

    pub fn push(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        try self.equation_deque.pushBack(self.gpa, eq);
    }

    pub fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        try self.urgent_deque.pushBack(self.gpa, eq);
    }

    pub fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        try self.lazy_deque.pushBack(self.gpa, eq);
    }

    pub fn init(gpa: std.mem.Allocator) Self {
        return .{
            .equation_deque = .empty,
            .urgent_deque = .empty,
            .lazy_deque = .empty,
            .gpa = gpa,
        };
    }
    pub fn deinit(self: *Self) void {
        self.equation_deque.deinit(self.gpa);
        self.urgent_deque.deinit(self.gpa);
        self.lazy_deque.deinit(self.gpa);
    }
};

test "LockedEquationFetcher preserves priority and FIFO order" {
    var three_deque = ThreeDequeEquationFetcher.init(std.testing.allocator);
    defer three_deque.deinit();

    var locked = LockedEquationFetcher.init(three_deque.equationFetcher());
    const fetcher = locked.equationFetcher();
    try std.testing.expect(fetcher.fetch() == .done);

    var agents: [5]Types.Agent = undefined;
    try fetcher.pushLazy(.{ .lhs = &agents[3], .rhs = &agents[4] });
    try fetcher.push(.{ .lhs = &agents[1], .rhs = &agents[4] });
    try fetcher.push(.{ .lhs = &agents[2], .rhs = &agents[4] });
    try fetcher.pushUrgent(.{ .lhs = &agents[0], .rhs = &agents[4] });

    for (agents[0..4]) |*agent| {
        const result = fetcher.fetch();
        try std.testing.expect(result == .equation);
        try std.testing.expectEqual(agent, result.equation.lhs);
        try std.testing.expectEqual(&agents[4], result.equation.rhs);
        fetcher.completeEquation();
    }

    try std.testing.expect(fetcher.fetch() == .done);
}

test "LockedEquationFetcher: getUser hands back a working copy of the fetcher" {
    const gpa = std.testing.allocator;

    var three_deque = ThreeDequeEquationFetcher.init(gpa);
    defer three_deque.deinit();

    var locked = LockedEquationFetcher.init(three_deque.equationFetcher());

    const fetcher = locked.getUser();
    try std.testing.expect(fetcher.fetch() == .done);

    var lagent = Types.Agent{ .id = 1, .ports = @splat(undefined) };
    var ragent = Types.Agent{ .id = 2, .ports = @splat(undefined) };
    const eq = Equation{ .lhs = &lagent, .rhs = &ragent };

    try fetcher.push(eq);
    const result = fetcher.fetch();
    try std.testing.expect(result == .equation);
    const fetched = result.equation;
    try std.testing.expectEqual(eq.lhs, fetched.lhs);
    try std.testing.expectEqual(eq.rhs, fetched.rhs);
    fetcher.completeEquation();
    try std.testing.expect(fetcher.fetch() == .done);
}
