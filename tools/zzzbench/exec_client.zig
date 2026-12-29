//! Host end of the bounded raw-exec transport: run one command on a
//! probe and hand its output to whoever asked for it.
//!
//! The socket is used exclusively for the duration of one run. Anything
//! that is not an exec frame — the 10 Hz telemetry tick, a stray engine
//! report — is skipped rather than buffered: a comparison reads the
//! child's output, and the dashboard's own reader owns the rest.
//!
//! Two deadlines, not one. The probe enforces the run's timeout on the
//! device, and the client enforces a wall-clock ceiling above it, so a
//! probe that dies mid-run fails a repetition instead of hanging the
//! coordinator forever.

const std = @import("std");
const proto = @import("proto");
const net = @import("net_compat");
const time_compat = @import("time_compat");
const wire = @import("wire.zig");

pub const Error = error{
    /// The probe did not advertise `exec_enabled`; it was started
    /// without `--allow-exec` and has to be restarted to be used.
    ExecUnavailable,
    ProbeGone,
    /// The probe stopped answering before the run reached a terminal
    /// event.
    ClientDeadline,
    /// A frame arrived that this client cannot place in the stream.
    Desync,
    RequestTooLarge,
};

/// One run to ask for. Its strings are lent until the call that takes it
/// returns.
pub const Options = struct {
    run_id: u64,
    /// Enforced on the device. The probe kills the child at this point.
    timeout_ms: u32,
    argv: []const []const u8,
    environment: []const []const u8 = &.{},
    /// Enforced here, above the probe's own timeout.
    client_deadline_ms: u32,
    metrics: bool = false,
    telemetry_available: bool = true,
};

/// Where a run's bytes go, both streams in the order they came. `bytes` are
/// valid only until `write` returns.
pub const Sink = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, stream: proto.RawOutput.Stream, bytes: []const u8) void,

    fn deliver(self: Sink, stream: proto.RawOutput.Stream, bytes: []const u8) void {
        self.write(self.context, stream, bytes);
    }
};

/// A sink for a caller that keeps none of the run's output.
pub const discard: Sink = .{ .context = &discard_context, .write = ignoreOutput };
/// Something for `discard` to point to, which nobody reads or writes.
var discard_context: u8 = 0;

fn ignoreOutput(_: *anyopaque, _: proto.RawOutput.Stream, _: []const u8) void {}

/// What the device reported while one repetition ran. A comparison that
/// rotates arms on a phone is only interpretable next to this: a decode
/// number from a 41 C device and one from a 33 C device are not the same
/// measurement, and the receipt has to be able to say which was which.
///
/// Sentinels are preserved, not folded into zero: `INT32_MIN` for an
/// absent thermal zone and `maxInt(u32)` for unsampled power both mean
/// "not measured", which is a different fact from "measured as zero".
pub const Telemetry = struct {
    samples: u32 = 0,
    soc_temp_mc_min: i32 = std.math.maxInt(i32),
    soc_temp_mc_max: i32 = std.math.minInt(i32),
    skin_temp_mc_min: i32 = std.math.maxInt(i32),
    skin_temp_mc_max: i32 = std.math.minInt(i32),
    power_mw_min: u32 = std.math.maxInt(u32),
    power_mw_max: u32 = 0,
    throttled: bool = false,
    /// Raspberry Pi firmware: the frames that carried its state, every
    /// "now" bit any of them showed, and the "since boot" bits on either
    /// side of the run. A bit set after and not before came and went
    /// during the run, between samples if no frame caught it as "now".
    firmware_samples: u32 = 0,
    firmware_now: u8 = 0,
    firmware_since_boot_before: ?u8 = null,
    firmware_since_boot_after: u8 = 0,
    /// The firmware is there but the probe's user cannot read it.
    firmware_unreadable: bool = false,
    /// A read of an open firmware interface failed at some sample.
    firmware_read_failed: bool = false,
    arm_clock_mhz_min: u16 = std.math.maxInt(u16),
    arm_clock_mhz_max: u16 = 0,
    swap_samples: u32 = 0,
    swapped_out: bool = false,
    swapped_in: bool = false,

    /// The last frame before the child existed, folded in once the probe
    /// says the child does. Its "since boot" bits are the run's baseline.
    /// A throttle bit, or a firmware it could not read, at that instant
    /// counts against the run, like any reading during it. Its swap flags
    /// describe the time before the run and are left out.
    fn start(self: *Telemetry, frame: *const proto.TelemetryFrame) void {
        if (frame.linux_flags & proto.linux_flag_firmware_unreadable != 0) self.firmware_unreadable = true;
        if (frame.linux_flags & proto.linux_flag_firmware_read_failed != 0) self.firmware_read_failed = true;
        if (frame.linux_flags & proto.linux_flag_firmware_sampled == 0) return;
        self.firmware_since_boot_before = frame.firmware_throttle >> proto.firmware_since_boot_shift;
        self.firmware_now |= frame.firmware_throttle & proto.firmware_now_mask;
    }

    fn observe(self: *Telemetry, frame: *const proto.TelemetryFrame) void {
        self.samples +|= 1;
        if (frame.soc_temp_mc != std.math.minInt(i32)) {
            self.soc_temp_mc_min = @min(self.soc_temp_mc_min, frame.soc_temp_mc);
            self.soc_temp_mc_max = @max(self.soc_temp_mc_max, frame.soc_temp_mc);
        }
        if (frame.skin_temp_mc != std.math.minInt(i32)) {
            self.skin_temp_mc_min = @min(self.skin_temp_mc_min, frame.skin_temp_mc);
            self.skin_temp_mc_max = @max(self.skin_temp_mc_max, frame.skin_temp_mc);
        }
        if (frame.power_mw != std.math.maxInt(u32)) {
            self.power_mw_min = @min(self.power_mw_min, frame.power_mw);
            self.power_mw_max = @max(self.power_mw_max, frame.power_mw);
        }
        if (frame.throttling != 0) self.throttled = true;
        if (frame.linux_flags & proto.linux_flag_firmware_unreadable != 0) self.firmware_unreadable = true;
        if (frame.linux_flags & proto.linux_flag_firmware_read_failed != 0) self.firmware_read_failed = true;
        if (frame.linux_flags & proto.linux_flag_firmware_sampled != 0) {
            self.firmware_samples +|= 1;
            self.firmware_now |= frame.firmware_throttle & proto.firmware_now_mask;
            const since_boot = frame.firmware_throttle >> proto.firmware_since_boot_shift;
            // No frame before the run: the first one in it stands in.
            if (self.firmware_since_boot_before == null) self.firmware_since_boot_before = since_boot;
            self.firmware_since_boot_after = since_boot;
            if (frame.arm_clock_mhz != 0) {
                self.arm_clock_mhz_min = @min(self.arm_clock_mhz_min, frame.arm_clock_mhz);
                self.arm_clock_mhz_max = @max(self.arm_clock_mhz_max, frame.arm_clock_mhz);
            }
        }
        if (frame.linux_flags & proto.linux_flag_swap_sampled != 0) {
            self.swap_samples +|= 1;
            if (frame.linux_flags & proto.linux_flag_swapped_out != 0) self.swapped_out = true;
            if (frame.linux_flags & proto.linux_flag_swapped_in != 0) self.swapped_in = true;
        }
    }

    /// "Since boot" bits that appeared during the run.
    pub fn firmwareNew(self: Telemetry) u8 {
        return self.firmware_since_boot_after & ~(self.firmware_since_boot_before orelse self.firmware_since_boot_after);
    }

    /// Whether the device said anything of its firmware, also if only in the
    /// frame from before the run, which counts against it.
    pub fn sawFirmware(self: Telemetry) bool {
        return self.firmware_samples > 0 or self.firmware_since_boot_before != null or
            self.firmware_unreadable or self.firmware_read_failed;
    }

    pub fn sawArmClock(self: Telemetry) bool {
        return self.arm_clock_mhz_max >= self.arm_clock_mhz_min;
    }

    pub fn sawSocTemp(self: Telemetry) bool {
        return self.soc_temp_mc_max >= self.soc_temp_mc_min;
    }

    pub fn sawPower(self: Telemetry) bool {
        return self.power_mw_max >= self.power_mw_min;
    }
};

