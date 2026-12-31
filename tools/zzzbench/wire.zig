//! Probe socket plumbing: connect, read Hello, pull frames off the
//! stream, send requests back.
//!
//! Everything here is about the *wire* — nothing in this file knows
//! what a frame will be rendered as.

const std = @import("std");
const proto = @import("proto");
const net = @import("net_compat");
const time_compat = @import("time_compat");
const host_lookup = @import("host_lookup.zig");
const ssh_transport = @import("ssh_transport.zig");

/// Reconnect backoff bounds, shared by the primary probe and every
/// peer added via `--probe`. Each connection tracks its own next-
/// retry timestamp + current backoff; both reset to the floor on a
/// successful reconnect.
pub const reconnect_min_ms: i64 = 250;
pub const reconnect_max_ms: i64 = 4000;

/// Bits that mean the probe has left. A TCP RST, as from a probe that
/// was killed, sets POLL.ERR alone: a loop that looks only for POLL.IN
/// spins on it. POLL.HUP fires on orderly close, beside POLL.IN while what
/// the probe sent first is still to be read; POLL.NVAL means the descriptor
/// is not open, which nothing here should cause.
pub const sock_err_mask: i16 = std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;

/// Result of `extractFrame`. The probe socket carries TelemetryFrame
/// (128 B), optional HardwareInfo (128 B), and EngineReport (64 B)
/// interleaved on the same stream; the bench dispatches by leading
/// magic. Frames are returned by value (small structs, fits-in-cache)
/// so the caller doesn't have to coordinate buffer lifetimes with the
/// read pump.
pub const Frame = union(enum) {
    /// Buffer doesn't contain a full frame yet — keep reading.
    none,
    /// Leading magic doesn't match any known frame, or the frame is not
    /// one the protocol defines (`knownVersion`, the engine phases);
    /// caller closes the connection and reconnects to resync.
    desync,
    hello: proto.Hello,
    telemetry: proto.TelemetryFrame,
    hardware_info: proto.HardwareInfo,
    engine_report: proto.EngineReport,
    token_text: TokenText,
};

