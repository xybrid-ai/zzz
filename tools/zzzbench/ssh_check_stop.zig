//! The SSH check's interrupt flag. SIGINT and SIGTERM only set it; the check
//! notices at its next step and still cleans up before it exits.
const std = @import("std");

pub var interrupted: std.atomic.Value(bool) = .init(false);

fn signal(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

pub fn install() void {
    interrupted.store(false, .release);
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = signal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
}

pub fn check() !void {
    if (interrupted.load(.acquire)) return error.Interrupted;
}