pub const Outcome = struct {
    metrics: ?proto.ExecMetrics = null,
    kind: proto.ExecEvent.Kind,
    reason: proto.ExecEvent.Reason,
    exit_code: i32 = 0,
    signal: u16 = 0,
    elapsed_ns: u64 = 0,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    /// Chunks whose sequence number did not follow the one before:
    /// something between them is missing, repeated or out of order.
    out_of_order: u32 = 0,
    /// Device conditions observed while this run was in flight.
    telemetry: Telemetry = .{},

    /// The child ran to completion on its own terms. A rejection, a
    /// timeout, a cancellation, or a non-zero exit are all "no sample".
    pub fn succeeded(self: Outcome) bool {
        return self.kind == .exited and self.reason == .none and
            self.exit_code == 0 and self.signal == 0;
    }

    /// Every chunk that arrived followed the one before it, from the
    /// first. The terminal event carries no totals, so chunks lost after
    /// the last one to arrive cannot be told from output never written.
    pub fn outputComplete(self: Outcome) bool {
        return self.out_of_order == 0;
    }
};

pub fn available(hello: *const proto.Hello) bool {
    return hello.proto_version >= proto.exec_min_version and
        hello.capabilities & proto.capability_exec != 0;
}

/// One reader per socket, shared by all exec requests after Hello. A read
/// can include the beginning of the next frame after a terminal event.
/// The caller owns the socket and closes it after the final request.
pub const Connection = struct {
    fd: net.fd_t,
    buf: [proto.max_frame_bytes]u8 align(8) = undefined,
    used: usize = 0,
    /// Survives the handoff from awaitAccepted to the terminal read.
    accepted_run_id: ?u64 = null,
    /// Only a new connection can restore framing after a desync.
    desynced: bool = false,

    fn consume(self: *Connection, span: usize) void {
        const remaining = self.used - span;
        std.mem.copyForwards(u8, self.buf[0..remaining], self.buf[span..self.used]);
        self.used = remaining;
    }
};

/// Run one command to its terminal event. Blocks for the whole run.
pub fn run(conn: *Connection, options: Options, sink: Sink) Error!Outcome {
    try sendRequest(conn, options);
    return receive(conn, options, sink, .terminal);
}

/// After `sendRequest`: until the probe says the child exists, or refuses
/// it. Bytes following the event remain in the connection buffer.
pub fn awaitAccepted(conn: *Connection, options: Options) Error!Outcome {
    return receive(conn, options, discard, .accepted);
}

/// Start an exec while allowing the caller to keep servicing session controls.
pub fn sendRequest(conn: *Connection, options: Options) Error!void {
    if (conn.desynced) return error.Desync;
    var request_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const request = proto.ExecRequest.encode(&request_buf, .{
        .run_id = options.run_id,
        .timeout_ms = options.timeout_ms,
        .argv = options.argv,
        .env = options.environment,
        .metrics = options.metrics,
    }) catch return error.RequestTooLarge;
    try writeAll(conn.fd, request);
    // A busy retry reuses the ID but needs its own acceptance.
    conn.accepted_run_id = null;
}

fn receive(conn: *Connection, options: Options, sink: Sink, until: enum { accepted, terminal }) Error!Outcome {
    if (conn.desynced) return error.Desync;
    errdefer |err| {
        if (err == error.Desync) conn.desynced = true;
    }

    var outcome: Outcome = .{ .kind = .accepted, .reason = .none };
    var next_seq: u32 = 0;
    // The 10 Hz tick continues between runs. Only the newest frame
    // before acceptance matters, as the child's starting state.
    var last_before: ?proto.TelemetryFrame = null;

    const deadline_ns = time_compat.nanoTimestamp() +
        @as(i128, options.client_deadline_ms) * std.time.ns_per_ms;

    while (true) {
        // Drain everything already buffered before waiting for more:
        // one read can carry several 4 KiB chunks.
        while (true) {
            const span = switch (proto.frameSpan(conn.buf[0..conn.used])) {
                .need_more => break,
                .desync => return error.Desync,
                .total => |total| total,
            };
            if (conn.used < span) break;
            const frame = conn.buf[0..span];
            defer conn.consume(span);
            if (!wire.knownVersion(frame)) return error.Desync;

            const accepted = conn.accepted_run_id == options.run_id;
            switch (std.mem.readInt(u32, frame[0..4], .little)) {
                proto.exec_metrics_magic => {
                    const metrics: *const proto.ExecMetrics = @ptrCast(@alignCast(frame.ptr));
                    if (!metrics.valid()) return error.Desync;
                    if (metrics.run_id == options.run_id and accepted) outcome.metrics = metrics.*;
                },
                proto.raw_output_magic => {
                    const chunk = proto.RawOutput.decode(frame) catch return error.Desync;
                    if (chunk.run_id == options.run_id and accepted) {
                        if (chunk.seq != next_seq) outcome.out_of_order +|= 1;
                        next_seq = chunk.seq +% 1;
                        switch (chunk.stream) {
                            .stdout => outcome.stdout_bytes += chunk.bytes.len,
                            .stderr => outcome.stderr_bytes += chunk.bytes.len,
                        }
                        sink.deliver(chunk.stream, chunk.bytes);
                    }
                },
                proto.exec_event_magic => {
                    const event = try readEvent(frame);
                    if (event.run_id == options.run_id) {
                        switch (event.kind) {
                            // Accepted is not terminal: it is the probe
                            // saying the child exists, which is what
                            // separates "refused" from "slow".
                            .accepted => {
                                conn.accepted_run_id = event.run_id;
                                if (last_before) |*first| outcome.telemetry.start(first);
                                if (until == .accepted) return outcome;
                            },
                            .rejected, .exited, .cancelled => {
                                conn.accepted_run_id = null;
                                outcome.kind = event.kind;
                                outcome.reason = event.reason;
                                outcome.exit_code = event.exit_code;
                                outcome.signal = event.signal;
                                outcome.elapsed_ns = event.elapsed_ns;
                                return outcome;
                            },
                        }
                    }
                },
                // This client is the socket's only reader during a
                // headless comparison, so the tick is folded into the
                // run's conditions rather than dropped.
                proto.magic => {
                    if (options.telemetry_available and frame.len == @sizeOf(proto.TelemetryFrame)) {
                        const tick: *const proto.TelemetryFrame = @ptrCast(@alignCast(frame.ptr));
                        if (accepted) outcome.telemetry.observe(tick) else last_before = tick.*;
                    }
                },
                // Engine reports belong to the dashboard's reader.
                else => {},
            }
        }

        const remaining_ns = deadline_ns - time_compat.nanoTimestamp();
        if (remaining_ns <= 0) return error.ClientDeadline;
        const remaining_ms: i32 = @intCast(@min(
            @divTrunc(remaining_ns, std.time.ns_per_ms) + 1,
            std.math.maxInt(i32),
        ));
        var pfd = [_]std.posix.pollfd{.{
            .fd = conn.fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, remaining_ms) catch return error.ProbeGone;
        if (ready == 0) return error.ClientDeadline;
        // A probe that has left may have said how the run ended first: gone
        // is a socket with nothing left to read.
        if (pfd[0].revents & std.posix.POLL.IN == 0) return error.ProbeGone;
        if (conn.used == conn.buf.len) return error.Desync;
        const n = std.posix.read(conn.fd, conn.buf[conn.used..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return error.ProbeGone,
        };
        if (n == 0) return error.ProbeGone;
        conn.used += n;
    }
}

/// `kind` and `reason` are exhaustive, so a byte that names neither is
/// refused before the event is read through its struct.
fn readEvent(frame: []const u8) error{Desync}!*const proto.ExecEvent {
    const kind = frame[@offsetOf(proto.ExecEvent, "kind")];
    const reason = frame[@offsetOf(proto.ExecEvent, "reason")];
    if (std.enums.fromInt(proto.ExecEvent.Kind, kind) == null) return error.Desync;
    if (std.enums.fromInt(proto.ExecEvent.Reason, reason) == null) return error.Desync;
    return @ptrCast(@alignCast(frame.ptr));
}

/// How long to wait for a device that another bench's run holds.
pub const Wait = struct {
    /// Between asks. A busy probe refuses at once, so asking is cheap. 0 is
    /// taken as 1, so that every ask brings `limit_ms` closer.
    retry_ms: u32 = 5_000,
    /// After this, the refusal is the outcome, like any other.
    limit_ms: u32 = 10 * 60 * 1000,
    /// Time already waited, shared by every run of one comparison so the
    /// limit is the comparison's, not each repetition's. Null: this run
    /// alone.
    waited_ms: ?*u64 = null,
    /// Told when a run starts waiting, so a caller can say why it went
    /// quiet.
    notice: ?Notice = null,
    /// Asked between asks: a stopped comparison does not wait out its
    /// turn, nor start a run once the device frees up.
    stop: ?Stop = null,

    pub const Notice = struct {
        context: *anyopaque,
        waiting: *const fn (context: *anyopaque, wait: Wait) void,
    };

    pub const Stop = struct {
        context: *anyopaque,
        requested: *const fn (context: *anyopaque) bool,
    };

    fn stopped(self: Wait) bool {
        const stop = self.stop orelse return false;
        return stop.requested(stop.context);
    }
};

/// `run` on a device that may be running another bench's measurement.
/// The probe allows one run per device and refuses the rest as `busy`;
/// waiting for a turn is how two benches share a device. A refused run
/// never started, so asking again is safe.
pub fn runWhenFree(conn: *Connection, options: Options, sink: Sink, wait: Wait) Error!Outcome {
    var own: u64 = 0;
    const waited = wait.waited_ms orelse &own;
    var announced = false;
    while (true) {
        const outcome = try run(conn, options, sink);
        if (outcome.kind != .rejected or outcome.reason != .busy) return outcome;
        if (waited.* >= wait.limit_ms or wait.stopped()) return outcome;
        if (!announced) if (wait.notice) |notice| notice.waiting(notice.context, wait);
        announced = true;
        // Telemetry queues on the socket meanwhile; the next `run` reads
        // past it, as it does after any gap between runs.
        const pause_ms = @max(wait.retry_ms, 1);
        sleepMs(pause_ms);
        waited.* += pause_ms;
        if (wait.stopped()) return outcome;
    }
}

/// `poll` on one negative descriptor: a timeout every platform keeps.
/// An empty set is not portable; Linux answers it as a fault.
fn sleepMs(ms: u32) void {
    var none = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
    _ = std.posix.poll(&none, @intCast(@min(ms, std.math.maxInt(i32)))) catch {};
}

const sock_err_mask: i16 = std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;

/// Unlike the bench's telemetry writes, an exec request can be several
/// kilobytes, so a full send buffer is a wait rather than a lost peer.
fn writeAll(fd: net.fd_t, bytes: []const u8) Error!void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = net.write(fd, bytes[written..]) catch |e| switch (e) {
            error.WouldBlock => {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = fd,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 5_000) catch return error.ProbeGone;
                if (ready == 0) return error.ProbeGone;
                if (pfd[0].revents & sock_err_mask != 0) return error.ProbeGone;
                continue;
            },
            else => return error.ProbeGone,
        };
        if (n == 0) return error.ProbeGone;
        written += n;
    }
}

