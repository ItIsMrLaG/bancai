//! Heaps and equation fetcher shared by every core of the VM.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const EquationFetcher = Runtime.EquationFetcher;
const Types = Runtime.Types;
const Agent = Types.Agent;
const Name = Types.Name;
const EquationUnnormalized = Types.EquationUnnormalized;

const Core = @import("core.zig");
const Config = @import("config.zig").Config;
const Link = @import("link.zig");

pub const GlobalCtx = struct {
    agent_heap: Memory.Heap(Agent),
    name_heap: Memory.Heap(Name),
    fetcher_storage: FetcherStorage,

    /// Multithreaded cores share locked heaps.
    locked: bool,

    /// The VM core gets the heaps and fetcher directly, so only one such ctx may exist.
    vm_local_taken: bool = false,

    // Only the VM deinitializes the storage. Copies of GlobalCtx borrow it.
    const FetcherStorage = union(enum) {
        single: *Runtime.ThreeDequeEquationFetcher,
        multi: *Multi,

        const Multi = struct {
            locals: []Local,
            fetchers: []EquationFetcher,
            pool: Runtime.WorkStealingFetcher,
        };

        const Local = struct {
            storage: Runtime.ThreeDequeEquationFetcher,
            locked: Runtime.LockedEquationFetcher,
        };

        fn init(gpa: std.mem.Allocator, count: usize) !FetcherStorage {
            if (count == 1) {
                const single = try gpa.create(Runtime.ThreeDequeEquationFetcher);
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
                .pool = try .init(gpa, fetchers),
            };
            return .{ .multi = multi };
        }

        fn deinit(self: FetcherStorage, gpa: std.mem.Allocator) void {
            switch (self) {
                .single => |single| {
                    single.deinit();
                    gpa.destroy(single);
                },
                .multi => |multi| {
                    multi.pool.deinit(gpa);
                    gpa.free(multi.fetchers);

                    for (multi.locals) |*local| local.storage.deinit();

                    gpa.free(multi.locals);
                    gpa.destroy(multi);
                },
            }
        }

        fn getVmUser(self: FetcherStorage) EquationFetcher {
            return switch (self) {
                .single => |single| single.equationFetcher(),
                .multi => |multi| multi.pool.getVmUser(),
            };
        }
    };

    fn HeapType(comptime T: type) type {
        switch (BuildConfig.heap) {
            .basic => return Memory.BasicHeap(T),
            .objpool => return Memory.ObjPool(T),
        }
    }

    fn LockedHeapType(comptime T: type) type {
        return Memory.LockedHeap(T);
    }

    fn heapInit(
        comptime T: type,
        heap_size: usize,
        locked: bool,
        gpa: std.mem.Allocator,
    ) !Memory.Heap(T) {
        const basic_heap = try gpa.create(HeapType(T));
        errdefer gpa.destroy(basic_heap);

        basic_heap.* = switch (BuildConfig.heap) {
            .basic => try Memory.BasicHeap(T).init(gpa, heap_size),
            .objpool => try Memory.ObjPool(T).init(gpa, heap_size),
        };
        errdefer basic_heap.deinit(gpa);

        if (!locked) {
            return basic_heap.heap();
        }

        const locked_heap = try gpa.create(LockedHeapType(T));
        locked_heap.* = LockedHeapType(T).init(basic_heap.heap());

        return locked_heap.heap();
    }

    fn heapDeinit(
        comptime T: type,
        heap: Memory.Heap(T),
        locked: bool,
        gpa: std.mem.Allocator,
    ) void {
        var inner = heap;
        if (locked) {
            const locked_heap: *LockedHeapType(T) = @ptrCast(@alignCast(heap.ptr));
            inner = locked_heap.inner;
            gpa.destroy(locked_heap);
        }

        const basic_heap: *HeapType(T) = @ptrCast(@alignCast(inner.ptr));

        basic_heap.deinit(gpa);
        gpa.destroy(basic_heap);
    }

    fn getHeapUser(comptime T: type, heap: Memory.Heap(T), locked: bool) Memory.Heap(T) {
        if (!locked) {
            return heap;
        }

        const locked_heap: *LockedHeapType(T) = @ptrCast(@alignCast(heap.ptr));
        return locked_heap.getUser();
    }

    pub fn init(runtime: *Runtime, config: Config) !GlobalCtx {
        const locked = config.getMode() == .multiThread;

        const agent_heap = try heapInit(Agent, config.heap_size, locked, runtime.gpa);
        errdefer heapDeinit(Agent, agent_heap, locked, runtime.gpa);

        const name_heap = try heapInit(Name, config.heap_size, locked, runtime.gpa);
        errdefer heapDeinit(Name, name_heap, locked, runtime.gpa);

        return .{
            .agent_heap = agent_heap,
            .name_heap = name_heap,
            .fetcher_storage = try FetcherStorage.init(runtime.gpa, config.cores_num),
            .locked = locked,
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetcher_storage.deinit(gpa);
        heapDeinit(Name, self.name_heap, self.locked, gpa);
        heapDeinit(Agent, self.agent_heap, self.locked, gpa);
    }

    pub fn createLocal(self: GlobalCtx, index: usize) Core.LocalCtx {
        return .{
            .agent_heap = getHeapUser(Agent, self.agent_heap, self.locked),
            .name_heap = getHeapUser(Name, self.name_heap, self.locked),
            .equation_fetcher = self.fetcher_storage.multi.pool.getUser(index),
        };
    }

    pub fn createVmLocal(self: *GlobalCtx) !Core.LocalCtx {
        if (self.vm_local_taken) {
            return error.AccessDenied;
        }

        self.vm_local_taken = true;
        return .{
            .agent_heap = self.agent_heap,
            .name_heap = self.name_heap,
            .equation_fetcher = self.fetcher_storage.getVmUser(),
        };
    }

    pub fn destroyLocal(self: GlobalCtx, local_ctx: Core.LocalCtx, gpa: std.mem.Allocator) void {
        _ = self;
        _ = local_ctx;
        _ = gpa;
    }

    pub fn balanceEquations(self: *GlobalCtx) void {
        _ = self;
        // TODO:(kogora) equation balancer should be implemented as a part (and responsibility)
        // of the concrete fetcher, but it should provide an endpoint for vm-using. The function
        // is a wrapper above that endpoint.
    }

    pub fn pushEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushEquation(self.name_heap, self.fetcher_storage.getVmUser(), eq);
    }

    pub fn pushEquationNormalized(self: GlobalCtx, eq: Types.Equation) !void {
        try self.fetcher_storage.getVmUser().push(eq);
    }

    pub fn pushUrgentEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushUrgentEquation(self.name_heap, self.fetcher_storage.getVmUser(), eq);
    }
};

fn testStorageAllocation(gpa: std.mem.Allocator, count: usize) !void {
    const storage = try GlobalCtx.FetcherStorage.init(gpa, count);
    defer storage.deinit(gpa);

    var agents: [2]Agent = undefined;
    const eq = Types.Equation{ .lhs = &agents[0], .rhs = &agents[1] };
    try storage.getVmUser().push(eq);

    if (storage == .multi) {
        for (0..count) |index| {
            const user = storage.multi.pool.getUser(index);
            try user.pushUrgent(eq);
            try user.pushLazy(eq);
        }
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
    const storage = try GlobalCtx.FetcherStorage.init(gpa, 2);
    defer storage.deinit(gpa);

    var first = Writer{ .user = storage.multi.pool.getUser(0) };
    var second = Writer{ .user = storage.multi.pool.getUser(1) };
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
