//! Only the VM thread owns this policy. Bits identify slots, not core IDs.
const std = @import("std");
const Config = @import("../config.zig").Config;

const Self = @This();

pub const SlotSet = std.StaticBitSet(Config.max_core_cnt);

pub const Snapshot = struct {
    busy: SlotSet = .empty,
    searching: SlotSet = .empty,
    applicants: SlotSet = .empty,
};

pub const Decision = union(enum) {
    wait,
    finish,
    search: SlotSet,
};

assigned: SlotSet = .empty,

pub fn start(self: *Self, applicants: SlotSet) SlotSet {
    std.debug.assert(applicants.count() != 0);
    self.assigned = takeFirst(applicants, 1);
    return self.assigned;
}

pub fn decide(self: *Self, snapshot: Snapshot) Decision {
    if (snapshot.searching.count() != 0) return .wait;

    if (snapshot.busy.count() == 0) {
        self.assigned = .empty;
        return .finish;
    }

    if (snapshot.applicants.count() == 0) {
        self.assigned = .empty;
        return .wait;
    }

    const count = if (self.assigned.subsetOf(snapshot.busy))
        self.assigned.count() + 1
    else
        1;
    self.assigned = takeFirst(snapshot.applicants, count);
    return .{ .search = self.assigned };
}

fn takeFirst(applicants: SlotSet, count: usize) SlotSet {
    var selected = SlotSet.empty;
    var it = applicants.iterator(.{});

    for (0..count) |_| {
        selected.set(it.next() orelse break);
    }

    return selected;
}

fn slots(indices: []const usize) SlotSet {
    var result = SlotSet.empty;

    for (indices) |index| result.set(index);

    return result;
}

test "grow from one to four, cap at available slots and reset at saturation" {
    var policy: Self = .{};
    var snapshot: Snapshot = .{ .applicants = slots(&.{
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
    }) };
    const first = policy.start(snapshot.applicants);
    try std.testing.expectEqual(slots(&.{0}), first);
    snapshot.busy = first;
    snapshot.applicants.unset(0);

    for ([_][]const usize{
        &.{ 1, 2 }, &.{ 3, 4, 5 }, &.{ 6, 7, 8, 9 }, &.{ 10, 11 },
    }) |group| {
        const selected = policy.decide(snapshot).search;
        try std.testing.expectEqual(slots(group), selected);
        try std.testing.expectEqual(selected, policy.assigned);
        snapshot.busy.setUnion(selected);

        for (group) |index| snapshot.applicants.unset(index);
    }

    try std.testing.expect(policy.decide(snapshot) == .wait);
    try std.testing.expectEqual(SlotSet.empty, policy.assigned);
    snapshot.applicants = slots(&.{ 1, 4 });
    snapshot.busy.unset(1);
    snapshot.busy.unset(4);
    try std.testing.expectEqual(slots(&.{1}), policy.decide(snapshot).search);
}

test "unrelated wakeups preserve the group until every search has ended" {
    const group = slots(&.{ 2, 3 });
    var policy: Self = .{ .assigned = group };
    var snapshot: Snapshot = .{ .busy = slots(&.{ 0, 1 }), .searching = group };
    try std.testing.expect(policy.decide(snapshot) == .wait);
    snapshot.busy.unset(0);
    snapshot.applicants.set(0);
    snapshot.searching.unset(2);
    snapshot.busy.set(2);
    try std.testing.expect(policy.decide(snapshot) == .wait);
    try std.testing.expectEqual(group, policy.assigned);

    snapshot.searching.unset(3);
    snapshot.applicants.set(3);
    try std.testing.expectEqual(slots(&.{0}), policy.decide(snapshot).search);
}

test "only assigned indices determine growth and a new round starts with one" {
    var policy: Self = .{ .assigned = slots(&.{ 2, 4 }) };
    const next = policy.decide(.{
        .busy = slots(&.{ 2, 4 }),
        .applicants = slots(&.{ 0, 1, 3, 5 }),
    });
    try std.testing.expectEqual(slots(&.{ 0, 1, 3 }), next.search);

    const failed = policy.decide(.{
        .busy = slots(&.{ 2, 4, 5 }),
        .applicants = slots(&.{ 0, 1, 3 }),
    });
    try std.testing.expectEqual(slots(&.{0}), failed.search);

    const all = slots(&.{ 0, 1, 2, 3, 4, 5 });
    try std.testing.expect(policy.decide(.{ .applicants = all }) == .finish);
    try std.testing.expectEqual(SlotSet.empty, policy.assigned);
    try std.testing.expectEqual(slots(&.{0}), policy.start(all));
}