const testing = std.testing;

/// The test plays the probe: it decodes what the client sent and writes
/// back the frames a probe would.
pub const FakeProbe = struct {
    fd: net.fd_t,
    client: Connection,
    buf: [proto.max_frame_bytes]u8 align(8) = undefined,
    pos: usize = 0,
    /// The last request handed out. Its argv aliases `buf`, so it is
    /// dropped only when the next one is read.
    decoded_len: usize = 0,

    fn init() !FakeProbe {
        var fds: [2]std.posix.fd_t = undefined;
        const rc = std.c.socketpair(
            @intCast(std.posix.AF.UNIX),
            @intCast(std.posix.SOCK.STREAM),
            0,
            &fds,
        );
        if (rc != 0) return error.SocketPairFailed;
        return .{ .fd = fds[0], .client = .{ .fd = fds[1] } };
    }

    fn deinit(self: *FakeProbe) void {
        net.close(self.fd);
        net.close(self.client.fd);
    }

    pub fn readRequest(self: *FakeProbe, decoded: *proto.ExecRequest.Decoded) !void {
        if (self.decoded_len > 0) {
            std.mem.copyForwards(u8, self.buf[0 .. self.pos - self.decoded_len], self.buf[self.decoded_len..self.pos]);
            self.pos -= self.decoded_len;
            self.decoded_len = 0;
        }
        while (true) {
            switch (proto.frameSpan(self.buf[0..self.pos])) {
                .total => |span| if (self.pos >= span) {
                    try proto.ExecRequest.decode(self.buf[0..span], decoded);
                    self.decoded_len = span;
                    return;
                },
                .desync => return error.Desync,
                .need_more => {},
            }
            const n = try std.posix.read(self.fd, self.buf[self.pos..]);
            if (n == 0) return error.ClientGone;
            self.pos += n;
        }
    }

    pub fn sendEvent(self: *FakeProbe, event: proto.ExecEvent) !void {
        const bytes: *const [@sizeOf(proto.ExecEvent)]u8 = @ptrCast(&event);
        try self.sendBytes(bytes);
    }

    pub fn sendOutput(
        self: *FakeProbe,
        run_id: u64,
        seq: u32,
        stream: proto.RawOutput.Stream,
        text: []const u8,
    ) !void {
        var frame_buf: [proto.RawOutput.header_bytes + proto.RawOutput.max_payload]u8 align(8) = undefined;
        const frame = try proto.RawOutput.encode(&frame_buf, .{
            .run_id = run_id,
            .seq = seq,
            .stream = stream,
            .bytes = text,
        });
        try self.sendBytes(frame);
    }

    pub const Tick = struct {
        soc_temp_mc: i32 = std.math.minInt(i32),
        power_mw: u32 = std.math.maxInt(u32),
        throttling: u8 = 0,
        /// Null: the frame carries no firmware state.
        firmware_throttle: ?u8 = null,
        arm_clock_mhz: u16 = 0,
        /// Null: swap not sampled.
        swapped_out: ?bool = null,
        swapped_in: bool = false,
        firmware_unreadable: bool = false,
        firmware_read_failed: bool = false,
    };

    /// The 10 Hz tick keeps arriving during a run. The client has to
    /// step over it without losing the frame boundary — and, since it is
    /// the socket's only reader, record what it said.
    pub fn sendTelemetry(self: *FakeProbe, tick: Tick) !void {
        var frame = proto.sentinelFrame(1);
        frame.soc_temp_mc = tick.soc_temp_mc;
        frame.power_mw = tick.power_mw;
        frame.throttling = tick.throttling;
        if (tick.firmware_throttle) |bits| {
            frame.firmware_throttle = bits;
            frame.arm_clock_mhz = tick.arm_clock_mhz;
            frame.linux_flags |= proto.linux_flag_firmware_sampled;
        }
        if (tick.swapped_out) |out| {
            frame.linux_flags |= proto.linux_flag_swap_sampled;
            if (out) frame.linux_flags |= proto.linux_flag_swapped_out;
            if (tick.swapped_in) frame.linux_flags |= proto.linux_flag_swapped_in;
        }
        if (tick.firmware_unreadable) frame.linux_flags |= proto.linux_flag_firmware_unreadable;
        if (tick.firmware_read_failed) frame.linux_flags |= proto.linux_flag_firmware_read_failed;
        const bytes: *const [@sizeOf(proto.TelemetryFrame)]u8 = @ptrCast(&frame);
        try self.sendBytes(bytes);
    }

    pub fn sendBytes(self: *FakeProbe, bytes: []const u8) !void {
        var written: usize = 0;
        while (written < bytes.len) written += try net.write(self.fd, bytes[written..]);
    }
};

