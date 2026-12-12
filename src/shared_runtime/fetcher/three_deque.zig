//! Owns three FIFO queues. Concurrent users must share a locked wrapper.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../equation_fetcher.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

equation_deque: std.Deque(Equation),
urgent_deque: std.Deque(Equation),
lazy_deque: std.Deque(Equation),
gpa: std.mem.Allocator,

const vtable: EquationFetcher.VTable = .{
    .fetch = Self.fetch,
    .push = Self.push,
    .pushUrgent = Self.pushUrgent,
    .pushLazy = Self.pushLazy,
};

pub fn equationFetcher(self: *Self) EquationFetcher {
    return .{ .ptr = self, .vtable = &vtable };
}

fn fetch(ctx: *anyopaque) ?Equation {
    const self: *Self = @ptrCast(@alignCast(ctx));

    return self.urgent_deque.popFront() orelse
        self.equation_deque.popFront() orelse
        self.lazy_deque.popFront();
}

fn push(ctx: *anyopaque, eq: Equation) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    try self.equation_deque.pushBack(self.gpa, eq);
}

fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    try self.urgent_deque.pushBack(self.gpa, eq);
}

fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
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

test "ThreeDequeEquationFetcher preserves priority and FIFO within each queue" {
    var storage = Self.init(std.testing.allocator);
    defer storage.deinit();

    const fetcher = storage.equationFetcher();
    try std.testing.expect(fetcher.fetch() == null);

    var agents: [7]Types.Agent = undefined;

    for (0..2) |i| {
        try fetcher.pushLazy(.{ .lhs = &agents[4 + i], .rhs = &agents[6] });
        try fetcher.push(.{ .lhs = &agents[2 + i], .rhs = &agents[6] });
        try fetcher.pushUrgent(.{ .lhs = &agents[i], .rhs = &agents[6] });
    }

    for (agents[0..6]) |*agent| {
        const result = fetcher.fetch() orelse return error.MissingEquation;
        try std.testing.expectEqual(agent, result.lhs);
        try std.testing.expectEqual(&agents[6], result.rhs);
    }

    try std.testing.expect(fetcher.fetch() == null);
}