/// A decoded-text chunk lifted out of the read buffer. Carries its own
/// storage for the same reason the fixed frames are returned by value:
/// the caller must not have to finish with it before the read pump
/// reuses the buffer underneath.
pub const TokenText = struct {
    seq: u32,
    final: bool,
    buf: [proto.TokenText.max_payload]u8,
    len: u16,

    /// Borrows `self`.
    pub fn slice(self: *const TokenText) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Whether a whole frame is of the version this bench was built against.
/// The magic alone gives a frame's length, for that version: another
/// version's frame can neither be read nor stepped over.
pub fn knownVersion(frame: []const u8) bool {
    return std.mem.readInt(u16, frame[4..6], .little) == 1;
}

/// The last phase an `EngineReport` defines: the final report.
const engine_phase_max: u8 = 2;

/// Pull one frame out of `read_buf[0..read_pos]` if a full one is
/// available, advancing `read_pos` past it. Any remaining bytes (the
/// start of the next frame) are shifted to the head of the buffer.
/// Call in a loop until `.none`, then read more bytes and try again.
///
/// `read_buf` must be aligned to `@alignOf(proto.TelemetryFrame)` (=8)
/// at index 0; both the primary and peer read buffers declare that
/// alignment explicitly. Every frame's total size is a multiple of 8
/// — the fixed ones by construction, the variable one because
/// `TokenText.payloadSpan` pads to it — so the head stays aligned
/// after a shift-down too. `read_buf` must also be at least
/// `proto.max_frame_bytes` long, or a legal frame could never fit and
/// the pump would stall on a buffer that never drains.
pub fn extractFrame(read_buf: []u8, read_pos: *usize) Frame {
    std.debug.assert(read_buf.len >= proto.max_frame_bytes);

    const fs = switch (proto.frameSpan(read_buf[0..read_pos.*])) {
        .need_more => return .none,
        .desync => return .desync,
        .total => |n| n,
    };
    if (read_pos.* < fs) return .none;
    if (!knownVersion(read_buf[0..fs])) return .desync;

    const m = std.mem.readInt(u32, read_buf[0..4], .little);
    const out: Frame = switch (m) {
        proto.hello_magic => .{
            .hello = @as(*const proto.Hello, @ptrCast(@alignCast(read_buf.ptr))).*,
        },
        proto.magic => .{
            .telemetry = @as(*const proto.TelemetryFrame, @ptrCast(@alignCast(read_buf.ptr))).*,
        },
        proto.hardware_info_magic => .{
            .hardware_info = @as(*const proto.HardwareInfo, @ptrCast(@alignCast(read_buf.ptr))).*,
        },
        proto.engine_report_magic => blk: {
            const report: *const proto.EngineReport = @ptrCast(@alignCast(read_buf.ptr));
            if (report.phase > engine_phase_max) return .desync;
            break :blk .{ .engine_report = report.* };
        },
        proto.token_text_magic => blk: {
            const hdr: *const proto.TokenText = @ptrCast(@alignCast(read_buf.ptr));
            var text: TokenText = .{
                .seq = hdr.seq,
                .final = hdr.flags & proto.TokenText.flag_final != 0,
                .buf = undefined,
                .len = @intCast(hdr.byte_len),
            };
            const body = read_buf[proto.TokenText.header_bytes..][0..text.len];
            @memcpy(text.buf[0..text.len], body);
            break :blk .{ .token_text = text };
        },
        else => return .desync,
    };

    const remaining = read_pos.* - fs;
    if (remaining > 0) {
        std.mem.copyForwards(u8, read_buf[0..remaining], read_buf[fs..read_pos.*]);
    }
    read_pos.* = remaining;
    return out;
}

/// True when the Hello came from the iOS probe app, which cannot
/// sample per-core utilisation or CPU frequencies. Drives the
/// alternate stat rows rather than rendering unavailable fields as
/// sampled zeros.
pub fn isIosProbe(hello: *const proto.Hello) bool {
    const source = proto.Hello.sourceSlice(&hello.source);
    const soc = proto.Hello.nameSlice(&hello.soc_name);
    return std.mem.startsWith(u8, source, "ios network") or
        std.mem.startsWith(u8, soc, "iPhone") or
        std.mem.startsWith(u8, soc, "iPad");
}

/// This Mac's own kind of probe: one that samples the Mac
/// (`proto.source_darwin`), or an older one whose frames are placeholders.
pub fn isMacProbe(hello: *const proto.Hello) bool {
    const source = proto.Hello.sourceSlice(&hello.source);
    return std.mem.eql(u8, source, proto.source_darwin) or std.mem.eql(u8, source, "synthetic");
}

/// A Mac probe that samples its Mac: per-cluster load in CPU slots 0 and 1,
/// memory, and the thermal state; no clocks, temperatures or power.
pub fn isSampledMac(hello: *const proto.Hello) bool {
    return std.mem.eql(u8, proto.Hello.sourceSlice(&hello.source), proto.source_darwin);
}

test "a Mac probe is told by its source, sampled or not" {
    var sampled = proto.Hello{};
    @memcpy(sampled.source[0..proto.source_darwin.len], proto.source_darwin);
    try std.testing.expect(isMacProbe(&sampled) and isSampledMac(&sampled));
    var placeholder = proto.Hello{};
    @memcpy(placeholder.source[0.."synthetic".len], "synthetic");
    try std.testing.expect(isMacProbe(&placeholder) and !isSampledMac(&placeholder));
    var phone = proto.Hello{};
    @memcpy(phone.source[0.."linux sysfs".len], "linux sysfs");
    try std.testing.expect(!isMacProbe(&phone) and !isSampledMac(&phone));
}

pub const ProbePlatform = enum { android, linux, darwin, unknown };

/// The operating system behind a probe: `Hello.platform` when the probe
/// reports it, else what its telemetry source implied before the field
/// existed — "linux sysfs" was always an Android phone then. Telemetry alone
/// cannot tell a phone from a Raspberry Pi, and the two need different
/// remote paths.
pub fn probePlatform(hello: *const proto.Hello) ProbePlatform {
    return switch (hello.platform) {
        proto.platform_android => .android,
        proto.platform_linux => .linux,
        proto.platform_darwin => .darwin,
        else => if (std.mem.eql(u8, proto.Hello.sourceSlice(&hello.source), "linux sysfs"))
            .android
        else
            .unknown,
    };
}

test "probe platform comes from Hello.platform, else the legacy source inference" {
    var hello = proto.Hello{};
    @memcpy(hello.source[0.."linux sysfs".len], "linux sysfs");
    try std.testing.expectEqual(ProbePlatform.android, probePlatform(&hello));
    hello.platform = proto.platform_linux;
    try std.testing.expectEqual(ProbePlatform.linux, probePlatform(&hello));
    hello.platform = proto.platform_android;
    try std.testing.expectEqual(ProbePlatform.android, probePlatform(&hello));
    var mac = proto.Hello{};
    @memcpy(mac.source[0.."synthetic".len], "synthetic");
    try std.testing.expectEqual(ProbePlatform.unknown, probePlatform(&mac));
    mac.platform = proto.platform_darwin;
    try std.testing.expectEqual(ProbePlatform.darwin, probePlatform(&mac));
}

// --- connecting ---------------------------------------------------

/// Cap on the time spent in a single connect attempt once its address is
/// known. Looking a host name up has a limit of its own: see
/// `connectWithin`. Picked short so
/// a peer at a network-unreachable address (`--probe pixel:tcp:
/// 192.0.2.50:7779` after the wifi drops) doesn't stall the render
/// loop on the OS-level TCP SYN timeout (20–75 s on Linux/macOS).
/// Backoff handles retry pacing — each attempt just needs to fail fast.
const connect_timeout_ms: i32 = 250;

/// `host` is part of the endpoint that was parsed; null is this machine.
pub const TcpEndpoint = struct {
    host: ?[]const u8,
    port: u16,
};

pub fn parseTcpEndpoint(endpoint: []const u8) !TcpEndpoint {
    std.debug.assert(std.mem.startsWith(u8, endpoint, "tcp:"));
    const spec = endpoint[4..];
    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
        const host = spec[0..colon];
        const port_text = spec[colon + 1 ..];
        if (host.len == 0 or port_text.len == 0) return error.InvalidCharacter;
        return .{
            .host = host,
            .port = try std.fmt.parseInt(u16, port_text, 10),
        };
    }
    return .{
        .host = null,
        .port = try std.fmt.parseInt(u16, spec, 10),
    };
}

