//! Counts pending publications, queued equations and active reductions.
//! The VM publishes the root before signalling workers. During a round
//! only an already counted reduction can publish more work.
const std = @import("std");

const WorkTracker = @This();

pending: std.atomic.Value(usize) = .init(0),

pub fn reserve(self: *WorkTracker) void {
    // The queue and the start signal publish the work to consumers.
    _ = self.pending.fetchAdd(1, .monotonic);
}

pub fn cancel(self: *WorkTracker) void {
    self.release();
}

pub fn complete(self: *WorkTracker) void {
    self.release();
}

fn release(self: *WorkTracker) void {
    const previous = self.pending.fetchSub(1, .release);
    std.debug.assert(previous != 0);
}

pub fn isDone(self: *const WorkTracker) bool {
    // All updates are RMWs, so reading the final zero acquires the
    // release sequence of every preceding completion in this round.
    return self.pending.load(.acquire) == 0;
}
