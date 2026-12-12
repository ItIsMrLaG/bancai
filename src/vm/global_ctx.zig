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
    fetchers: EquationFetcher.Pool,

    /// Multithreaded cores share locked heaps.
    locked: bool,

    /// The VM core gets the heaps and fetcher directly, so only one such ctx may exist.
    vm_local_taken: bool = false,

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
            .fetchers = try EquationFetcher.Pool.init(runtime.gpa, config.cores_num),
            .locked = locked,
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetchers.deinit(gpa);
        heapDeinit(Name, self.name_heap, self.locked, gpa);
        heapDeinit(Agent, self.agent_heap, self.locked, gpa);
    }

    pub fn createLocal(self: GlobalCtx, index: usize) Core.LocalCtx {
        return .{
            .agent_heap = getHeapUser(Agent, self.agent_heap, self.locked),
            .name_heap = getHeapUser(Name, self.name_heap, self.locked),
            .equation_fetcher = self.fetchers.getUser(index),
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
            .equation_fetcher = self.fetchers.getVmUser(),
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
        try Link.pushEquation(self.name_heap, self.fetchers.getVmUser(), eq);
    }

    pub fn pushEquationNormalized(self: GlobalCtx, eq: Types.Equation) !void {
        try self.fetchers.getVmUser().push(eq);
    }

    pub fn pushUrgentEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushUrgentEquation(self.name_heap, self.fetchers.getVmUser(), eq);
    }
};
