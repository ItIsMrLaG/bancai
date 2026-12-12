const std = @import("std");

/// Iterators and returned pointers borrow the slice. Keep its items at
/// stable addresses while either is in use.
pub fn Selector(comptime T: type, comptime Strategy: type) type {
    return struct {
        const Self = @This();

        strategy: Strategy,

        pub fn init(config: Strategy.Config) Self {
            return .{ .strategy = Strategy.init(config) };
        }

        pub fn select(self: *Self, items: []const T) ?*const T {
            var it = self.candidates(items);
            return it.next();
        }

        pub fn candidates(self: *Self, items: []const T) Iterator {
            return .{
                .items = items,
                .indices = self.strategy.indices(items.len),
            };
        }

        pub const Iterator = struct {
            items: []const T,
            indices: Strategy.Iterator,

            pub fn next(self: *Iterator) ?*const T {
                const index = self.indices.next() orelse return null;
                return &self.items[index];
            }
        };
    };
}

const RoundRobin = @import("round_robin.zig");
const expect = std.testing.expect;

test "empty slice has no candidates" {
    var selector = Selector(u8, RoundRobin).init(.{});
    try expect(selector.select(&.{}) == null);

    var it = selector.candidates(&.{});
    try expect(it.next() == null);
}

test "a single item is returned once per traversal" {
    const items = [_]u8{42};
    var selector = Selector(u8, RoundRobin).init(.{});
    try expect(selector.select(&items) == &items[0]);

    var it = selector.candidates(&items);
    try expect(it.next() == &items[0]);
    try expect(it.next() == null);
}

test "round robin visits each address once and wraps around" {
    const items = [_]u8{ 7, 7, 7 };
    var selector = Selector(u8, RoundRobin).init(.{ .start = 2 });
    var it = selector.candidates(&items);

    for ([_]usize{ 2, 0, 1 }) |index| {
        try expect(it.next() == &items[index]);
    }

    try expect(it.next() == null);
    try expect(it.next() == null);
    try expect(selector.select(&items) == &items[0]);
}

test "round robin advances after early exit and single selections" {
    const items = [_]u8{ 1, 2, 3 };
    var selector = Selector(u8, RoundRobin).init(.{});
    var it = selector.candidates(&items);
    try expect(it.next() == &items[0]);

    try expect(selector.select(&items) == &items[1]);
    try expect(selector.select(&items) == &items[2]);
    try expect(selector.select(&items) == &items[0]);
}