/// Connect to the probe, for a caller that has nothing to draw meanwhile: a
/// host name is given `host_lookup.patience_ms` to be found.
pub fn connectEndpoint(endpoint: []const u8) !net.fd_t {
    var lookup: host_lookup.Lookup = .{};
    defer lookup.deinit();
    return connectWithin(endpoint, &lookup, host_lookup.patience_ms);
}

/// Connect to the probe with a latency bounded by `connect_timeout_ms`, plus
/// `lookup_wait_ms` when the endpoint has a host name to look up. After
/// `LookupUnanswered`, a call with the same `lookup` goes on with it. The
/// socket is created `SOCK_NONBLOCK` so `connect()` returns immediately with
/// `EINPROGRESS`; we then poll() up to `connect_timeout_ms` for
/// POLL.OUT and check SO_ERROR to confirm the connect actually
/// succeeded vs. the peer rejecting after the SYN. The returned fd
/// stays non-blocking — the rest of the bench polls before every read,
/// so blocking semantics aren't required.
fn connectWithin(endpoint: []const u8, lookup: *host_lookup.Lookup, lookup_wait_ms: u32) !net.fd_t {
    if (ssh_transport.isSsh(endpoint)) return ssh_transport.connect(endpoint);
    if (std.mem.startsWith(u8, endpoint, "tcp:")) {
        const tcp = try parseTcpEndpoint(endpoint);
        const addr = if (tcp.host) |host|
            try lookup.address(host, tcp.port, lookup_wait_ms)
        else
            net.Address.initIp4(.{ 127, 0, 0, 1 }, tcp.port);
        const sock = try net.socket(
            std.posix.AF.INET,
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
            0,
        );
        errdefer net.close(sock);
        try connectWithTimeout(sock, addr.ptr(), addr.len());
        return sock;
    }

    const addr = try net.Address.initUnix(endpoint);
    const sock = try net.socket(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK,
        0,
    );
    errdefer net.close(sock);
    try connectWithTimeout(sock, addr.ptr(), addr.len());
    return sock;
}

