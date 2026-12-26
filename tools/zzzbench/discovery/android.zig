//! `--auto-android`: discover attached devices via `adb devices`, set
//! up one `adb forward` per device, and hand back a primary endpoint
//! plus filled-in peers.
//!
//! Replaces the multi-terminal `adb -s SERIAL forward …` + `--probe
//! LABEL:ENDPOINT` ritual.

const std = @import("std");
const tui = @import("tuiz");

const device = @import("device.zig");
const Peer = @import("../peer.zig").Peer;
const process = @import("../process.zig");
const remote_digest = @import("../remote_digest.zig");
const stand_in = @import("../stand_in.zig");

const StandIn = stand_in.StandIn;
const TimeoutReport = stand_in.TimeoutReport;

/// On-device port the probe is expected to listen on. Matches
/// zzzprobe's default. A per-device override would be a flag if
/// anyone needed one; auto-discovery assumes the probe was started
/// here.
pub const device_port: u16 = 7779;

pub const Setup = struct {
    primary_endpoint: []const u8,
    peer_count: usize,
};

/// How adb is run. Tests shorten the limits, and put a stand-in for adb on a
/// `PATH` of their own.
pub const Adb = struct {
    /// For one question to adb or a device, or one small step there.
    query_ms: u32 = process.query_timeout_ms,
    /// For the SHA-256 of a file on the device, which reports nothing until
    /// it is done.
    hash_ms: u32 = remote_digest.timeout_ms,
    /// For an upload to make no progress.
    upload_idle_ms: u32 = process.transfer_idle_ms,
    /// Between two looks at how much of an upload has arrived.
    upload_look_ms: u32 = 250,
    environ_map: ?*const std.process.Environ.Map = null,
    on_timeout: ?process.OnTimeout = process.reportTimeout,
};

/// One adb command to its exit; the caller frees the output. `AdbTimeout`,
/// which `adb.on_timeout` is told of first, says the device or adb itself has stopped answering, which
/// is not the device saying no.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
    argv: []const []const u8,
    timeout_ms: u32,
    stdout_limit: usize,
) !process.Output {
    return process.run(gpa, io, argv, .{
        .timeout_ms = timeout_ms,
        .stdout_limit = stdout_limit,
        .environ_map = adb.environ_map,
    }) catch |err| switch (err) {
        error.ProgramMissing => error.AdbMissing,
        error.Timeout => {
            if (adb.on_timeout) |report| report(argv, timeout_ms);
            return error.AdbTimeout;
        },
        else => |e| e,
    };
}

/// `adb devices` as `argv` asks for it. A list that did not come is a failure
/// of adb, never an empty list.
fn listDevices(gpa: std.mem.Allocator, io: std.Io, adb: Adb, argv: []const []const u8) !process.Output {
    return run(gpa, io, adb, argv, adb.query_ms, 64 * 1024) catch |err| switch (err) {
        error.AdbTimeout, error.StreamTooLong => error.AdbDevicesFailed,
        else => |e| e,
    };
}

/// One line of `adb devices`. Kept whole (including unusable states)
/// so the parser stays pure and `discover` owns the reporting.
const Entry = struct {
    serial: []const u8,
    state: []const u8,
    model: []const u8 = "",

    fn usable(self: Entry) bool {
        return std.mem.eql(u8, self.state, "device");
    }
};

/// Inventory-only Android discovery. Unlike `discover`, this does not
/// create forwards: selection must remain side-effect free.
pub fn scan(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
) ![]device.Candidate {
    return scanWith(gpa, arena, io, .{});
}

fn scanWith(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
) ![]device.Candidate {
    const result = try listDevices(gpa, io, adb, &.{ "adb", "devices", "-l" });
    defer result.deinit(gpa);
    if (!result.succeeded()) return error.AdbDevicesFailed;

    const entries = try parseEntries(gpa, result.stdout);
    defer gpa.free(entries);
    var candidates: std.ArrayListUnmanaged(device.Candidate) = .empty;
    defer candidates.deinit(gpa);
    try appendCandidates(gpa, arena, io, adb, entries, &candidates);
    return try arena.dupe(device.Candidate, candidates.items);
}

