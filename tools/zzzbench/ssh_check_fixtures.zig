//! Small embedded fixtures; no model, Python, or inference-engine dependency.
const std = @import("std");
const store = @import("ssh_store.zig");

/// Exit statuses of the control script's `init` prerequisites.
pub const exit_arch = 10;
pub const exit_procfs = 11;
pub const exit_tool = 12;

const common = @embedFile("ssh_check_scripts/common.sh");

/// The control script with what it shares: the marker every SSH query opens
/// with, the statuses above, and common.sh, so the identity a fixture records
/// and the one cleanup checks are read by the same code.
pub const control = std.fmt.comptimePrint(
    \\marker={s}
    \\exit_arch={d}
    \\exit_procfs={d}
    \\exit_tool={d}
    \\
, .{ store.marker, exit_arch, exit_procfs, exit_tool }) ++ common ++ @embedFile("ssh_check_scripts/control.sh");

pub const File = struct { name: []const u8, data: []const u8 };

pub const files = [_]File{
    .{ .name = "common.sh", .data = common },
    .{ .name = "child.sh", .data = @embedFile("ssh_check_scripts/child.sh") },
    .{ .name = "engine.sh", .data = @embedFile("ssh_check_scripts/engine.sh") },
    .{ .name = "probe.sh", .data = @embedFile("ssh_check_scripts/probe.sh") },
};

test "gated SSH flood stays quiet until the control script releases it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const process = @import("ssh_process.zig");
    const token = "0123456789abcdef0123456789abcdef";
    const Control = struct {
        fn invoke(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, action: []const u8) !process.Output {
            return process.capture(gpa, io, &.{ "/bin/sh", "-c", control, "sh", action, token, dir }, 4000, null);
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "pids", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".owner", .data = token ++ "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "common.sh", .data = common });
    const script = try tmp.dir.createFile(io, "child", .{ .permissions = .fromMode(0o700) });
    {
        defer script.close(io);
        try script.writeStreamingAll(io, @embedFile("ssh_check_scripts/child.sh"));
    }
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fmt.allocPrint(gpa, "{s}/child", .{dir});
    defer gpa.free(path);
    var child = try process.spawn(io, .{ .argv = &.{ path, "flood-gated" }, .stdin = .ignore, .stdout = .pipe, .stderr = .inherit });
    var cleaned = false;
    defer if (!cleaned) {
        // The timeout wrapper forwards TERM and reaps its child. The control
        // script catches any recorded survivor, checking its birth identity.
        process.cleanup(&child, io);
        const recovery: ?process.Output = Control.invoke(gpa, io, dir, "cleanup") catch null;
        if (recovery) |result| result.deinit(gpa);
    };

    const ready_limit = process.Limits.within(3 * std.time.ns_per_s);
    while (true) {
        if (tmp.dir.access(io, "ready", .{})) |_| break else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try ready_limit.check();
        if (try process.poll(&child) != null) return error.FloodExitedBeforeReady;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }

    var pfd = [_]std.posix.pollfd{.{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    // Readiness precedes the gate: even a fully started fixture must not fill
    // stdout while its consumer is still preparing the backpressure fault.
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfd, 200));
    try std.testing.expect(try process.poll(&child) == null);
    const released = try Control.invoke(gpa, io, dir, "release");
    defer released.deinit(gpa);
    try std.testing.expect(released.term == .exited and released.term.exited == 0);
    try std.testing.expect(try std.posix.poll(&pfd, 2000) > 0);
    try std.testing.expect(pfd[0].revents & std.posix.POLL.IN != 0);
    var bytes: [4096]u8 = undefined;
    try std.testing.expect(try std.posix.read(child.stdout.?.handle, &bytes) > 0);

    try process.end(&child, io, 200);
    const cleanup = try Control.invoke(gpa, io, dir, "cleanup");
    defer cleanup.deinit(gpa);
    try std.testing.expect(cleanup.term == .exited and cleanup.term.exited == 0);
    cleaned = true;
}