fn connectWithTimeout(
    sock: net.fd_t,
    addr: *const std.posix.sockaddr,
    addr_len: std.posix.socklen_t,
) !void {
    // On a non-blocking socket, connect() either succeeds immediately
    // (e.g. a unix socket whose listener is local + accepting) or
    // returns WouldBlock to indicate "in progress, poll for OUT".
    net.connect(sock, addr, addr_len) catch |e| switch (e) {
        error.WouldBlock => {},
        else => return e,
    };

    var pfd = [_]std.posix.pollfd{.{
        .fd = sock,
        .events = std.posix.POLL.OUT,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, connect_timeout_ms) catch return error.ConnectionRefused;
    if (ready == 0) return error.ConnectionRefused; // poll timeout

    // Non-blocking connect leaves the actual error in SO_ERROR — a
    // ready POLL.OUT alone doesn't mean success. Read it and bail if
    // the kernel set ECONNREFUSED / ETIMEDOUT / EHOSTUNREACH /
    // ENETUNREACH there.
    var so_err: i32 = 0;
    var so_buf: [@sizeOf(i32)]u8 = undefined;
    try net.getsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.ERROR, &so_buf);
    @memcpy(std.mem.asBytes(&so_err), &so_buf);
    if (so_err != 0) return error.ConnectionRefused;
}

/// Connect to the probe and read its on-connect Hello frame, at startup
/// and at every reconnect: the user can swap phones mid-session, and the
/// title bar names the current device. A Hello that cannot be used is a
/// different error from a failed connect, though the dashboard retries
/// after either. For a caller that can wait, as `connectEndpoint` is.
pub fn connectAndReadHello(
    endpoint: []const u8,
    hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
) !std.posix.fd_t {
    var lookup: host_lookup.Lookup = .{};
    defer lookup.deinit();
    return connectAndReadHelloWithin(endpoint, hello_buf, &lookup, host_lookup.patience_ms);
}