fn appendCandidates(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
    entries: []const Entry,
    candidates: *std.ArrayListUnmanaged(device.Candidate),
) !void {
    for (entries) |entry| {
        var serial_buf: [128]u8 = undefined;
        var model_buf: [128]u8 = undefined;
        var state_buf: [32]u8 = undefined;
        const safe_serial = tui.sanitize.into(&serial_buf, entry.serial);
        const safe_model = tui.sanitize.into(&model_buf, if (entry.model.len > 0) entry.model else entry.serial);
        const safe_state = tui.sanitize.into(&state_buf, entry.state);
        const soc = if (entry.usable())
            getProp(gpa, arena, io, adb, entry.serial, "ro.soc.model") catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => "",
            }
        else
            "";
        try candidates.append(gpa, .{
            .platform = .android,
            .id = try arena.dupe(u8, safe_serial),
            .name = try arena.dupe(u8, safe_model),
            .soc = soc,
            .transport = if (std.mem.indexOfScalar(u8, entry.serial, ':') != null) "adb-wifi" else "adb-usb",
            .transport_state = try arena.dupe(u8, safe_state),
            .selectable = entry.usable(),
            .probe_state = if (entry.usable()) try probeState(gpa, io, adb, entry.serial) else .unknown,
        });
    }
}

fn getProp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
    serial: []const u8,
    key: []const u8,
) ![]const u8 {
    const result = try run(gpa, io, adb, &.{ "adb", "-s", serial, "shell", "getprop", key }, adb.query_ms, 1024);
    defer result.deinit(gpa);
    if (!result.succeeded()) return error.GetpropFailed;
    const value = std.mem.trim(u8, result.stdout, " \t\r\n");
    var safe_buf: [128]u8 = undefined;
    return try arena.dupe(u8, tui.sanitize.into(&safe_buf, value));
}

fn probeState(gpa: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8) error{ OutOfMemory, Canceled }!device.ProbeState {
    const argv = [_][]const u8{ "adb", "-s", serial, "shell", "pidof", "zzzprobe" };
    const result = run(gpa, io, adb, &argv, adb.query_ms, 1024) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return .unknown,
    };
    defer result.deinit(gpa);
    if (result.term != .exited) return .unknown;
    return if (result.term.exited == 0 and std.mem.trim(u8, result.stdout, " \t\r\n").len > 0) .live else .missing;
}

/// Shell out to adb, discover devices, set up `adb forward tcp:0
/// tcp:7779` per device (the kernel picks the host port). The first
/// device becomes primary; the rest fill `peer_buf` in discovery
/// order, up to the buffer's cap.
///
/// `gpa` is for transient work (the adb output, the parsed device
/// list) and is freed before return. The returned endpoint strings and
/// peer labels live for the whole program, so they come from `arena`
/// (process lifetime) — allocating them from `gpa` would have the
/// debug allocator flag them as leaks on quit.
pub fn discover(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    peer_buf: []Peer,
) !Setup {
    const adb: Adb = .{};
    const devices_res = listDevices(gpa, io, adb, &.{ "adb", "devices" }) catch |err| {
        if (err == error.AdbMissing) std.debug.print("zzzbench: --auto-android requires `adb` on PATH\n", .{});
        return err;
    };
    defer devices_res.deinit(gpa);
    if (!devices_res.succeeded()) {
        std.debug.print("zzzbench: `adb devices` failed (stderr: {s})\n", .{devices_res.stderr});
        return error.AdbDevicesFailed;
    }

    const entries = try parseEntries(gpa, devices_res.stdout);
    defer gpa.free(entries);

    var usable: std.ArrayListUnmanaged(Entry) = .empty;
    defer usable.deinit(gpa);
    for (entries) |entry| {
        if (entry.usable()) {
            try usable.append(gpa, entry);
        } else {
            // Serials are device-supplied; stderr is a terminal.
            var serial_buf: [64]u8 = undefined;
            var state_buf: [32]u8 = undefined;
            std.debug.print("zzzbench:   skipping {s} (state={s})\n", .{
                tui.sanitize.into(&serial_buf, entry.serial),
                tui.sanitize.into(&state_buf, entry.state),
            });
        }
    }

    const discovered = usable.items;
    if (discovered.len == 0) {
        std.debug.print("zzzbench: --auto-android: no Android devices attached (try `adb devices` directly)\n", .{});
        return error.NoDevices;
    }

    const max_devices = peer_buf.len + 1; // primary + N peers
    const used = @min(discovered.len, max_devices);
    if (discovered.len > max_devices) {
        std.debug.print("zzzbench: --auto-android: {d} devices found, capping at {d} (bench's per-window peer limit)\n", .{ discovered.len, max_devices });
    }
    std.debug.print("zzzbench: discovered {d} device{s} via adb\n", .{ used, if (used == 1) @as([]const u8, "") else @as([]const u8, "s") });

    var primary_endpoint: []const u8 = "";
    var peers_used: usize = 0;
    for (discovered[0..used]) |dev| {
        var serial_buf: [64]u8 = undefined;
        const safe_serial = tui.sanitize.into(&serial_buf, dev.serial);
        const host_port = setupForward(gpa, io, adb, dev.serial) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| {
                std.debug.print("zzzbench:   skipping {s}: forward failed ({s})\n", .{ safe_serial, @errorName(e) });
                continue;
            },
        };
        const endpoint = try std.fmt.allocPrint(arena, "tcp:{d}", .{host_port});
        // Filtered at ingress: the label outlives this function and is
        // rendered into the dashboard on every frame.
        const label = try arena.dupe(u8, safe_serial[0..@min(safe_serial.len, 8)]);
        if (primary_endpoint.len == 0) {
            primary_endpoint = endpoint;
            std.debug.print("zzzbench:   primary  {s: <8}  → tcp:{d} → device:{d}\n", .{ label, host_port, device_port });
        } else if (peers_used < peer_buf.len) {
            peer_buf[peers_used] = .{ .label = label, .endpoint = endpoint };
            peers_used += 1;
            std.debug.print("zzzbench:   peer     {s: <8}  → tcp:{d} → device:{d}\n", .{ label, host_port, device_port });
        }
    }

    if (primary_endpoint.len == 0) {
        std.debug.print("zzzbench: --auto-android: all device forwards failed\n", .{});
        return error.NoDevices;
    }

    return .{ .primary_endpoint = primary_endpoint, .peer_count = peers_used };
}