const Capture = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,

    fn deinit(self: *Capture) void {
        self.stdout.deinit(testing.allocator);
        self.stderr.deinit(testing.allocator);
    }

    fn sink(self: *Capture) Sink {
        return .{ .context = self, .write = writeInto };
    }

    fn writeInto(context: *anyopaque, stream: proto.RawOutput.Stream, bytes: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        const target = switch (stream) {
            .stdout => &self.stdout,
            .stderr => &self.stderr,
        };
        target.appendSlice(testing.allocator, bytes) catch @panic("capture");
    }
};

const Handoff = enum { busy, repetition, digest };

/// The suffix cannot arrive before the client has returned from the first
/// receive and sent another request. No scheduling delay defines the split.
fn serveHandoff(probe: *FakeProbe, handoff: Handoff, split: usize) !void {
    errdefer _ = std.c.shutdown(probe.fd, std.posix.SHUT.WR);
    var request: proto.ExecRequest.Decoded = undefined;
    try probe.readRequest(&request);
    const first_id = request.run_id;
    if (handoff != .busy) {
        try probe.sendEvent(.{ .kind = .accepted, .run_id = first_id });
        try probe.sendOutput(first_id, 0, .stdout, if (handoff == .digest) "ab" ** 32 ++ "  /model\n" else "first");
    }

    const event: proto.ExecEvent = if (handoff == .busy)
        .{ .kind = .rejected, .reason = .busy, .run_id = first_id }
    else
        .{ .kind = .exited, .run_id = first_id };
    var tick = proto.sentinelFrame(1);
    tick.linux_flags = proto.linux_flag_firmware_sampled;
    tick.firmware_throttle = 0x80;
    const packet = std.mem.asBytes(&event).* ++ std.mem.asBytes(&tick).*;
    const cut = @sizeOf(proto.ExecEvent) + split;
    try testing.expectEqual(cut, try net.write(probe.fd, packet[0..cut]));

    try probe.readRequest(&request);
    const expected_id = if (handoff == .busy) first_id else first_id + 1;
    try testing.expectEqual(expected_id, request.run_id);
    try probe.sendBytes(packet[cut..]);
    try probe.sendEvent(.{ .kind = .accepted, .run_id = request.run_id });
    try probe.sendOutput(request.run_id, 0, .stdout, "result");
    try probe.sendEvent(.{ .kind = .exited, .run_id = request.run_id });
}

fn checkHandoff(handoff: Handoff, split: usize) !void {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const thread = try std.Thread.spawn(.{}, serveHandoff, .{ &probe, handoff, split });
    defer thread.join();
    // Unblock a pending readRequest if the first request fails.
    defer _ = std.c.shutdown(probe.client.fd, std.posix.SHUT.WR);

    var capture: Capture = .{};
    defer capture.deinit();
    var options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    switch (handoff) {
        .busy => {},
        .repetition => {
            const first = try run(&probe.client, options, capture.sink());
            try testing.expect(first.succeeded());
            try testing.expectEqualStrings("first", capture.stdout.items);
            capture.stdout.clearRetainingCapacity();
            options.run_id += 1;
        },
        .digest => {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const digests = try @import("remote_digest.zig").hash(arena.allocator(), &probe.client, options.run_id, "/bin/sha256sum", &.{"/model"}, true, .{});
            try testing.expectEqualStrings("ab" ** 32, digests[0]);
            options.run_id += 1;
        },
    }
    const result = try runWhenFree(&probe.client, options, capture.sink(), .{ .retry_ms = 0 });
    try testing.expect(result.succeeded());
    try testing.expectEqualStrings("result", capture.stdout.items);
    try testing.expectEqual(@as(u64, 6), result.stdout_bytes);
    try testing.expectEqual(@as(u32, 0), result.telemetry.samples);
    try testing.expectEqual(@as(?u8, 8), result.telemetry.firmware_since_boot_before);
}

test "exec handoff keeps fragmented telemetry across a busy retry" {
    try checkHandoff(.busy, 64);
}

test "exec handoff keeps fragmented telemetry between repetitions" {
    try checkHandoff(.repetition, 64);
}

test "exec handoff keeps fragmented telemetry from digest to first repetition" {
    try checkHandoff(.digest, 64);
}

test "exec handoff at the start of a tick" {
    try checkHandoff(.busy, 0);
}

test "exec handoff keeps an intact queued tick as the next baseline" {
    try checkHandoff(.busy, @sizeOf(proto.TelemetryFrame));
}

test "exec handoff can split inside the magic or just before the last byte" {
    for ([_]usize{ 1, 3, 4, @sizeOf(proto.TelemetryFrame) - 1 }) |split| try checkHandoff(.repetition, split);
}

test "exec handoff after acceptance keeps same-ID connections isolated" {
    var a = try FakeProbe.init();
    defer a.deinit();
    var b = try FakeProbe.init();
    defer b.deinit();
    const probes = [_]*FakeProbe{ &a, &b };
    const options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    const accepted: proto.ExecEvent = .{ .kind = .accepted, .run_id = options.run_id };
    const cut = @offsetOf(proto.ExecEvent, "exit_code");
    for (probes, 1..) |probe, elapsed| {
        try sendRequest(&probe.client, options);
        var request: proto.ExecRequest.Decoded = undefined;
        try probe.readRequest(&request);
        const exit: proto.ExecEvent = .{ .kind = .exited, .run_id = request.run_id, .elapsed_ns = elapsed };
        const packet = std.mem.asBytes(&accepted).* ++ std.mem.asBytes(&exit).*;
        try probe.sendBytes(packet[0 .. @sizeOf(proto.ExecEvent) + cut]);
        try testing.expectEqual(proto.ExecEvent.Kind.accepted, (try awaitAccepted(&probe.client, options)).kind);
    }
    // Only the prefixes distinguish these two exits.
    for (probes, 1..) |probe, elapsed| {
        try probe.sendBytes(&@as([@sizeOf(proto.ExecEvent) - cut]u8, @splat(0)));
        const result = try receive(&probe.client, options, discard, .terminal);
        try testing.expect(result.succeeded());
        try testing.expectEqual(elapsed, result.elapsed_ns);
    }
}

const comparison = @import("comparison/run.zig");
const comparison_result = @import("comparison/result.zig");

/// One measured repetition as run 7 on `conn`, scored from a JSON summary.
fn compareOnce(arena: std.mem.Allocator, conn: *Connection, recorder: ?comparison.Recorder) !comparison_result.Result {
    const Transport = struct {
        fn execute(context: *anyopaque, invocation: comparison.Invocation, sink: Sink) !Outcome {
            return runWhenFree(@ptrCast(@alignCast(context)), .{
                .run_id = 7,
                .argv = invocation.argv,
                .timeout_ms = invocation.timeout_ms,
                .client_deadline_ms = 2000,
            }, sink, .{ .retry_ms = 1, .limit_ms = 1 });
        }
    };
    return comparison.execute(testing.allocator, arena, .{
        .run_id = 7,
        .device = "test",
        .model_path = "/model",
        .policy = .{ .warmup = false, .reps = 1 },
        .arms = &.{.{
            .id = "fixture",
            .label = "fixture",
            .parser = .json_object,
            .metrics = .{ .prefill = "prefill", .decode = "decode" },
            .fidelity = .summary,
            .argv = &.{"/bin/test"},
        }},
    }, .{ .context = conn, .execute = Transport.execute }, recorder);
}

