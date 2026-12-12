const std = @import("std");

pub fn StealResult(comptime T: type) type {
    return union(enum) {
        item: T,
        empty,
        retry,
    };
}

/// One thread uses the owner. Any number of threads may share the stealer.
/// Both borrow the deque, which must stay at a stable address until all
/// users have stopped and the caller can deinit it.
pub fn MutexDeque(comptime T: type) type {
    return struct {
        const Self = @This();

        items: std.Deque(T) = .empty,
        mutex: std.Io.Mutex = .init,
        gpa: std.mem.Allocator,
        io: std.Io,

        pub fn init(gpa: std.mem.Allocator, io: std.Io) Self {
            return .{ .gpa = gpa, .io = io };
        }

        pub fn deinit(self: *Self) void {
            self.items.deinit(self.gpa);
        }

        pub fn owner(self: *Self) Owner {
            return .{ .deque = self };
        }

        pub fn stealer(self: *Self) Stealer {
            return .{ .deque = self };
        }

        pub const Owner = struct {
            deque: *Self,

            pub fn push(self: Owner, item: T) !void {
                const deque = self.deque;
                deque.mutex.lockUncancelable(deque.io);
                defer deque.mutex.unlock(deque.io);

                try deque.items.pushBack(deque.gpa, item);
            }

            pub fn pop(self: Owner) ?T {
                const deque = self.deque;
                deque.mutex.lockUncancelable(deque.io);
                defer deque.mutex.unlock(deque.io);

                return deque.items.popBack();
            }
        };

        pub const Stealer = struct {
            deque: *Self,

            pub fn steal(self: Stealer) StealResult(T) {
                const deque = self.deque;
                deque.mutex.lockUncancelable(deque.io);
                defer deque.mutex.unlock(deque.io);

                const item = deque.items.popFront() orelse return .empty;
                return .{ .item = item };
            }
        };
    };
}

const testing = std.testing;
const TestDeque = MutexDeque(usize);

test "owner pops in LIFO order and stealer takes in FIFO order" {
    var deque = TestDeque.init(testing.allocator, testing.io);
    defer deque.deinit();

    const owner = deque.owner();
    const stealer = deque.stealer();
    try testing.expect(owner.pop() == null);
    try testing.expect(stealer.steal() == .empty);

    for (0..4) |item| {
        try owner.push(item);
    }

    try testing.expectEqual(3, owner.pop());
    try testing.expectEqual(0, stealer.steal().item);
    try testing.expectEqual(1, stealer.steal().item);
    try testing.expectEqual(2, owner.pop());
    try testing.expect(stealer.steal() == .empty);
    try testing.expect(owner.pop() == null);
}

test "failed push leaves the deque accessible and empty" {
    var deque = TestDeque.init(testing.failing_allocator, testing.io);
    defer deque.deinit();

    const owner = deque.owner();
    try testing.expectError(error.OutOfMemory, owner.push(1));
    try testing.expect(owner.pop() == null);
    try testing.expect(deque.stealer().steal() == .empty);
}

const Start = struct {
    ready: std.atomic.Value(usize) = .init(0),
    go: std.Io.Event = .unset,

    fn wait(self: *Start) void {
        _ = self.ready.fetchAdd(1, .release);
        self.go.waitUncancelable(testing.io);
    }

    fn release(self: *Start, count: usize) void {
        while (self.ready.load(.acquire) != count) std.atomic.spinLoopHint();

        self.go.set(testing.io);
    }
};

test "only one of pop and steal gets the last item" {
    const Race = struct {
        fn run(
            stealer: TestDeque.Stealer,
            start: *Start,
            result: *StealResult(usize),
        ) void {
            start.wait();
            result.* = stealer.steal();
        }
    };

    var deque = TestDeque.init(testing.allocator, testing.io);
    defer deque.deinit();

    const owner = deque.owner();
    try owner.push(42);

    var start: Start = .{};
    var stolen: StealResult(usize) = undefined;
    const thread = try std.Thread.spawn(.{}, Race.run, .{
        deque.stealer(), &start, &stolen,
    });

    start.release(1);
    const popped = owner.pop();
    thread.join();

    if (popped) |item| {
        try testing.expectEqual(42, item);
        try testing.expect(stolen == .empty);
    } else {
        try testing.expectEqual(42, stolen.item);
    }

    try testing.expect(owner.pop() == null);
}

test "multiple stealers take every item exactly once" {
    const item_count = 1024;
    const Worker = struct {
        counts: [item_count]usize = @splat(0),

        fn run(self: *@This(), stealer: TestDeque.Stealer, start: *Start) void {
            start.wait();

            while (true) {
                switch (stealer.steal()) {
                    .item => |item| self.counts[item] += 1,
                    .empty => return,
                    .retry => continue,
                }
            }
        }
    };

    var deque = TestDeque.init(testing.allocator, testing.io);
    defer deque.deinit();

    const owner = deque.owner();

    for (0..item_count) |item| {
        try owner.push(item);
    }

    var start: Start = .{};
    var workers: [4]Worker = @splat(.{});
    var threads: [workers.len]std.Thread = undefined;
    var spawned: usize = 0;

    {
        defer {
            start.release(spawned);

            for (threads[0..spawned]) |thread| thread.join();
        }

        for (&workers, &threads) |*worker, *thread| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{
                worker, deque.stealer(), &start,
            });
            spawned += 1;
        }
    }

    for (0..item_count) |item| {
        var count: usize = 0;

        for (&workers) |*worker| count += worker.counts[item];

        try testing.expectEqual(1, count);
    }

    try testing.expect(owner.pop() == null);
}