/// Parse the textual output of `adb devices` into one entry per
/// listed device, whatever its state. Returned slices alias the input
/// buffer; the caller decides when to copy them out.
fn parseEntries(allocator: std.mem.Allocator, output: []const u8) ![]Entry {
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer entries.deinit(allocator);
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, "List of devices attached")) continue;
        // adb separates SERIAL from STATE with a tab or spaces.
        const serial_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse continue;
        const serial = trimmed[0..serial_end];
        const detail = std.mem.trim(u8, trimmed[serial_end..], " \t");
        if (detail.len == 0) continue;
        const state_end = std.mem.indexOfAny(u8, detail, " \t") orelse detail.len;
        const state = detail[0..state_end];
        const model = fieldValue(detail[state_end..], "model:") orelse "";
        if (serial.len == 0) continue;
        try entries.append(allocator, .{ .serial = serial, .state = state, .model = model });
    }
    return try entries.toOwnedSlice(allocator);
}

fn fieldValue(detail: []const u8, prefix: []const u8) ?[]const u8 {
    var fields = std.mem.tokenizeAny(u8, detail, " \t");
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, prefix) and field.len > prefix.len) return field[prefix.len..];
    }
    return null;
}

/// Run `adb -s SERIAL forward tcp:0 tcp:7779`; adb prints the
/// kernel-picked host port on stdout. Parse and return it.
pub fn setupForward(allocator: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8) !u16 {
    var device_port_buf: [16]u8 = undefined;
    const device_port_str = try std.fmt.bufPrint(&device_port_buf, "tcp:{d}", .{device_port});
    const res = try run(allocator, io, adb, &.{ "adb", "-s", serial, "forward", "tcp:0", device_port_str }, adb.query_ms, 1024);
    defer res.deinit(allocator);
    // adb's own output is echoed back to the user's terminal, so it
    // gets the same filtering as anything else off the device.
    var serial_buf: [64]u8 = undefined;
    const safe_serial = tui.sanitize.into(&serial_buf, serial);
    if (!res.succeeded()) {
        var err_buf: [512]u8 = undefined;
        std.debug.print("zzzbench:   adb forward failed for {s} (stderr: {s})\n", .{
            safe_serial,
            tui.sanitize.into(&err_buf, std.mem.trim(u8, res.stderr, " \n\r\t")),
        });
        return error.AdbForwardFailed;
    }
    const trimmed = std.mem.trim(u8, res.stdout, " \n\r\t");
    return std.fmt.parseInt(u16, trimmed, 10) catch {
        var out_buf: [128]u8 = undefined;
        std.debug.print("zzzbench:   adb forward returned unparseable port '{s}' for {s}\n", .{
            tui.sanitize.into(&out_buf, trimmed),
            safe_serial,
        });
        return error.AdbForwardUnparseable;
    };
}