/// `connectAndReadHello` with a lookup that outlasts the call, and that it
/// waits `lookup_wait_ms` for: 0 to connect a lost probe again while there are
/// frames to draw, and to ask once more after `LookupUnanswered`.
pub fn connectAndReadHelloWithin(
    endpoint: []const u8,
    hello_buf: *align(@alignOf(proto.Hello)) [@sizeOf(proto.Hello)]u8,
    lookup: *host_lookup.Lookup,
    lookup_wait_ms: u32,
) !std.posix.fd_t {
    const sock = try connectWithin(endpoint, lookup, lookup_wait_ms);
    errdefer net.close(sock);

    // One deadline for the whole Hello, not for its first byte: TCP can
    // split its 128 B, and the render loop waits for all of them.
    const budget_ns: i128 = if (ssh_transport.isSsh(endpoint))
        ssh_transport.hello_timeout_ns
    else
        1 * std.time.ns_per_s;
    const deadline_ns = time_compat.nanoTimestamp() + budget_ns;
    var got: usize = 0;
    while (got < hello_buf.len) {
        const remaining_ns = deadline_ns - time_compat.nanoTimestamp();
        if (remaining_ns <= 0) return error.HelloTimeout;
        const remaining_ms: i32 = @intCast(@min(@divTrunc(remaining_ns, std.time.ns_per_ms), std.math.maxInt(i32)));
        var pfd = [_]std.posix.pollfd{.{
            .fd = sock,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, remaining_ms) catch return error.HelloTimeout;
        if (ready == 0) return error.HelloTimeout;
        const n = std.posix.read(sock, hello_buf[got..]) catch |e| switch (e) {
            error.WouldBlock => continue,
            else => return e,
        };
        if (n == 0) return error.HelloEof;
        got += n;
    }

    const hello: *const proto.Hello = @ptrCast(@alignCast(hello_buf));
    if (hello.magic != proto.hello_magic) return error.BadHelloMagic;
    if (hello.version != 1) return error.HelloVersionMismatch;
    // Over SSH, nothing else would tell a probe that this bench is gone, so
    // a probe that ends quiet sessions hears from it while this one lasts.
    if (ssh_transport.isSsh(endpoint) and hello.capabilities & proto.capability_heartbeat != 0) {
        ssh_transport.armHeartbeat(sock, ssh_transport.heartbeat_idle_ms);
    }
    return sock;
}

/// Whether the session at `endpoint`, last heard from at `last_heard_ns`,
/// has been quiet long enough to call it lost. Only SSH sessions are
/// judged: their telemetry never pauses, and ssh's own keep-alives take
/// most of a minute to give up on a dead network. A local socket breaks
/// loudly instead.
pub fn silentTooLong(endpoint: []const u8, last_heard_ns: i128, now_ns: i128) bool {
    return ssh_transport.isSsh(endpoint) and now_ns - last_heard_ns > ssh_transport.silence_ns;
}

test "only an SSH session is judged lost by its silence" {
    const quiet = ssh_transport.silence_ns + 1;
    try std.testing.expect(silentTooLong("ssh:pi:/srv/zzz", 0, quiet));
    try std.testing.expect(!silentTooLong("ssh:pi:/srv/zzz", 0, ssh_transport.silence_ns));
    try std.testing.expect(!silentTooLong("tcp:7779", 0, quiet));
}

/// One connect + Hello round-trip, then hang up. Discovery and
/// bootstrap use this as "is something speaking our protocol there
/// right now?" — a plain TCP accept is not enough, since any stray
/// listener on the port would pass it.
pub fn probeHealthy(endpoint: []const u8) bool {
    return probeHello(endpoint) != null;
}

pub fn probeHello(endpoint: []const u8) ?proto.Hello {
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const fd = connectAndReadHello(endpoint, &hello_buf) catch return null;
    net.close(fd);
    return @as(*const proto.Hello, @ptrCast(@alignCast(&hello_buf))).*;
}

// --- sending ------------------------------------------------------

/// Runs on the main event-loop thread, so any wait blocks the TUI (no
/// rendering, no keypresses, no peer updates). WouldBlock means the
/// kernel send buffer is full — for a healthy probe that's a transient
/// blip and the next attempt would succeed, but a hung probe (e.g.
/// SIGSTOP'd while debugging) keeps the buffer full indefinitely and
/// would freeze the bench. Treat it as a lost peer instead; the next
/// read on this fd surfaces the disconnect and reconnect takes over.
fn writeWireBytes(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = net.write(fd, bytes[written..]) catch |e| switch (e) {
            error.WouldBlock,
            error.BrokenPipe,
            error.ConnectionResetByPeer,
            => return error.ProbeGone,
            else => return e,
        };
        if (n == 0) return error.ProbeGone;
        written += n;
    }
}

pub fn requestHardwareInfo(fd: std.posix.fd_t) !void {
    const req = proto.HardwareInfoRequest{};
    const bytes: *const [@sizeOf(proto.HardwareInfoRequest)]u8 = @ptrCast(&req);
    try writeWireBytes(fd, bytes);
}

/// Send a single RunRequest frame to a probe socket. Used on `r` to
/// ask each connected probe with has_engine=1 to spawn its configured
/// engine and start streaming EngineReport frames back over the same
/// socket.
///
/// `want_text` opts this bench into TokenText frames. The probe sends
/// these frames only when requested, so the receiver can parse them.
pub fn sendRunRequest(fd: std.posix.fd_t, want_text: bool) !void {
    const req = proto.RunRequest{
        .flags = if (want_text) proto.run_flag_want_text else 0,
    };
    const bytes: *const [@sizeOf(proto.RunRequest)]u8 = @ptrCast(&req);
    try writeWireBytes(fd, bytes);
}

pub fn sendRunSpec(fd: std.posix.fd_t, values: proto.RunSpec.Values) !void {
    var buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const frame = try proto.RunSpec.encode(&buf, values);
    try writeWireBytes(fd, frame);
}

