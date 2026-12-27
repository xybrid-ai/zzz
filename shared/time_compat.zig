//! Clocks that need no `std.Io`. Zig 0.16's portable clock, `std.Io.Clock`,
//! takes one, and code that only times something seldom has one to give.

const std = @import("std");
const builtin = @import("builtin");

const linux = std.os.linux;

/// The monotonic clock (CLOCK_MONOTONIC), in nanoseconds. Reading it cannot
/// fail on a kernel that has it, as all supported ones do (Linux 2.6.39 and
/// Darwin 10.12, or later). A failure is a bug, and never reads as no time
/// passed.
pub fn nanoTimestamp() i128 {
    // The system call and libc both report success as 0.
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        var ts: linux.timespec = undefined;
        const rc = linux.clock_gettime(.MONOTONIC, &ts);
        std.debug.assert(rc == 0);
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.MONOTONIC, &ts);
    std.debug.assert(rc == 0);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Wall-clock seconds since the Unix epoch, for timestamps people read. An
/// interval is measured with `nanoTimestamp`.
pub fn realtimeSeconds() i64 {
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        var ts: linux.timespec = undefined;
        const rc = linux.clock_gettime(.REALTIME, &ts);
        std.debug.assert(rc == 0);
        return @intCast(ts.sec);
    }
    var ts: std.c.timespec = undefined;
    const rc = std.c.clock_gettime(.REALTIME, &ts);
    std.debug.assert(rc == 0);
    return @intCast(ts.sec);
}