/// Bytes in a file on the device.
pub fn fileSize(gpa: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8, path: []const u8) !u64 {
    const result = try run(gpa, io, adb, &.{ "adb", "-s", serial, "shell", "stat", "-c", "%s", path }, adb.query_ms, 1024);
    defer result.deinit(gpa);
    if (!result.succeeded()) return error.RemoteStatFailed;
    return std.fmt.parseInt(u64, std.mem.trim(u8, result.stdout, " \t\r\n"), 10);
}

/// SHA-256 of a file, computed on the device.
pub fn sha256(gpa: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8, path: []const u8) ![32]u8 {
    const result = try run(gpa, io, adb, &.{ "adb", "-s", serial, "shell", "sha256sum", path }, adb.hash_ms, 1024);
    defer result.deinit(gpa);
    if (!result.succeeded()) return error.RemoteHashFailed;
    const text = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (text.len < 64) return error.RemoteHashMalformed;
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, text[0..64]) catch return error.RemoteHashMalformed;
    return digest;
}

/// Told, at every look at an upload, how much of it the device has.
pub const UploadProgress = struct {
    context: *anyopaque,
    arrived: *const fn (context: *anyopaque, bytes: u64) void,
};

/// `adb push`, for as long as it makes progress: adb prints something, or the
/// file on the device grows. adb prints its own progress only to a terminal,
/// so here the file is what tells. `adb.upload_idle_ms` with neither ends it
/// with `error.UploadStalled`. A failure is reported here.
pub fn push(
    gpa: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
    serial: []const u8,
    local_path: []const u8,
    remote_path: []const u8,
    progress: ?UploadProgress,
) !void {
    var arriving: Arriving = .{ .gpa = gpa, .io = io, .adb = adb, .serial = serial, .path = remote_path, .progress = progress };
    var serial_buf: [64]u8 = undefined;
    const safe_serial = tui.sanitize.into(&serial_buf, serial);
    const result = process.run(gpa, io, &.{ "adb", "-s", serial, "push", local_path, remote_path }, .{
        .timeout_ms = null,
        .idle_ms = adb.upload_idle_ms,
        .watch = .{ .context = &arriving, .interval_ms = adb.upload_look_ms, .advanced = Arriving.look },
        // However much adb says over a long upload, its last words are the
        // ones that explain a failure.
        .stdout_limit = 4 * 1024,
        .stderr_limit = 4 * 1024,
        .overflow = .drop_oldest,
        .environ_map = adb.environ_map,
    }) catch |err| switch (err) {
        error.ProgramMissing => return error.AdbMissing,
        error.Stalled => {
            std.debug.print("zzzbench: {s}: the upload stalled; nothing arrived for {d} s\n", .{ safe_serial, adb.upload_idle_ms / std.time.ms_per_s });
            return error.UploadStalled;
        },
        else => |e| return e,
    };
    defer result.deinit(gpa);
    if (result.succeeded()) return;
    const said = std.mem.trim(u8, result.stderr, " \t\r\n");
    const last = if (std.mem.lastIndexOfScalar(u8, said, '\n')) |at| said[at + 1 ..] else said;
    var last_buf: [256]u8 = undefined;
    std.debug.print("zzzbench: {s}: upload failed: {s}\n", .{ safe_serial, tui.sanitize.into(&last_buf, last) });
    return error.AdbCommandFailed;
}

/// An upload as the device sees it: a file that grows.
const Arriving = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    adb: Adb,
    serial: []const u8,
    path: []const u8,
    progress: ?UploadProgress,
    size: u64 = 0,

    fn look(context: *anyopaque, left_ms: u32) error{ OutOfMemory, Canceled }!bool {
        const self: *Arriving = @ptrCast(@alignCast(context));
        // A look is no more than the upload has left, and what it runs into
        // is no news: the upload's own end says more.
        var adb = self.adb;
        adb.query_ms = @min(adb.query_ms, left_ms);
        adb.on_timeout = null;
        const size = fileSize(self.gpa, self.io, adb, self.serial, self.path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            // Not there yet, or no answer: the last size stands.
            else => self.size,
        };
        // Smaller than before is a file from an earlier upload making way.
        const grew = size > self.size;
        self.size = size;
        if (self.progress) |progress| progress.arrived(progress.context, size);
        return grew;
    }
};

