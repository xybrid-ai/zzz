//! `--probe-test`: a wire diagnostic that bypasses the TUI entirely.
//!
//! Connects to the primary endpoint and each peer, reads Hello, reads
//! N telemetry frames within a deadline, and prints structured PASS/FAIL:
//! for a setup that does not connect, as with a stuck adb forward, a wrong
//! port or a dead probe.
//!
//! The report goes to stderr and is all this command is for, so a line that
//! cannot be written ends it.

const std = @import("std");
const proto = @import("proto");
const net = @import("net_compat");
const time_compat = @import("time_compat");

const Peer = @import("peer.zig").Peer;
const tty = @import("tty.zig");
const wire = @import("wire.zig");

const target_frames: usize = 10;
const telemetry_deadline_ns: i128 = @as(i128, std.time.ns_per_s) * 2;

const ReportError = std.Io.File.Writer.Error;

/// Whether every probe passed both Hello and telemetry. An error is the
/// report's, not a probe's.
pub fn run(primary_endpoint: []const u8, peers: []const Peer) ReportError!bool {
    try tty.report("zzzbench probe-test\n===================\n\n", .{});

    var passed: usize = 0;
    var total: usize = 1;
    try tty.report("primary {f}\n", .{tty.safe(primary_endpoint)});
    if (try testOne(primary_endpoint)) passed += 1;

    for (peers) |*p| {
        total += 1;
        try tty.report("peer {f} {f}\n", .{ tty.safe(p.label), tty.safe(p.endpoint) });
        if (try testOne(p.endpoint)) passed += 1;
    }

    try tty.report("overall: {d}/{d} pass\n", .{ passed, total });
    return passed == total;
}

/// Test one probe: connect → Hello → N telemetry frames.
fn testOne(endpoint: []const u8) ReportError!bool {
    const t0 = time_compat.nanoTimestamp();
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const fd = wire.connectAndReadHello(endpoint, &hello_buf) catch |e| {
        try tty.report("  hello      FAIL ({s})\n  status     FAIL\n\n", .{@errorName(e)});
        return false;
    };
    defer net.close(fd);
    const hello_ms = @divTrunc(time_compat.nanoTimestamp() - t0, std.time.ns_per_ms);

    const hello: *const proto.Hello = @ptrCast(@alignCast(&hello_buf));
    try tty.report("  hello      OK   {d} ms — {f} / {f} / {f} / has_engine={d}\n", .{
        hello_ms,
        tty.safe(proto.Hello.nameSlice(&hello.device_name)),
        tty.safe(proto.Hello.nameSlice(&hello.soc_name)),
        tty.safe(proto.Hello.sourceSlice(&hello.source)),
        hello.has_engine,
    });
    // The device list cannot show this — it is built from `adb
    // devices` before any probe exists — so the wire diagnostic is
    // where you check what thread count the bench will default to.
    if (hello.total_cores > 0) {
        try tty.report("  cores      OK   {d} total, {d} perf — default threads={d}\n", .{
            hello.total_cores,
            hello.perf_cores,
            hello.perf_cores,
        });
    } else {
        try tty.report("  cores      INFO probe reports no core counts — threads stays at the bench default\n", .{});
    }

    // Its answer is optional, and a lost connection fails the frames below.
    wire.requestHardwareInfo(fd) catch {};

    const t_telem = time_compat.nanoTimestamp();
    const result = drainTelemetry(fd, target_frames, t_telem + telemetry_deadline_ns);
    const elapsed_ms = @divTrunc(time_compat.nanoTimestamp() - t_telem, std.time.ns_per_ms);

    if (result.have_hardware_info) {
        try printHardwareInfo(&result.hardware_info);
    } else {
        try tty.report("  hardware   INFO no hardware-info frame\n", .{});
    }

    switch (result.status) {
        .desync => {
            try tty.report("  telemetry  FAIL desync (unknown frame)\n  status     FAIL\n\n", .{});
            return false;
        },
        .timeout => {
            try tty.report("  telemetry  FAIL {d}/{d} frames in {d} ms\n  status     FAIL\n\n", .{ result.frames, target_frames, elapsed_ms });
            return false;
        },
        .ok => {
            try tty.report("  telemetry  OK   {d} frames in {d} ms\n  status     PASS\n\n", .{ result.frames, elapsed_ms });
            return true;
        },
    }
}