fn checkRetryOutput(populated: bool) !void {
    const Receipt = @import("comparison/receipt.zig").Receipt;

    var probe = try FakeProbe.init();
    defer probe.deinit();
    // Both attempts use ID 7. An acceptance for another run cannot start it.
    try probe.sendEvent(.{ .kind = .accepted, .run_id = 8 });
    try probe.sendOutput(7, 0, .stdout, "{\"decode\":999}");
    try probe.sendOutput(7, 1, .stderr, "stale");
    try probe.sendEvent(.{ .kind = .rejected, .reason = .busy, .run_id = 7 });
    try probe.sendEvent(.{ .kind = .accepted, .run_id = 7 });
    try probe.sendOutput(8, 0, .stdout, "unrelated");
    try probe.sendOutput(8, 1, .stderr, "unrelated");
    const stdout = if (populated) "{\"decode\":123}" else "";
    const stderr = if (populated) "fresh" else "";
    if (populated) {
        try probe.sendOutput(7, 0, .stdout, stdout);
        try probe.sendOutput(7, 1, .stderr, stderr);
    }
    try probe.sendEvent(.{ .kind = .exited, .run_id = 7 });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var receipt = try Receipt.create(alloc, testing.io, root, "retry", 7, &.{"fixture"});
    defer receipt.deinit();
    const result = try compareOnce(alloc, &probe.client, receipt.recorder());

    const rep = result.baseline().repetitions[0];
    try testing.expectEqual(stdout.len, rep.stdout_bytes);
    try testing.expectEqual(stderr.len, rep.stderr_bytes);
    try testing.expectEqual(if (populated) @as(?f64, 123) else null, rep.sample.decode_tps);
    try testing.expectEqual(populated, rep.sample.any());
    try testing.expectEqual(if (populated) comparison_result.Failure.none else .malformed, rep.failure);
    try testing.expectEqual(populated, result.baseline().complete);
    try testing.expect(receipt.complete());
    inline for (.{ "stdout", "stderr" }, .{ stdout, stderr }) |stream, expected| {
        const path = try std.fmt.allocPrint(alloc, "{s}/fixture/round1." ++ stream, .{receipt.root});
        try testing.expectEqualStrings(expected, try std.Io.Dir.cwd().readFileAlloc(testing.io, path, alloc, .limited(1024)));
    }
}

test "pre-accept output cannot score an empty busy retry" {
    try checkRetryOutput(false);
}

test "pre-accept output stays out of a populated busy retry and its receipt" {
    try checkRetryOutput(true);
}

test "pre-accept output leaves counters untouched and accepted output survives awaitAccepted" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    try sendRequest(&probe.client, options);
    try probe.sendOutput(1, 9, .stdout, "early");
    try probe.sendOutput(1, 10, .stderr, "early");
    try probe.sendEvent(.{ .kind = .accepted, .run_id = 1 });
    try probe.sendOutput(1, 0, .stdout, "ok");
    try probe.sendEvent(.{ .kind = .exited, .run_id = 1 });

    const start = try awaitAccepted(&probe.client, options);
    try testing.expectEqual(.accepted, start.kind);
    try testing.expectEqual(0, start.stdout_bytes);
    try testing.expectEqual(0, start.stderr_bytes);
    try testing.expectEqual(0, start.out_of_order);
    var capture: Capture = .{};
    defer capture.deinit();
    const end = try receive(&probe.client, options, capture.sink(), .terminal);
    try testing.expect(end.succeeded());
    try testing.expectEqual(2, end.stdout_bytes);
    try testing.expectEqual(0, end.out_of_order);
    try testing.expectEqualStrings("ok", capture.stdout.items);
}

test "a run's output reaches the sink and its exit reaches the caller" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            // A tick from before the child existed: the probe has been
            // sending these since the bench connected.
            fake.sendTelemetry(.{ .soc_temp_mc = 30_000, .power_mw = 1_000 }) catch return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            fake.sendOutput(request.run_id, 0, .stdout, "[{\"avg_ts\":1}") catch return;
            fake.sendTelemetry(.{ .soc_temp_mc = 41_800, .power_mw = 3_100 }) catch return;
            fake.sendTelemetry(.{ .soc_temp_mc = 42_200, .power_mw = 3_050, .throttling = 1 }) catch return;
            fake.sendOutput(request.run_id, 1, .stderr, "loading model\n") catch return;
            fake.sendOutput(request.run_id, 2, .stdout, "]") catch return;
            fake.sendEvent(.{
                .kind = .exited,
                .run_id = request.run_id,
                .exit_code = 0,
                .elapsed_ns = 5_000,
            }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    const outcome = try run(&probe.client, .{
        .run_id = 7,
        .timeout_ms = 10_000,
        .argv = &.{ "/data/local/tmp/llama-bench", "-o", "json" },
        .client_deadline_ms = 5_000,
    }, capture.sink());

    try testing.expect(outcome.succeeded());
    try testing.expect(outcome.metrics == null);
    try testing.expectEqual(@as(u32, 0), outcome.out_of_order);
    try testing.expectEqual(@as(u64, 14), outcome.stdout_bytes);
    // Telemetry interleaved mid-run must not land in either stream.
    try testing.expectEqualStrings("[{\"avg_ts\":1}]", capture.stdout.items);
    try testing.expectEqualStrings("loading model\n", capture.stderr.items);

    // ...and must be kept: a decode number from a 42 C device is not the
    // same measurement as one from a 33 C device, and the receipt has to
    // be able to say which this was.
    // Two ticks, not three: the one that arrived before `accepted`
    // describes the device before this child existed.
    try testing.expectEqual(@as(u32, 2), outcome.telemetry.samples);
    try testing.expect(outcome.telemetry.sawSocTemp());
    try testing.expectEqual(@as(i32, 41_800), outcome.telemetry.soc_temp_mc_min);
    try testing.expectEqual(@as(i32, 42_200), outcome.telemetry.soc_temp_mc_max);
    try testing.expectEqual(@as(u32, 3_050), outcome.telemetry.power_mw_min);
    try testing.expect(outcome.telemetry.throttled);
}

test "a Pi run keeps the firmware's bits on either side of it, the clock range and swap" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            // Before the child: the soft temperature limit was hit some
            // time since boot, and that is not this run's doing.
            fake.sendTelemetry(.{ .firmware_throttle = 0x80, .arm_clock_mhz = 2400, .swapped_out = false }) catch return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            fake.sendTelemetry(.{ .firmware_throttle = 0x80, .arm_clock_mhz = 2400, .swapped_out = false, .swapped_in = true }) catch return;
            // Under-voltage came and went between two samples: only its
            // "since boot" bit shows.
            fake.sendTelemetry(.{ .firmware_throttle = 0x90, .arm_clock_mhz = 1500, .swapped_out = true }) catch return;
            fake.sendEvent(.{ .kind = .exited, .run_id = request.run_id }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    const outcome = try run(&probe.client, .{
        .run_id = 9,
        .timeout_ms = 10_000,
        .argv = &.{"/home/pi/.cache/zzzbench/zzz-1/zzz"},
        .client_deadline_ms = 5_000,
    }, capture.sink());
    const seen = outcome.telemetry;
    try testing.expectEqual(@as(u32, 2), seen.firmware_samples);
    try testing.expectEqual(@as(u8, 0), seen.firmware_now);
    try testing.expectEqual(@as(?u8, 0x8), seen.firmware_since_boot_before);
    try testing.expectEqual(@as(u8, 0x9), seen.firmware_since_boot_after);
    try testing.expectEqual(proto.firmware_under_voltage, seen.firmwareNew());
    try testing.expect(seen.sawArmClock());
    try testing.expectEqual(@as(u16, 1500), seen.arm_clock_mhz_min);
    try testing.expectEqual(@as(u16, 2400), seen.arm_clock_mhz_max);
    try testing.expectEqual(@as(u32, 2), seen.swap_samples);
    try testing.expect(seen.swapped_out);
    try testing.expect(seen.swapped_in);
    try testing.expect(!seen.firmware_unreadable);
}

test "a run is judged on the device's state as it started, from the newest frame before it" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            // A stale frame from the gap between runs, then the probe's
            // frame from just before the spawn: throttled at that instant,
            // with a failed read. The run's own frames are clean.
            fake.readRequest(&request) catch return;
            fake.sendTelemetry(.{ .firmware_throttle = 0x82 }) catch return;
            fake.sendTelemetry(.{ .firmware_throttle = 0x88, .firmware_read_failed = true }) catch return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            fake.sendTelemetry(.{ .firmware_throttle = 0x80 }) catch return;
            fake.sendEvent(.{ .kind = .exited, .run_id = request.run_id }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    const outcome = try run(&probe.client, .{
        .run_id = 9,
        .timeout_ms = 10_000,
        .argv = &.{"/home/pi/zzz"},
        .client_deadline_ms = 5_000,
    }, capture.sink());
    const seen = outcome.telemetry;
    // The start counts against the run; the stale frame does not.
    try testing.expectEqual(proto.firmware_soft_temp_limit, seen.firmware_now);
    try testing.expect(seen.firmware_read_failed);
    try testing.expectEqual(@as(?u8, 0x8), seen.firmware_since_boot_before);
    try testing.expectEqual(@as(u8, 0), seen.firmwareNew());
    // One sample in the run itself; the start frame is not one of them.
    try testing.expectEqual(@as(u32, 1), seen.firmware_samples);
}