test "parseEntries skips the header and blank lines, keeps every state" {
    const input =
        "List of devices attached\n" ++
        "TESTANDROID001\tdevice\n" ++
        "test0002\tdevice\n" ++
        "dead-beef-feed\tunauthorized\n" ++
        "offline-test\toffline\n" ++
        "192.0.2.42:5555\tdevice\n" ++
        "\n";
    const allocator = std.testing.allocator;
    const entries = try parseEntries(allocator, input);
    defer allocator.free(entries);

    try std.testing.expectEqual(@as(usize, 5), entries.len);
    var usable_count: usize = 0;
    for (entries) |e| {
        if (e.usable()) usable_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), usable_count);
    try std.testing.expectEqualStrings("TESTANDROID001", entries[0].serial);
    try std.testing.expect(!entries[2].usable());
    try std.testing.expectEqualStrings("unauthorized", entries[2].state);
    try std.testing.expectEqualStrings("192.0.2.42:5555", entries[4].serial);
}

test "parseEntries returns empty when no devices" {
    const input = "List of devices attached\n\n";
    const allocator = std.testing.allocator;
    const entries = try parseEntries(allocator, input);
    defer allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "parseEntries reads adb long-list model without corrupting state" {
    const input =
        "List of devices attached\n" ++
        "TESTANDROID001\tdevice product:shiba model:Pixel_8 device:shiba transport_id:4\n";
    const entries = try parseEntries(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);
    try std.testing.expect(entries[0].usable());
    try std.testing.expectEqualStrings("Pixel_8", entries[0].model);
}

test "parseEntries accepts space-separated adb long-list output" {
    const input =
        "List of devices attached\n" ++
        "TESTANDROID001         device usb:0-2 product:shiba model:Pixel_8 device:shiba transport_id:14\n" ++
        "test0002               device usb:1-1 product:PHONE01 model:PHONE01 device:TESTBOARD transport_id:13\n";
    const entries = try parseEntries(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("TESTANDROID001", entries[0].serial);
    try std.testing.expectEqualStrings("device", entries[0].state);
    try std.testing.expectEqualStrings("Pixel_8", entries[0].model);
    try std.testing.expectEqualStrings("test0002", entries[1].serial);
    try std.testing.expectEqualStrings("device", entries[1].state);
    try std.testing.expectEqualStrings("PHONE01", entries[1].model);
}

test "unauthorized and offline entries remain visible candidates" {
    const input =
        "List of devices attached\n" ++
        "locked-phone\tunauthorized model:Pixel_8\n" ++
        "sleeping-phone\toffline model:PHONE01\n";
    const entries = try parseEntries(std.testing.allocator, input);
    defer std.testing.allocator.free(entries);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var candidates: std.ArrayListUnmanaged(device.Candidate) = .empty;
    defer candidates.deinit(std.testing.allocator);
    try appendCandidates(std.testing.allocator, arena_state.allocator(), std.testing.io, .{}, entries, &candidates);

    try std.testing.expectEqual(@as(usize, 2), candidates.items.len);
    try std.testing.expectEqualStrings("unauthorized", candidates.items[0].transport_state);
    try std.testing.expect(!candidates.items[0].selectable);
    try std.testing.expectEqualStrings("offline", candidates.items[1].transport_state);
    try std.testing.expect(!candidates.items[1].selectable);
}

test "running out of memory is not a missing adb, nor a phone without a probe" {
    const failing_io = @import("../failing_io.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]Entry{.{ .serial = "test0001", .state = "device" }};
    var candidates: std.ArrayListUnmanaged(device.Candidate) = .empty;
    defer candidates.deinit(gpa);
    var peers: [1]Peer = undefined;
    inline for (.{ error.OutOfMemory, error.Canceled }) |failure| {
        const io = failing_io.spawn(failure);
        try std.testing.expectError(failure, scan(gpa, arena, io));
        try std.testing.expectError(failure, discover(gpa, arena, io, &peers));
        try std.testing.expectError(failure, probeState(gpa, io, .{}, "test0001"));
        try std.testing.expectError(failure, appendCandidates(gpa, arena, io, .{}, &entries, &candidates));
        // Only reading its SoC fails: the probe query after it finds no adb.
        try std.testing.expectError(failure, appendCandidates(gpa, arena, failing_io.spawnAfter(&.{}, failure), .{}, &entries, &candidates));
        // The phone is listed; forwarding its port fails.
        const listed = failing_io.spawnAfter(&.{"printf 'List of devices attached\\ntest0001\\tdevice\\n'"}, failure);
        try std.testing.expectError(failure, discover(gpa, arena, listed, &peers));
    }
    // Without adb the phone is still a phone, about which nothing is known.
    const no_adb = failing_io.spawn(error.FileNotFound);
    try std.testing.expectError(error.AdbMissing, scan(gpa, arena, no_adb));
    try appendCandidates(gpa, arena, no_adb, .{}, &entries, &candidates);
    try std.testing.expectEqual(device.ProbeState.unknown, candidates.items[0].probe_state);
    try std.testing.expectEqualStrings("", candidates.items[0].soc);
}

/// `tool` for adb, with time for an answer and none to spare for an upload
/// that stops.
fn standInAdb(tool: *const StandIn) Adb {
    return .{ .query_ms = 5000, .hash_ms = 5000, .upload_idle_ms = 100, .upload_look_ms = 10, .environ_map = &tool.environ, .on_timeout = TimeoutReport.keep };
}

test "a wedged adb is a failure of adb, not a desk without phones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: StandIn = try .init("adb",
        \\case "$STAND_IN_DOES" in
        \\  flood) while :; do echo 'test0001 device'; done ;;
        \\  fail) echo 'List of devices attached'; exit 1 ;;
        \\  *) echo 'List of devices attached'; exec sleep 30 ;;
        \\esac
    );
    defer tool.deinit();
    var adb = standInAdb(&tool);
    adb.query_ms = 100;
    const started = process.now();
    try std.testing.expectError(error.AdbDevicesFailed, scanWith(gpa, arena, io, adb));
    try std.testing.expect(process.now() - started < 2 * std.time.ns_per_s);
    // It fails like any other failed list, so what went wrong is said here.
    try std.testing.expectEqualStrings("zzzbench: `adb devices -l` did not answer within 0 s\n", TimeoutReport.take());
    adb.query_ms = 5000;
    for ([_][]const u8{ "flood", "fail" }) |does| {
        try tool.environ.put("STAND_IN_DOES", does);
        try std.testing.expectError(error.AdbDevicesFailed, scanWith(gpa, arena, io, adb));
    }
    try tool.expectNothingLeft();
    // With no adb at all it is adb that is missing.
    try tool.environ.put("PATH", "/nonexistent-zzzbench");
    try std.testing.expectError(error.AdbMissing, scanWith(gpa, arena, io, adb));
}