test "extractFrame accepts telemetry without HardwareInfo" {
    const telemetry = proto.sentinelFrame(123);

    var read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = undefined;
    const bytes: *const [@sizeOf(proto.TelemetryFrame)]u8 = @ptrCast(&telemetry);
    @memcpy(read_buf[0..bytes.len], bytes);

    var read_pos: usize = bytes.len;
    const out = extractFrame(&read_buf, &read_pos);
    switch (out) {
        .telemetry => |got| {
            try std.testing.expectEqual(@as(usize, 0), read_pos);
            try std.testing.expectEqual(@as(u64, 123), got.ts_ns);
        },
        else => return error.ExpectedTelemetryFrame,
    }
}

test "extractFrame accepts an updated Hello between telemetry frames" {
    const hello = proto.Hello{ .has_engine = 1 };
    var read_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    const bytes: *const [@sizeOf(proto.Hello)]u8 = @ptrCast(&hello);
    @memcpy(read_buf[0..bytes.len], bytes);
    var read_pos: usize = bytes.len;
    switch (extractFrame(&read_buf, &read_pos)) {
        .hello => |got| {
            try std.testing.expectEqual(proto.protocol_version, got.proto_version);
            try std.testing.expectEqual(@as(usize, 0), read_pos);
        },
        else => return error.ExpectedHello,
    }
}

test "extractFrame accepts HardwareInfo frames" {
    var hw = proto.HardwareInfo{};
    const machine = "iPhone15,2";
    @memcpy(hw.machine[0..machine.len], machine);

    var read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = undefined;
    const bytes: *const [@sizeOf(proto.HardwareInfo)]u8 = @ptrCast(&hw);
    @memcpy(read_buf[0..bytes.len], bytes);

    var read_pos: usize = bytes.len;
    const out = extractFrame(&read_buf, &read_pos);
    switch (out) {
        .hardware_info => |got| {
            try std.testing.expectEqual(@as(usize, 0), read_pos);
            try std.testing.expectEqualStrings(machine, proto.HardwareInfo.machineSlice(&got.machine));
        },
        else => return error.ExpectedHardwareInfoFrame,
    }
}

test "parseTcpEndpoint supports loopback ports and host ports" {
    const loopback = try parseTcpEndpoint("tcp:7779");
    try std.testing.expect(loopback.host == null);
    try std.testing.expectEqual(@as(u16, 7779), loopback.port);

    const remote = try parseTcpEndpoint("tcp:iphone.coredevice.local:7779");
    try std.testing.expectEqualStrings("iphone.coredevice.local", remote.host.?);
    try std.testing.expectEqual(@as(u16, 7779), remote.port);
}

test "extractFrame lifts a text chunk out and keeps the next frame aligned" {
    var read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = @splat(0);
    const body = "A bonsai"; // 8 bytes of text, then a report behind it

    const hdr = proto.TokenText{
        .flags = proto.TokenText.flag_final,
        .seq = 3,
        .byte_len = body.len,
    };
    const hdr_bytes: *const [@sizeOf(proto.TokenText)]u8 = @ptrCast(&hdr);
    @memcpy(read_buf[0..hdr_bytes.len], hdr_bytes);
    @memcpy(read_buf[hdr_bytes.len..][0..body.len], body);

    const span = proto.TokenText.header_bytes + proto.TokenText.payloadSpan(body.len);
    const rep = proto.EngineReport{ .ts_ns = 42, .token_index = 1, .tokens_total = 2, .decode_tok_s = 3, .prefill_tok_s = 0 };
    const rep_bytes: *const [@sizeOf(proto.EngineReport)]u8 = @ptrCast(&rep);
    @memcpy(read_buf[span..][0..rep_bytes.len], rep_bytes);

    var read_pos: usize = span + rep_bytes.len;
    switch (extractFrame(&read_buf, &read_pos)) {
        .token_text => |got| {
            try std.testing.expectEqualStrings(body, got.slice());
            try std.testing.expectEqual(@as(u32, 3), got.seq);
            try std.testing.expect(got.final);
        },
        else => return error.ExpectedTokenText,
    }

    // The report behind it must still parse — a text frame that left
    // the buffer off a frame boundary would corrupt everything after
    // it rather than just itself.
    switch (extractFrame(&read_buf, &read_pos)) {
        .engine_report => |got| try std.testing.expectEqual(@as(u64, 42), got.ts_ns),
        else => return error.ExpectedEngineReport,
    }
    try std.testing.expectEqual(@as(usize, 0), read_pos);
}