test "a refused run is reported, not retried or mistaken for a result" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            fake.sendOutput(request.run_id, 9, .stdout, "early") catch return;
            fake.sendOutput(request.run_id, 10, .stderr, "early") catch return;
            fake.sendEvent(.{
                .kind = .rejected,
                .reason = .disabled,
                .run_id = request.run_id,
            }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    const outcome = try run(&probe.client, .{
        .run_id = 9,
        .timeout_ms = 1_000,
        .argv = &.{"/bin/true"},
        .client_deadline_ms = 5_000,
    }, capture.sink());

    try testing.expect(!outcome.succeeded());
    try testing.expectEqual(proto.ExecEvent.Kind.rejected, outcome.kind);
    try testing.expectEqual(proto.ExecEvent.Reason.disabled, outcome.reason);
    try testing.expectEqual(0, outcome.stdout_bytes);
    try testing.expectEqual(0, outcome.stderr_bytes);
    try testing.expectEqual(0, outcome.out_of_order);
    try testing.expectEqualStrings("", capture.stdout.items);
    try testing.expectEqualStrings("", capture.stderr.items);
}

const WaitCounter = struct {
    notices: u32 = 0,

    fn notice(self: *WaitCounter) Wait.Notice {
        return .{ .context = self, .waiting = waiting };
    }

    fn waiting(context: *anyopaque, _: Wait) void {
        const self: *WaitCounter = @ptrCast(@alignCast(context));
        self.notices += 1;
    }
};

test "a device busy with another bench's run is asked again until it is free" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            // Twice refused: another probe holds the device.
            for (0..2) |_| {
                fake.readRequest(&request) catch return;
                fake.sendEvent(.{ .kind = .rejected, .reason = .busy, .run_id = request.run_id }) catch return;
            }
            fake.readRequest(&request) catch return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            fake.sendOutput(request.run_id, 0, .stdout, "done") catch return;
            fake.sendEvent(.{ .kind = .exited, .run_id = request.run_id }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    var counter: WaitCounter = .{};
    const outcome = try runWhenFree(&probe.client, .{
        .run_id = 9,
        .timeout_ms = 1_000,
        .argv = &.{"/bin/true"},
        .client_deadline_ms = 5_000,
    }, capture.sink(), .{ .retry_ms = 1, .notice = counter.notice() });
    try testing.expect(outcome.succeeded());
    try testing.expectEqualStrings("done", capture.stdout.items);
    // Said once, not once per ask.
    try testing.expectEqual(@as(u32, 1), counter.notices);
}

test "a device that stays busy past the limit is reported busy, and other refusals are not waited on" {
    for ([_]u32{ 1, 0 }) |retry_ms| {
        var probe = try FakeProbe.init();
        defer probe.deinit();
        var capture: Capture = .{};
        defer capture.deinit();

        const thread = try std.Thread.spawn(.{}, struct {
            fn serve(fake: *FakeProbe) void {
                var request: proto.ExecRequest.Decoded = undefined;
                // Limit 3 ms at 1 ms a wait, the least there is: the first ask
                // and three more.
                for (0..4) |_| {
                    fake.readRequest(&request) catch return;
                    fake.sendEvent(.{ .kind = .rejected, .reason = .busy, .run_id = request.run_id }) catch return;
                }
                fake.readRequest(&request) catch return;
                fake.sendEvent(.{ .kind = .rejected, .reason = .disabled, .run_id = request.run_id }) catch return;
            }
        }.serve, .{&probe});
        defer thread.join();

        const busy = try runWhenFree(&probe.client, .{
            .run_id = 9,
            .timeout_ms = 1_000,
            .argv = &.{"/bin/true"},
            .client_deadline_ms = 5_000,
        }, capture.sink(), .{ .retry_ms = retry_ms, .limit_ms = 3 });
        try testing.expectEqual(proto.ExecEvent.Kind.rejected, busy.kind);
        try testing.expectEqual(proto.ExecEvent.Reason.busy, busy.reason);

        const disabled = try runWhenFree(&probe.client, .{
            .run_id = 10,
            .timeout_ms = 1_000,
            .argv = &.{"/bin/true"},
            .client_deadline_ms = 5_000,
        }, capture.sink(), .{ .retry_ms = retry_ms });
        try testing.expectEqual(proto.ExecEvent.Reason.disabled, disabled.reason);
    }
}

test "the busy limit is the comparison's, and a stop ends the wait" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            // The first run waits out the whole limit: 3 ms at 1 ms a
            // wait. The next is asked once and refused at once, and so is
            // the stopped one.
            for (0..6) |_| {
                fake.readRequest(&request) catch return;
                fake.sendEvent(.{ .kind = .rejected, .reason = .busy, .run_id = request.run_id }) catch return;
            }
        }
    }.serve, .{&probe});
    defer thread.join();

    var waited: u64 = 0;
    const options: Options = .{
        .run_id = 9,
        .timeout_ms = 1_000,
        .argv = &.{"/bin/true"},
        .client_deadline_ms = 5_000,
    };
    const first = try runWhenFree(&probe.client, options, capture.sink(), .{ .retry_ms = 1, .limit_ms = 3, .waited_ms = &waited });
    try testing.expectEqual(proto.ExecEvent.Reason.busy, first.reason);
    try testing.expectEqual(@as(u64, 3), waited);
    // The comparison's budget is spent: no second ten minutes.
    const second = try runWhenFree(&probe.client, options, capture.sink(), .{ .retry_ms = 1, .limit_ms = 3, .waited_ms = &waited });
    try testing.expectEqual(proto.ExecEvent.Reason.busy, second.reason);
    try testing.expectEqual(@as(u64, 3), waited);

    const Stopper = struct {
        fn requested(_: *anyopaque) bool {
            return true;
        }
    };
    var unused: u8 = 0;
    const stopped = try runWhenFree(&probe.client, options, capture.sink(), .{
        .retry_ms = 1,
        .stop = .{ .context = &unused, .requested = Stopper.requested },
    });
    try testing.expectEqual(proto.ExecEvent.Reason.busy, stopped.reason);
}

test "requested metrics reassemble before exit and never enter process output" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();
    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            if (!request.metrics) return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            var metrics: proto.ExecMetrics = .{ .run_id = request.run_id, .flags = proto.ExecMetrics.flag_usage, .minor_faults = 42 };
            const bytes = std.mem.asBytes(&metrics);
            fake.sendBytes(bytes[0..17]) catch return;
            fake.sendBytes(bytes[17..]) catch return;
            fake.sendEvent(.{ .kind = .exited, .run_id = request.run_id }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();
    const outcome = try run(&probe.client, .{
        .run_id = 41,
        .timeout_ms = 1000,
        .argv = &.{"/bin/true"},
        .client_deadline_ms = 2000,
        .metrics = true,
    }, capture.sink());
    try testing.expect(outcome.succeeded());
    try testing.expectEqual(@as(u64, 42), outcome.metrics.?.minor_faults);
    try testing.expectEqual(@as(usize, 0), capture.stdout.items.len);
}

test "exec desync on unknown magic stops further requests until reconnect" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    try probe.sendBytes("bad!");
    try testing.expectError(error.Desync, run(&probe.client, options, discard));
    try net.setNonBlocking(probe.fd);
    var request: proto.ExecRequest.Decoded = undefined;
    try probe.readRequest(&request);
    try testing.expectEqual(options.run_id, request.run_id);

    // The first request is drained. A second write would be readable
    // even if the client immediately failed on the same buffered bytes.
    options.run_id += 1;
    try testing.expectError(error.Desync, run(&probe.client, options, discard));
    var peer = [_]std.posix.pollfd{.{ .fd = probe.fd, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(0, try std.posix.poll(&peer, 0));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.Desync, @import("remote_digest.zig").hash(
        arena.allocator(),
        &probe.client,
        options.run_id,
        "/bin/sha256sum",
        &.{"/model"},
        true,
        .{},
    ));
    try testing.expectError(error.Desync, sendRequest(&probe.client, options));
    try testing.expectEqual(0, try std.posix.poll(&peer, 0));

    var fresh = try FakeProbe.init();
    defer fresh.deinit();
    try fresh.sendEvent(.{ .kind = .accepted, .run_id = options.run_id });
    try fresh.sendEvent(.{ .kind = .exited, .run_id = options.run_id });
    try testing.expect((try run(&fresh.client, options, discard)).succeeded());
    try net.setNonBlocking(fresh.fd);
    try fresh.readRequest(&request);
    try testing.expectEqual(options.run_id, request.run_id);
}

