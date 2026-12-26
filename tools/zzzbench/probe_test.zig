//! `--probe-test`: a wire diagnostic that bypasses the TUI entirely.
//!
//! Connects to the primary endpoint and each peer, reads Hello, reads
//! N telemetry frames within a deadline, prints structured PASS/FAIL,
//! and returns an exit code. Replaces the manual `nc 127.0.0.1 PORT |
//! xxd` + `cat /proc/net/tcp` dance when setup friction shows up (adb
//! forward stuck, wrong port, dead probe).

const std = @import("std");
const proto = @import("proto");
const net = @import("net_compat");
const time_compat = @import("time_compat");

const Peer = @import("peer.zig").Peer;
const tty = @import("tty.zig");
const wire = @import("wire.zig");

const target_frames: usize = 10;
const telemetry_deadline_ns: i128 = @as(i128, std.time.ns_per_s) * 2;

/// Returns 0 if every probe passed both Hello and telemetry, 1
/// otherwise.
pub fn run(primary_endpoint: []const u8, peers: []const Peer) !u8 {
    tty.diag("zzzbench probe-test\n===================\n\n", .{});

    var passed: usize = 0;
    var total: usize = 1;
    tty.diag("primary {f}\n", .{tty.safe(primary_endpoint)});
    if (testOne(primary_endpoint)) passed += 1;

    for (peers) |*p| {
        total += 1;
        tty.diag("peer {f} {f}\n", .{ tty.safe(p.label), tty.safe(p.endpoint) });
        if (testOne(p.endpoint)) passed += 1;
    }

    tty.diag("overall: {d}/{d} pass\n", .{ passed, total });
    return if (passed == total) 0 else 1;
}

/// Test one probe: connect → Hello → N telemetry frames.
fn testOne(endpoint: []const u8) bool {
    const t0 = time_compat.nanoTimestamp();
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const fd = wire.connectAndReadHello(endpoint, &hello_buf) catch |e| {
        tty.diag("  hello      FAIL ({s})\n  status     FAIL\n\n", .{@errorName(e)});
        return false;
    };
    defer net.close(fd);
    const hello_ms = @divTrunc(time_compat.nanoTimestamp() - t0, std.time.ns_per_ms);

    const hello: *const proto.Hello = @ptrCast(@alignCast(&hello_buf));
    tty.diag("  hello      OK   {d} ms — {f} / {f} / {f} / has_engine={d}\n", .{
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
        tty.diag("  cores      OK   {d} total, {d} perf — default threads={d}\n", .{
            hello.total_cores,
            hello.perf_cores,
            hello.perf_cores,
        });
    } else {
        tty.diag("  cores      INFO probe reports no core counts — threads stays at the bench default\n", .{});
    }

    wire.requestHardwareInfo(fd) catch {};

    const t_telem = time_compat.nanoTimestamp();
    const result = drainTelemetry(fd, target_frames, t_telem + telemetry_deadline_ns);
    const elapsed_ms = @divTrunc(time_compat.nanoTimestamp() - t_telem, std.time.ns_per_ms);

    if (result.have_hardware_info) {
        printHardwareInfo(&result.hardware_info);
    } else {
        tty.diag("  hardware   INFO no hardware-info frame\n", .{});
    }

    switch (result.status) {
        .desync => {
            tty.diag("  telemetry  FAIL desync (unknown frame)\n  status     FAIL\n\n", .{});
            return false;
        },
        .timeout => {
            tty.diag("  telemetry  FAIL {d}/{d} frames in {d} ms\n  status     FAIL\n\n", .{ result.frames, target_frames, elapsed_ms });
            return false;
        },
        .ok => {
            tty.diag("  telemetry  OK   {d} frames in {d} ms\n  status     PASS\n\n", .{ result.frames, elapsed_ms });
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

fn printHardwareInfo(hw: *const proto.HardwareInfo) void {
    const npu = proto.HardwareInfo.nameSlice(&hw.npu_name);
    const npu_label = if (npu.len > 0) npu else "public API unavailable";
    const source: []const u8 = if ((hw.flags & proto.hardware_info_flag_soc_inferred) != 0) "inferred" else "identifier";

    tty.diag("  hardware   OK   chip {f} / hw {f} ({s})\n", .{
        tty.safe(orDash(proto.HardwareInfo.nameSlice(&hw.soc_name))),
        tty.safe(orDash(proto.HardwareInfo.machineSlice(&hw.machine))),
        source,
    });
    tty.diag("             GPU  {f}\n", .{tty.safe(orDash(proto.HardwareInfo.nameSlice(&hw.gpu_name)))});
    tty.diag("             NPU  {f}\n", .{tty.safe(npu_label)});
}