test "the server adb leaves running does not hold up the device list" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tool: StandIn = try .init("adb",
        \\case "$*" in
        \\  "devices -l") printf 'List of devices attached\ntest0001\tdevice model:EXAMPLE1\n'; sleep 5 & echo $! >"$STAND_IN/server" ;;
        \\  *getprop*) echo EX1000 ;;
        \\  *pidof*) echo 4830 ;;
        \\esac
    );
    defer tool.deinit();
    defer {
        var buf: [16]u8 = undefined;
        const server = std.mem.trim(u8, tool.read("server", &buf) catch "", "\n");
        if (std.fmt.parseInt(std.posix.pid_t, server, 10)) |pid| std.posix.kill(pid, .KILL) catch {} else |_| {}
    }
    const started = process.now();
    const found = try scanWith(gpa, arena_state.allocator(), std.testing.io, standInAdb(&tool));
    try std.testing.expect(process.now() - started < 4 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("test0001", found[0].id);
    try std.testing.expectEqualStrings("EX1000", found[0].soc);
    try std.testing.expectEqual(device.ProbeState.live, found[0].probe_state);
    try tool.expectNothingLeft();
}

test "a phone that stops answering stays listed, with nothing known about it" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tool: StandIn = try .init("adb", "exec sleep 30");
    defer tool.deinit();
    var adb = standInAdb(&tool);
    adb.query_ms = 50;
    var candidates: std.ArrayListUnmanaged(device.Candidate) = .empty;
    defer candidates.deinit(gpa);
    const entries = [_]Entry{.{ .serial = "test0001", .state = "device" }};
    try appendCandidates(gpa, arena_state.allocator(), std.testing.io, adb, &entries, &candidates);
    try std.testing.expectEqual(@as(usize, 1), candidates.items.len);
    try std.testing.expect(candidates.items[0].selectable);
    try std.testing.expectEqualStrings("", candidates.items[0].soc);
    try std.testing.expectEqual(device.ProbeState.unknown, candidates.items[0].probe_state);
    try std.testing.expectError(error.AdbTimeout, setupForward(gpa, std.testing.io, adb, "test0001"));
    // Hashing has a limit of its own.
    adb.query_ms = 5000;
    adb.hash_ms = 50;
    try std.testing.expectError(error.AdbTimeout, sha256(gpa, std.testing.io, adb, "test0001", "/data/example"));
    try std.testing.expectEqualStrings("zzzbench: `adb -s test0001 shell sha256sum /data/example` did not answer within 0 s\n", TimeoutReport.take());
    try tool.expectNothingLeft();
}