test "a text frame split across reads yields nothing until it is whole" {
    var read_buf: [proto.max_frame_bytes]u8 align(@alignOf(proto.TelemetryFrame)) = @splat(0);
    const body = "half";
    const hdr = proto.TokenText{ .seq = 0, .byte_len = body.len };
    const hdr_bytes: *const [@sizeOf(proto.TokenText)]u8 = @ptrCast(&hdr);
    @memcpy(read_buf[0..hdr_bytes.len], hdr_bytes);
    @memcpy(read_buf[hdr_bytes.len..][0..body.len], body);

    // Header not yet complete: the length field has not arrived, so
    // the frame's size is not even knowable.
    var read_pos: usize = 6;
    try std.testing.expectEqual(Frame.none, extractFrame(&read_buf, &read_pos));

    // Header complete, payload short.
    read_pos = proto.TokenText.header_bytes + 2;
    try std.testing.expectEqual(Frame.none, extractFrame(&read_buf, &read_pos));

    read_pos = proto.TokenText.header_bytes + proto.TokenText.payloadSpan(body.len);
    switch (extractFrame(&read_buf, &read_pos)) {
        .token_text => |got| try std.testing.expectEqualStrings(body, got.slice()),
        else => return error.ExpectedTokenText,
    }
}

test "extractFrame reads a stream of known bytes" {
    const report = "Rzzz" ++ "\x01\x00" ++ "\x01" ++ "\x00" ++
        "\x2a\x00\x00\x00\x00\x00\x00\x00" ++
        "\x03\x00\x00\x00" ++ "\x20\x00\x00\x00" ++
        "\x00\x00\x20\x41" ++ "\x00\x00\xc8\x42" ++ "\x00" ** 32;
    // Three bytes of text, padded to eight so the next frame stays aligned.
    const text = "Tzzz" ++ "\x01\x00" ++ "\x01\x00" ++
        "\x07\x00\x00\x00" ++ "\x03\x00\x00\x00" ++ "yes" ++ "\x00" ** 5;
    const hello = "Hzzz" ++ "\x01\x00" ++ "\x00\x00" ++
        "Test Board" ++ "\x00" ** 22 ++ "Test SoC" ++ "\x00" ** 24 ++ "linux sysfs" ++ "\x00" ** 5 ++
        "\x01" ++ "Demo-1B" ++ "\x00" ** 25 ++ "\x03" ++ "\x04\x04" ++ "\x01" ++ "\x02" ++ "\x00\x00";
    const stream = report ++ text ++ hello;

    var read_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
    @memcpy(read_buf[0..stream.len], stream);
    var read_pos: usize = stream.len;

    const got_report = extractFrame(&read_buf, &read_pos).engine_report;
    try std.testing.expectEqual(1, got_report.phase);
    try std.testing.expectEqual(42, got_report.ts_ns);
    try std.testing.expectEqual(3, got_report.token_index);
    try std.testing.expectEqual(32, got_report.tokens_total);
    try std.testing.expectEqual(10, got_report.decode_tok_s);
    try std.testing.expectEqual(100, got_report.prefill_tok_s);

    const got_text = extractFrame(&read_buf, &read_pos).token_text;
    try std.testing.expectEqual(7, got_text.seq);
    try std.testing.expect(got_text.final);
    try std.testing.expectEqualStrings("yes", got_text.slice());

    const got_hello = extractFrame(&read_buf, &read_pos).hello;
    try std.testing.expectEqualStrings("Test Board", proto.Hello.nameSlice(&got_hello.device_name));
    try std.testing.expectEqualStrings("Demo-1B", proto.Hello.nameSlice(&got_hello.model_name));
    try std.testing.expectEqual(3, got_hello.proto_version);
    try std.testing.expectEqual(proto.capability_exec, got_hello.capabilities);
    try std.testing.expectEqual(ProbePlatform.linux, probePlatform(&got_hello));

    try std.testing.expectEqual(Frame.none, extractFrame(&read_buf, &read_pos));
    try std.testing.expectEqual(0, read_pos);
}