const DrainStatus = enum { ok, timeout, desync };

const DrainResult = struct {
    status: DrainStatus,
    frames: usize,
    hardware_info: proto.HardwareInfo = .{},
    have_hardware_info: bool = false,
};

/// Read up to `target` TelemetryFrames from `fd` before `deadline_ns`.
/// HardwareInfo and EngineReport frames in the same stream are
/// tolerated and ignored — this test cares about telemetry liveness.
/// HardwareInfo is captured when present; its absence is allowed.
fn drainTelemetry(fd: std.posix.fd_t, target: usize, deadline_ns: i128) DrainResult {
    var read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = undefined;
    var read_pos: usize = 0;
    var frames: usize = 0;
    var hardware_info: proto.HardwareInfo = .{};
    var have_hardware_info = false;

    drain: while (frames < target) {
        const remaining_ns = deadline_ns - time_compat.nanoTimestamp();
        if (remaining_ns <= 0) break;
        const remaining_ms: i32 = @intCast(@min(@divTrunc(remaining_ns, std.time.ns_per_ms), std.math.maxInt(i32)));
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, remaining_ms) catch break;
        if (ready == 0) break;
        const n = std.posix.read(fd, read_buf[read_pos..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => break,
        };
        if (n == 0) break;
        read_pos += n;

        while (true) {
            switch (wire.extractFrame(&read_buf, &read_pos)) {
                .none => continue :drain,
                .desync => return .{
                    .status = .desync,
                    .frames = frames,
                    .hardware_info = hardware_info,
                    .have_hardware_info = have_hardware_info,
                },
                .telemetry => frames += 1,
                .hello => {},
                .hardware_info => |hw| {
                    hardware_info = hw;
                    have_hardware_info = true;
                },
                .engine_report, .token_text => {},
            }
            if (frames >= target) break :drain;
        }
    }
    return .{
        .status = if (frames >= target) .ok else .timeout,
        .frames = frames,
        .hardware_info = hardware_info,
        .have_hardware_info = have_hardware_info,
    };
}

/// A field, or an em dash when the probe didn't report one.
fn orDash(field: []const u8) []const u8 {
    return if (field.len > 0) field else "—";
}

fn printHardwareInfo(hw: *const proto.HardwareInfo) ReportError!void {
    const npu = proto.HardwareInfo.nameSlice(&hw.npu_name);
    const npu_label = if (npu.len > 0) npu else "public API unavailable";
    const source: []const u8 = if ((hw.flags & proto.hardware_info_flag_soc_inferred) != 0) "inferred" else "identifier";

    try tty.report("  hardware   OK   chip {f} / hw {f} ({s})\n", .{
        tty.safe(orDash(proto.HardwareInfo.nameSlice(&hw.soc_name))),
        tty.safe(orDash(proto.HardwareInfo.machineSlice(&hw.machine))),
        source,
    });
    try tty.report("             GPU  {f}\n", .{tty.safe(orDash(proto.HardwareInfo.nameSlice(&hw.gpu_name)))});
    try tty.report("             NPU  {f}\n", .{tty.safe(npu_label)});
}

test "a report whose reader has gone ends it before the probe is asked for anything" {
    const stand_in = @import("stand_in.zig");
    var stderr: stand_in.Stderr = try .begin();
    defer stderr.deinit();
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    const hello: proto.Hello = .{};
    probe.greeting = std.mem.asBytes(&hello);
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.dup2(pipe[1], std.posix.STDERR_FILENO);
    net.close(pipe[1]);
    // The lines before the connection are written, and none after it.
    probe.hangs_up = pipe[0];

    const thread = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const passed = run(probe.endpoint, &.{});
    thread.join();
    _ = try stderr.take();
    try std.testing.expectEqual(null, probe.failure);
    try std.testing.expectError(error.BrokenPipe, passed);
    try std.testing.expectEqualStrings("", probe.received());
}