test "exec desync during awaitAccepted persists after consuming the invalid frame" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    try sendRequest(&probe.client, options);
    // A complete output frame with an invalid zero run ID is consumed.
    try probe.sendBytes(std.mem.asBytes(&proto.RawOutput{ .run_id = 0 }));
    try probe.sendEvent(.{ .kind = .accepted, .run_id = options.run_id });
    try testing.expectError(error.Desync, awaitAccepted(&probe.client, options));
    try testing.expectError(error.Desync, awaitAccepted(&probe.client, options));
    try testing.expectError(error.Desync, sendRequest(&probe.client, options));
}

test "a probe that stops answering fails the run instead of hanging" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            // Accepted, then silence: the device's own timeout would
            // normally end this, so the client's ceiling is what covers
            // a probe that died holding the socket open.
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            std.Io.sleep(testing.io, .fromMilliseconds(400), .awake) catch {};
        }
    }.serve, .{&probe});
    defer thread.join();

    try testing.expectError(error.ClientDeadline, run(&probe.client, .{
        .run_id = 11,
        .timeout_ms = 60_000,
        .argv = &.{"/bin/sleep"},
        .client_deadline_ms = 150,
    }, capture.sink()));
}

test "a run whose probe leaves right after it is reported by how it ended" {
    const id = 12;
    const options: Options = .{ .run_id = id, .timeout_ms = 60_000, .argv = &.{"/bin/true"}, .client_deadline_ms = 60_000 };
    const accepted: proto.ExecEvent = .{ .kind = .accepted, .run_id = id };
    const refused: proto.ExecEvent = .{ .kind = .rejected, .reason = .spawn_failed, .run_id = id };
    const exited: proto.ExecEvent = .{ .kind = .exited, .run_id = id };
    // With the frames around it more than one read takes, and less than a
    // socket holds.
    const output = "x" ** proto.RawOutput.max_payload;
    const Ending = enum { whole, refused, no_event, cut_event };
    for (std.enums.values(Ending)) |ending| for ([_]bool{ true, false }) |request_read| {
        var probe = try FakeProbe.init();
        defer net.close(probe.client.fd);
        var capture: Capture = .{};
        defer capture.deinit();

        // Everything the probe says, and its leaving, wait for the client.
        try sendRequest(&probe.client, options);
        {
            defer net.close(probe.fd);
            var request: proto.ExecRequest.Decoded = undefined;
            // Leaving with something unread is an error on the socket too.
            if (request_read) try probe.readRequest(&request);
            if (ending == .refused) {
                try probe.sendEvent(refused);
            } else {
                try probe.sendEvent(accepted);
                try probe.sendOutput(id, 0, .stdout, output);
                switch (ending) {
                    .whole => try probe.sendEvent(exited),
                    .cut_event => try probe.sendBytes(std.mem.asBytes(&exited)[0 .. @sizeOf(proto.ExecEvent) - 1]),
                    .no_event, .refused => {},
                }
            }
        }

        const received = receive(&probe.client, options, capture.sink(), .terminal);
        switch (ending) {
            .whole => try testing.expect((try received).succeeded()),
            .refused => try testing.expectEqual(proto.ExecEvent.Reason.spawn_failed, (try received).reason),
            .no_event, .cut_event => try testing.expectError(error.ProbeGone, received),
        }
        try testing.expectEqualStrings(if (ending == .refused) "" else output, capture.stdout.items);
        // Nothing is left, and the connection is over.
        try testing.expectError(error.ProbeGone, receive(&probe.client, options, capture.sink(), .terminal));
    };
}

test "exec is gated on the probe advertising it" {
    var hello = proto.Hello{};
    try testing.expect(!available(&hello));
    hello.capabilities = proto.capability_exec;
    try testing.expect(available(&hello));
    // The protocol level is required in addition to the capability bit.
    hello.proto_version = proto.exec_min_version - 1;
    try testing.expect(!available(&hello));
}

test "telemetry counters stop at their limit instead of wrapping" {
    const limit = std.math.maxInt(u32);
    var seen: Telemetry = .{ .samples = limit - 1, .firmware_samples = limit - 1, .swap_samples = limit - 1 };
    var frame = proto.sentinelFrame(1);
    frame.linux_flags = proto.linux_flag_firmware_sampled | proto.linux_flag_swap_sampled;
    // Up to the limit, and one frame past it.
    for (0..2) |_| {
        seen.observe(&frame);
        try testing.expectEqual(limit, seen.samples);
        try testing.expectEqual(limit, seen.firmware_samples);
        try testing.expectEqual(limit, seen.swap_samples);
    }
}

test "a probe with no readable sensors reports absent, not zero" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    var capture: Capture = .{};
    defer capture.deinit();

    const thread = try std.Thread.spawn(.{}, struct {
        fn serve(fake: *FakeProbe) void {
            var request: proto.ExecRequest.Decoded = undefined;
            fake.readRequest(&request) catch return;
            fake.sendEvent(.{ .kind = .accepted, .run_id = request.run_id }) catch return;
            // `sentinelFrame` is what a probe emits when sysfs gives it
            // nothing: INT32_MIN thermal zones, unsampled power.
            const frame = proto.sentinelFrame(1);
            const bytes: *const [@sizeOf(proto.TelemetryFrame)]u8 = @ptrCast(&frame);
            fake.sendBytes(bytes) catch return;
            fake.sendEvent(.{ .kind = .exited, .run_id = request.run_id }) catch return;
        }
    }.serve, .{&probe});
    defer thread.join();

    const outcome = try run(&probe.client, .{
        .run_id = 13,
        .timeout_ms = 1_000,
        .argv = &.{"/bin/true"},
        .client_deadline_ms = 5_000,
    }, capture.sink());

    try testing.expectEqual(@as(u32, 1), outcome.telemetry.samples);
    // Sampled nothing is not "measured zero" — a receipt that folded
    // these together would read as a stone-cold device.
    try testing.expect(!outcome.telemetry.sawSocTemp());
    try testing.expect(!outcome.telemetry.sawPower());
}

test "an exec run is spoken in known bytes" {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const options: Options = .{
        .run_id = 42,
        .timeout_ms = 5000,
        .argv = &.{ "/bin/true", "x" },
        .environment = &.{"A=b c"},
        .client_deadline_ms = 2000,
        .metrics = true,
    };
    const run_id = "\x2a\x00\x00\x00\x00\x00\x00\x00";
    var sent: [256]u8 = undefined;
    try sendRequest(&probe.client, options);
    try testing.expectEqualSlices(
        u8,
        "Ezzz" ++ "\x01\x00" ++ "\x01\x00" ++ "\x15\x00\x00\x00" ++ "\x88\x13\x00\x00" ++ run_id ++
            "\x02\x00" ++ "\x01\x00" ++ "\x00" ** 4 ++
            "\x09\x00" ++ "/bin/true" ++ "\x01\x00" ++ "x" ++ "\x05\x00" ++ "A=b c" ++ "\x00" ** 3,
        sent[0..try std.posix.read(probe.fd, &sent)],
    );

    const accepted = "Vzzz" ++ "\x01\x00" ++ "\x01\x00" ++ run_id ++ "\x00" ** 16;
    const stdout = "Ozzz" ++ "\x01\x00" ++ "\x01\x00" ++ "\x03\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ run_id ++ "out" ++ "\x00" ** 5;
    const stderr = "Ozzz" ++ "\x01\x00" ++ "\x02\x00" ++ "\x08\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ run_id ++ "8 bytes\n";
    const timed_out = "Vzzz" ++ "\x01\x00" ++ "\x03\x05" ++ run_id ++
        "\x15\xcd\x5b\x07\x00\x00\x00\x00" ++ "\xff\xff\xff\xff" ++ "\x09\x00" ++ "\x00\x00";
    try probe.sendBytes(accepted ++ stdout ++ stderr ++ timed_out);
    var capture: Capture = .{};
    defer capture.deinit();
    const outcome = try receive(&probe.client, options, capture.sink(), .terminal);
    try testing.expectEqualStrings("out", capture.stdout.items);
    try testing.expectEqualStrings("8 bytes\n", capture.stderr.items);
    try testing.expectEqual(proto.ExecEvent.Kind.exited, outcome.kind);
    try testing.expectEqual(proto.ExecEvent.Reason.timeout, outcome.reason);
    try testing.expectEqual(123_456_789, outcome.elapsed_ns);
    try testing.expectEqual(-1, outcome.exit_code);
    try testing.expectEqual(9, outcome.signal);
    try testing.expectEqual(0, outcome.out_of_order);
}