test "extractFrame treats a version it does not know as a desync" {
    const text: proto.TokenText = .{ .byte_len = 0 };
    const frames = [_][]const u8{
        std.mem.asBytes(&proto.Hello{}),
        std.mem.asBytes(&proto.sentinelFrame(1)),
        std.mem.asBytes(&proto.HardwareInfo{}),
        std.mem.asBytes(&proto.EngineReport{ .ts_ns = 1, .token_index = 0, .tokens_total = 0, .decode_tok_s = 0, .prefill_tok_s = 0 }),
        std.mem.asBytes(&text),
    };
    for (frames) |bytes| {
        for ([_]u16{ 0, 1, 2, std.math.maxInt(u16) }) |version| {
            var read_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
            @memcpy(read_buf[0..bytes.len], bytes);
            std.mem.writeInt(u16, read_buf[4..6], version, .little);
            var read_pos: usize = bytes.len;
            const frame = extractFrame(&read_buf, &read_pos);
            try std.testing.expectEqual(version != 1, frame == .desync);
        }
    }
}

test "extractFrame treats an engine phase outside the protocol as a desync" {
    for ([_]u8{ 0, 1, 2, 3, 255 }) |phase| {
        const report: proto.EngineReport = .{ .phase = phase, .ts_ns = 1, .token_index = 1, .tokens_total = 32, .decode_tok_s = 9, .prefill_tok_s = 0 };
        var read_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
        @memcpy(read_buf[0..@sizeOf(proto.EngineReport)], std.mem.asBytes(&report));
        var read_pos: usize = @sizeOf(proto.EngineReport);
        try std.testing.expectEqual(phase > 2, extractFrame(&read_buf, &read_pos) == .desync);
    }
}

/// Both ends of a local stream socket: what the bench writes to `bench` is
/// read back from `probe`.
const SocketPair = struct {
    bench: net.fd_t,
    probe: net.fd_t,

    fn init() !SocketPair {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds) != 0) return error.SocketPairFailed;
        return .{ .bench = fds[0], .probe = fds[1] };
    }

    fn deinit(self: SocketPair) void {
        net.close(self.bench);
        net.close(self.probe);
    }

    fn expectSent(self: SocketPair, expected: []const u8) !void {
        var buf: [256]u8 = undefined;
        try std.testing.expectEqualSlices(u8, expected, buf[0..try std.posix.read(self.probe, &buf)]);
    }
};

test "the bench's requests go out as known bytes" {
    const pair = try SocketPair.init();
    defer pair.deinit();

    try requestHardwareInfo(pair.bench);
    try pair.expectSent("Jzzz" ++ "\x01\x00" ++ "\x00" ** 26);
    try sendRunRequest(pair.bench, false);
    try pair.expectSent("Qzzz" ++ "\x01\x00" ++ "\x00" ** 26);
    try sendRunRequest(pair.bench, true);
    try pair.expectSent("Qzzz" ++ "\x01\x00" ++ "\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x00" ** 20);
    try sendRunSpec(pair.bench, .{ .model = "m.gguf", .threads = 6, .n_prompt = 512, .n_generate = 128, .kernel = 1, .run_now = true });
    try pair.expectSent("Szzz" ++ "\x01\x00" ++ "\x01\x00" ++
        "\x06\x00\x00\x00" ++ "\x06\x00\x00\x00" ++ "\x00\x02\x00\x00" ++ "\x80\x00\x00\x00" ++
        "\x06\x00" ++ "\x00\x00" ++ "\x01" ++ "\x00" ** 3 ++ "m.gguf" ++ "\x00" ** 2);
}

test "a command connects to a probe by a name macOS knows" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    var probe: @import("stand_in.zig").Probe = try .init();
    defer probe.deinit();
    var endpoint_buf: [32]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&endpoint_buf, "tcp:localhost:{d}", .{try probe.listenOnTcp()});
    net.close(try connectEndpoint(endpoint));
    const hello: proto.Hello = .{};
    probe.greeting = std.mem.asBytes(&hello);
    // It takes the connection above first, which has ended.
    probe.serve();
    const serving = try std.Thread.spawn(.{}, @TypeOf(probe).serve, .{&probe});
    defer serving.join();
    try std.testing.expect(probeHello(endpoint) != null);
}