/// What an upload told its `UploadProgress`.
const Arrivals = struct {
    count: usize = 0,
    last: u64 = 0,

    fn sink(self: *Arrivals) UploadProgress {
        return .{ .context = self, .arrived = arrived };
    }

    fn arrived(context: *anyopaque, bytes: u64) void {
        const self: *Arrivals = @ptrCast(@alignCast(context));
        self.last = bytes;
        self.count += 1;
    }
};

test "an upload that stops arriving is ended, also when the phone stops answering" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Whatever arrived in the first moment is all that ever does.
    var tool: StandIn = try .init("adb",
        \\case "$*" in
        \\  *" stat "*wedged) exec sleep 30 ;;
        \\  *" stat "*absent) exit 1 ;;
        \\  *" stat "*) echo 4096 ;;
        \\  *) exec sleep 30 ;;
        \\esac
    );
    defer tool.deinit();
    for ([_][]const u8{ "/data/stopped", "/data/absent", "/data/wedged" }) |remote| {
        var arrivals: Arrivals = .{};
        const started = process.now();
        try std.testing.expectError(error.UploadStalled, push(gpa, io, standInAdb(&tool), "test0001", "/example", remote, arrivals.sink()));
        const elapsed = process.now() - started;
        try std.testing.expect(elapsed >= 100 * std.time.ns_per_ms and elapsed < 2 * std.time.ns_per_s);
        try std.testing.expect(arrivals.count > 0);
        try std.testing.expect(arrivals.last == 0 or std.mem.endsWith(u8, remote, "stopped"));
        // A look without an answer is not news to anyone.
        try std.testing.expectEqualStrings("", TimeoutReport.take());
    }
    try tool.expectNothingLeft();
}

test "a look at an upload has news only when more of it has arrived" {
    // A larger file from an earlier upload is there at first, and once the
    // phone does not say.
    var tool: StandIn = try .init("adb",
        \\echo >>"$STAND_IN/looks"; looks=0
        \\while read -r _; do looks=$((looks+1)); done <"$STAND_IN/looks"
        \\case $looks in
        \\  1) echo 1000 ;;
        \\  2 | 3) echo 2 ;;
        \\  5) exit 1 ;;
        \\  *) echo 3 ;;
        \\esac
    );
    defer tool.deinit();
    var arrivals: Arrivals = .{};
    var arriving: Arriving = .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .adb = standInAdb(&tool),
        .serial = "test0001",
        .path = "/data/example.upload",
        .progress = arrivals.sink(),
    };
    for ([_]bool{ true, false, false, true, false, false }, [_]u64{ 1000, 2, 2, 3, 3, 3 }) |news, size| {
        try std.testing.expectEqual(news, try Arriving.look(&arriving, 5000));
        try std.testing.expectEqual(size, arrivals.last);
    }
    try tool.expectNothingLeft();
}

test "what adb says over an upload neither blocks nor fails it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Past any pipe, on the stream nobody expects it on.
    var tool: StandIn = try .init("adb",
        \\i=0
        \\while [ $i -lt 40 ]; do printf '%08192d' 0 >&2; i=$((i+1)); done
        \\case "$*" in *refused) printf '\nadb: error: no space left\n' >&2; exit 1 ;; esac
    );
    defer tool.deinit();
    var adb = standInAdb(&tool);
    adb.upload_idle_ms = 5000;
    adb.upload_look_ms = 5000;
    try push(gpa, io, adb, "test0001", "/example", "/data/taken", null);
    try std.testing.expectError(error.AdbCommandFailed, push(gpa, io, adb, "test0001", "/example", "/data/refused", null));
    try tool.expectNothingLeft();
}