fn expectDesync(frame: []const u8) !void {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const options: Options = .{ .run_id = 1, .timeout_ms = 1000, .argv = &.{"/bin/test"}, .client_deadline_ms = 2000 };
    try probe.sendEvent(.{ .kind = .accepted, .run_id = 1 });
    try probe.sendBytes(frame);
    try probe.sendEvent(.{ .kind = .exited, .run_id = 1 });
    try testing.expectError(error.Desync, run(&probe.client, options, discard));
    try testing.expect(probe.client.desynced);
}

test "an exec event with an undefined kind or reason is a desync" {
    const event: proto.ExecEvent = .{ .kind = .exited, .run_id = 1 };
    const kind_at = 6;
    const reason_at = 7;
    for ([_]struct { usize, u8 }{ .{ kind_at, 0 }, .{ kind_at, 5 }, .{ kind_at, 255 }, .{ reason_at, 10 }, .{ reason_at, 255 } }) |case| {
        var bytes = std.mem.asBytes(&event).*;
        bytes[case[0]] = case[1];
        try expectDesync(&bytes);
    }
}

test "an exec client skips no frame of a version it does not know" {
    const event: proto.ExecEvent = .{ .kind = .exited, .run_id = 1 };
    // Hello and the engine report are frames this client otherwise skips.
    for ([_][]const u8{
        std.mem.asBytes(&event),
        std.mem.asBytes(&proto.sentinelFrame(1)),
        std.mem.asBytes(&proto.ExecMetrics{ .run_id = 1 }),
        std.mem.asBytes(&proto.Hello{}),
        std.mem.asBytes(&proto.EngineReport{ .ts_ns = 1, .token_index = 0, .tokens_total = 0, .decode_tok_s = 0, .prefill_tok_s = 0 }),
    }) |frame| {
        var bytes: [@sizeOf(proto.ExecMetrics)]u8 = undefined;
        @memcpy(bytes[0..frame.len], frame);
        for ([_]u16{ 0, 2 }) |version| {
            std.mem.writeInt(u16, bytes[4..6], version, .little);
            try expectDesync(bytes[0..frame.len]);
        }
    }
}

test "a run whose output skipped, repeated or swapped a chunk is not a measurement" {
    const Chunk = struct { seq: u32, text: []const u8 };
    const Case = struct { chunks: []const Chunk, failure: comparison_result.Failure };
    for ([_]Case{
        // All of these parse. Only the first is what the engine wrote.
        .{ .chunks = &.{ .{ .seq = 0, .text = "{\"decode\":1" }, .{ .seq = 1, .text = "23}" } }, .failure = .none },
        .{ .chunks = &.{ .{ .seq = 0, .text = "{\"decode\":1" }, .{ .seq = 2, .text = "3}" } }, .failure = .incomplete_output },
        .{ .chunks = &.{.{ .seq = 1, .text = "{\"decode\":123}" }}, .failure = .incomplete_output },
        .{ .chunks = &.{ .{ .seq = 0, .text = "{\"decode\":1" }, .{ .seq = 1, .text = "2" }, .{ .seq = 1, .text = "2" }, .{ .seq = 2, .text = "3}" } }, .failure = .incomplete_output },
        .{ .chunks = &.{ .{ .seq = 0, .text = "{\"decode\":1" }, .{ .seq = 2, .text = "3" }, .{ .seq = 1, .text = "2" }, .{ .seq = 3, .text = "}" } }, .failure = .incomplete_output },
    }) |case| {
        var probe = try FakeProbe.init();
        defer probe.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try probe.sendEvent(.{ .kind = .accepted, .run_id = 7 });
        for (case.chunks) |chunk| try probe.sendOutput(7, chunk.seq, .stdout, chunk.text);
        try probe.sendEvent(.{ .kind = .exited, .run_id = 7 });

        const result = try compareOnce(arena.allocator(), &probe.client, null);
        const repetition = result.baseline().repetitions[0];
        try testing.expectEqual(case.failure, repetition.failure);
        try testing.expectEqual(case.failure == .none, repetition.valid());
        try testing.expectEqual(if (case.failure == .none) @as(?f64, 123) else null, result.baseline().metrics.get(.decode).tps);
    }
}

/// What `remote_digest.hash` makes of one run: `chunks` numbered by `seqs`,
/// then `end`.
fn hashOver(arena: std.mem.Allocator, paths: []const []const u8, chunks: []const []const u8, seqs: []const u32, end: proto.ExecEvent) ![]const []const u8 {
    var probe = try FakeProbe.init();
    defer probe.deinit();
    const Server = struct {
        fn serve(fake: *FakeProbe, texts: []const []const u8, numbers: []const u32, event: proto.ExecEvent) void {
            fake.sendEvent(.{ .kind = .accepted, .run_id = event.run_id }) catch return;
            for (texts, numbers) |text, seq| fake.sendOutput(event.run_id, seq, .stdout, text) catch return;
            fake.sendEvent(event) catch return;
        }
    };
    const thread = try std.Thread.spawn(.{}, Server.serve, .{ &probe, chunks, seqs, end });
    defer thread.join();
    return @import("remote_digest.zig").hash(arena, &probe.client, end.run_id, "/bin/sha256sum", paths, true, .{});
}

test "digests are read only from output that arrived whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths: []const []const u8 = &.{ "/model", "/engine" };
    const model_line = "ab" ** 32 ++ "  /model\n";
    const engine_line = "cd" ** 32 ++ "  /engine\n";
    const exited: proto.ExecEvent = .{ .kind = .exited, .run_id = 3 };

    // sha256sum exits 1 when a path is missing; the other digest stands.
    const partial = try hashOver(arena, paths, &.{model_line}, &.{0}, .{ .kind = .exited, .run_id = 3, .exit_code = 1 });
    try testing.expectEqualStrings("ab" ** 32, partial[0]);
    try testing.expectEqualStrings("", partial[1]);

    // The lost chunk joins half of one digest to half of the other.
    try testing.expectError(error.HashIncomplete, hashOver(
        arena,
        paths,
        &.{ model_line[0..32], engine_line[32..] },
        &.{ 0, 2 },
        exited,
    ));
    // Killed part way: what it had not printed is unknown, not absent.
    for ([_]proto.ExecEvent{
        .{ .kind = .exited, .reason = .timeout, .run_id = 3, .signal = 9 },
        .{ .kind = .exited, .reason = .output_limit, .run_id = 3 },
        .{ .kind = .exited, .run_id = 3, .signal = 9 },
        .{ .kind = .cancelled, .reason = .client_cancel, .run_id = 3 },
    }) |end| {
        try testing.expectError(error.HashIncomplete, hashOver(arena, paths, &.{model_line}, &.{0}, end));
    }
    // More than the buffer holds: the engine's line would be dropped.
    const filler = "x" ** 4095 ++ "\n";
    try testing.expectError(error.HashIncomplete, hashOver(
        arena,
        paths,
        &.{ model_line, filler, filler, filler, filler, engine_line },
        &.{ 0, 1, 2, 3, 4, 5 },
        exited,
    ));
}
