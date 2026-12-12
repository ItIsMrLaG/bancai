//! A worker core together with its thread and control channels.
const std = @import("std");

const Runtime = @import("shared_runtime");

const Core = @import("../core.zig");
const CoreId = @import("../core_types.zig").CoreId;
const VmError = @import("../core_types.zig").Error;
const GlobalCtx = @import("../global_ctx.zig").GlobalCtx;

const WorkerCtrl = @import("worker_ctrl.zig");
const DoorBell = @import("door_bell.zig").DoorBell;
const SigChannel = @import("signals.zig").SigChannel;
const Snapshot = @import("search_policy.zig").Snapshot;

pub const Slot = struct {
    ctrl: *WorkerCtrl,
    sig_ch: *SigChannel,

    core: Core,
    thread: ?std.Thread = null,

    pub fn deinit(
        self: *Slot,
        global_ctx: GlobalCtx,
        gpa: std.mem.Allocator,
    ) void {
        std.debug.assert(self.thread == null);

        gpa.destroy(self.sig_ch);
        gpa.destroy(self.ctrl);
        global_ctx.destroyLocal(self.core.local_ctx, gpa);
    }

    pub fn init(
        self: *Slot,
        raw_id: u32,
        index: usize,
        runtime: *Runtime,
        bell: *DoorBell,
        gpa: std.mem.Allocator,
        global_ctx: GlobalCtx,
    ) !void {
        const ctx = global_ctx.createLocal(index);
        errdefer global_ctx.destroyLocal(ctx, gpa);

        const ctrl = try gpa.create(WorkerCtrl);
        errdefer gpa.destroy(ctrl);

        const sig_ch = try gpa.create(SigChannel);
        errdefer gpa.destroy(sig_ch);

        sig_ch.* = SigChannel.init();
        ctrl.* = WorkerCtrl.init(sig_ch, bell);

        self.* = .{
            .ctrl = ctrl,
            .sig_ch = sig_ch,
            .core = Core.init(
                CoreId{ .worker = raw_id },
                .multiThread,
                runtime,
                Core.CoreCtrl{ .worker = ctrl },
                ctx,
                null,
            ),
        };
    }

    pub fn rawId(slot: *const Slot) u32 {
        return slot.core.id.worker;
    }

    pub fn scatterStop(slot: *Slot) VmError!void {
        if (slot.thread == null) {
            return VmError.CoreFailed;
        }

        _ = slot.sig_ch.putSignal(.stop_sig);
    }

    pub fn assign(slot: *Slot) VmError!void {
        if (slot.thread == null) return VmError.CoreFailed;
        if (!slot.sig_ch.putSignal(.search_sig)) return VmError.CoreFailed;
    }

    pub fn scatterExit(slot: *Slot) void {
        if (slot.thread != null) {
            _ = slot.sig_ch.putSignal(.kill_sig);
        }
    }

    pub fn stopped(slot: *Slot) VmError!bool {
        const pending = slot.sig_ch.isPending();

        return switch (slot.ctrl.getState()) {
            .goner, .corpse => VmError.CoreFailed,
            .newborn, .searching, .busy => false,
            .applicant => !pending,
        };
    }

    pub fn exited(slot: *Slot) bool {
        return slot.thread == null or slot.ctrl.getState() == .corpse;
    }

    pub fn observe(slot: *Slot, index: usize, snapshot: *Snapshot) VmError!void {
        // Read the acknowledgement first. An old applicant state cannot
        // finish a search that the worker has not acknowledged yet.
        const pending = slot.sig_ch.isPending();
        const state = slot.ctrl.getState();

        if (state == .goner or state == .corpse) return VmError.CoreFailed;
        if (pending) return snapshot.searching.set(index);

        switch (state) {
            .applicant => snapshot.applicants.set(index),
            .searching => snapshot.searching.set(index),
            .busy => snapshot.busy.set(index),
            else => unreachable,
        }
    }
};

test "an unacknowledged assignment counts as searching but cannot hide failure" {
    var bell = DoorBell.init(std.testing.io);
    var channel = SigChannel.init();
    var ctrl = WorkerCtrl.init(&channel, &bell);
    var slot: Slot = undefined;
    slot.ctrl = &ctrl;
    slot.sig_ch = &channel;

    ctrl.putState(.applicant);
    try std.testing.expect(channel.putSignal(.search_sig));
    try std.testing.expect(ctrl.receiveSig() == .search_sig);

    var snapshot: Snapshot = .{};
    try slot.observe(3, &snapshot);
    try std.testing.expect(snapshot.searching.isSet(3));
    try std.testing.expectEqual(0, snapshot.applicants.count());

    ctrl.putState(.searching);
    ctrl.ackSig();
    ctrl.putState(.busy);
    ctrl.putState(.applicant);
    snapshot = .{};
    try slot.observe(3, &snapshot);
    try std.testing.expect(snapshot.applicants.isSet(3));

    try std.testing.expect(channel.putSignal(.search_sig));
    ctrl.putState(.goner);
    try std.testing.expectError(error.CoreFailed, slot.observe(3, &snapshot));
    ctrl.putState(.corpse);
    try std.testing.expectError(error.CoreFailed, slot.observe(3, &snapshot));
}
