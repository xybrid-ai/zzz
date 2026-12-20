//! Black-box tests run the built CLI, never the unit-test runner as a worker.
const std = @import("std");
const process = @import("ssh_process.zig");
const reports = @import("ssh_check_report.zig");
const exe = @import("test_options").zzzbench_exe;

test "installed checker preserves unsupported OpenSSH option diagnostics on stderr" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ssh = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try ssh.writeStreamingAll(io,
        \\#!/bin/sh
        \\if [ "$1" = -V ]; then echo OpenSSH_8.6p1 >&2; exit 0; fi
        \\echo 'Bad configuration option: SessionType' >&2
        \\exit 255
        \\
    );
    ssh.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", path);
    const result = try process.capture(gpa, io, &.{ exe, "ssh", "check", "pi", "--json" }, 3000, &env);
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), result.term.exited);
    const parsed = try std.json.parseFromSlice(reports.Report, gpa, result.stdout, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("SshFailed", parsed.value.prerequisite_error);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Bad configuration option: SessionType") != null);
}

test "installed CLI reports missing SSH as JSON and local commands still work" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/no-such-zzzbench-test-path");
    const result = try process.capture(gpa, std.testing.io, &.{ exe, "ssh", "check", "pi", "--json" }, 3000, &env);
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), result.term.exited);
    const parsed = try std.json.parseFromSlice(reports.Report, gpa, result.stdout, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, parsed.value.prerequisite_error, "install OpenSSH") != null);
    try std.testing.expect(parsed.value.cleanup_verified);
    const local = try process.capture(gpa, std.testing.io, &.{ exe, "engines", "--json" }, 3000, &env);
    defer local.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), local.term.exited);
}

test "installed CLI rejects check usage and private worker arguments without a connection" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/no-such-zzzbench-test-path");
    for ([_][]const []const u8{
        &.{ exe, "ssh", "check" },
        &.{ exe, "ssh", "check", "pi", "--model", "no" },
        &.{ exe, "--internal-ssh-check-worker" },
    }) |args| {
        const result = try process.capture(gpa, std.testing.io, args, 3000, &env);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), result.term.exited);
    }
}

test "interrupting installed checker before Hello reaps its owned SSH child" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const relative_tmp = try std.fs.path.relative(gpa, cwd, null, cwd, root);
    defer gpa.free(relative_tmp);
    const pid_path = try std.fs.path.join(gpa, &.{ root, "session.pid" });
    defer gpa.free(pid_path);
    const probe_path = try std.fs.path.join(gpa, &.{ root, "probe" });
    defer gpa.free(probe_path);
    const lifetime_path = try std.fs.path.join(gpa, &.{ root, "ssh-lifetime" });
    defer gpa.free(lifetime_path);
    try prepareCancellationFixture(tmp.dir, io);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", root);
    // Staging must also accept a relative TMPDIR without losing cleanup.
    try env.put("TMPDIR", relative_tmp);
    try env.put("ZZZBENCH_LINUX_PROBE_BIN", probe_path);
    try env.put("TEST_SSH_PIDFILE", pid_path);
    try env.put("TEST_SSH_LIFETIME", lifetime_path);
    var checker = try process.spawn(io, .{
        .argv = &.{ exe, "ssh", "check", "local-fake-only", "--json" },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer process.cleanup(&checker, io);
    const ssh_pid = try awaitFakeSession(tmp.dir, io, &checker);
    defer endOwnedFake(gpa, io, ssh_pid, root);
    // The fake records its identity only once the session has started, and
    // never sends Hello. No scheduling delay stands in for that handshake.
    try std.posix.kill(checker.id.?, .INT);
    const result = try process.collect(gpa, io, &checker, 64 * 1024, .within(20 * std.time.ns_per_s));
    defer result.deinit(gpa);
    try std.testing.expect(result.term == .exited);
    try std.testing.expectEqual(@as(u8, 130), result.term.exited);
    const parsed = try std.json.parseFromSlice(reports.Report, gpa, result.stdout, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.interrupted);
    try std.testing.expect(parsed.value.cleanup_verified);
    // Observe before the deferred recovery: killing a leaked child must never
    // turn the cancellation assertion into a pass.
    try std.testing.expect(fakeGone(ssh_pid));
}

fn prepareCancellationFixture(dir: std.Io.Dir, io: std.Io) !void {
    const ssh = try dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    defer ssh.close(io);
    try ssh.writeStreamingAll(io,
        \\#!/bin/sh
        \\set -eu
        \\if [ "$1" = -V ]; then echo OpenSSH_fake_cancel >&2; exit 0; fi
        \\for command do :; done
        \\case "$command" in
        \\    *'/zzzprobe --stdio'*)
        \\        trap '' TERM
        \\        printf '%s\n' "$$" > "$TEST_SSH_PIDFILE"
        \\        exec "$TEST_SSH_LIFETIME" 25
        \\        ;;
        \\    *'action=$1'*)
        \\        printf 'zzzbench-ssh-1\n'
        \\        case "$command" in
        \\            *"'init'"*) printf '/tmp/zzzbench-ssh-check.012345abcd\naarch64 fake-test\n' ;;
        \\        esac
        \\        ;;
        \\    *) /bin/cat >/dev/null ;;
        \\esac
        \\
    );
    // The fake has no descendants and a finite fallback. Keeping its unique
    // executable path in argv also lets recovery refuse a reused PID.
    try dir.symLink(io, "/bin/sleep", "ssh-lifetime", .{});
    // Only the target header is checked before a mocked upload. This fixture
    // is never executed and needs no cross-compiled probe or real device.
    var header: [20]u8 = @splat(0);
    @memcpy(header[0..6], "\x7fELF\x02\x01");
    std.mem.writeInt(u16, header[18..20], 183, .little);
    try dir.writeFile(io, .{ .sub_path = "probe", .data = &header });
}

fn awaitFakeSession(dir: std.Io.Dir, io: std.Io, checker: *std.process.Child) !std.posix.pid_t {
    const deadline = process.now() + 10 * std.time.ns_per_s;
    while (process.now() < deadline) {
        var buf: [32]u8 = undefined;
        const text = dir.readFile(io, "session.pid", &buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        const trimmed = std.mem.trim(u8, text, " \r\n");
        if (trimmed.len > 0) {
            const pid = try std.fmt.parseInt(std.posix.pid_t, trimmed, 10);
            if (pid <= 1) return error.BadFakeIdentity;
            return pid;
        }
        if (try process.poll(checker) != null) return error.CheckerExitedBeforeSession;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.FakeSessionNotStarted;
}

fn fakeGone(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @enumFromInt(0)) catch |err| return err == error.ProcessNotFound;
    return false;
}

fn endOwnedFake(gpa: std.mem.Allocator, io: std.Io, pid: std.posix.pid_t, root: []const u8) void {
    if (fakeGone(pid)) return;
    var buf: [32]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return;
    const identity = process.capture(gpa, io, &.{ "/bin/ps", "-ww", "-p", pid_text, "-o", "command=" }, 1000, null) catch return;
    defer identity.deinit(gpa);
    // A PID from our private ledger alone is not permission to kill a later
    // process that reused it. The fixture's random absolute path must match.
    if (std.mem.indexOf(u8, identity.stdout, root) == null) return;
    std.posix.kill(pid, .KILL) catch return;
    const deadline = process.now() + std.time.ns_per_s;
    while (!fakeGone(pid) and process.now() < deadline) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch return;
}
