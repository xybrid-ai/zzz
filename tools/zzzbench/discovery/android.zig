//! Android phones, over adb: which are attached, and the commands that
//! forward a port to one, copy a file there and check it.
//!
//! Text a device or adb supplied is filtered as it is read into a
//! `device.Candidate`, and again by `tty` when it is part of a message.

const std = @import("std");
const tui = @import("tuiz");

const device = @import("device.zig");
const process = @import("../process.zig");
const remote_digest = @import("../remote_digest.zig");
const stand_in = @import("../stand_in.zig");
const tty = @import("../tty.zig");

const StandIn = stand_in.StandIn;
const TimeoutReport = stand_in.TimeoutReport;

/// On-device port the probe is expected to listen on: zzzprobe's default,
/// and the one `bootstrap_android` starts it on.
const device_port: u16 = 7779;
/// The same, as adb takes and lists it.
const device_socket = std.fmt.comptimePrint("tcp:{d}", .{device_port});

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
/// which `adb.on_timeout` is told of first, says the device or adb itself has
/// stopped answering, which is not the device saying no.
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

/// What `adb devices -l` prints. A list that did not come is a failure of
/// adb, never an empty list.
fn listDevices(gpa: std.mem.Allocator, io: std.Io, adb: Adb) !process.Output {
    return run(gpa, io, adb, &.{ "adb", "devices", "-l" }, adb.query_ms, 64 * 1024) catch |err| switch (err) {
        error.AdbTimeout, error.StreamTooLong => error.AdbDevicesFailed,
        else => |e| e,
    };
}

/// One line of `adb devices`, whatever the state: a phone that cannot be
/// used yet is still listed, with the reason. Borrows adb's output.
const Entry = struct {
    serial: []const u8,
    state: []const u8,
    model: []const u8 = "",

    fn usable(self: Entry) bool {
        return std.mem.eql(u8, self.state, "device");
    }
};

/// Every phone adb lists, usable or not. Nothing is forwarded or started
/// yet: selection must remain side-effect free. The rows and their text are
/// `arena`'s.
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
    const result = try listDevices(gpa, io, adb);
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

/// The port on this computer that adb forwards to the probe's on the phone.
///
/// A forward belongs to the adb server and lasts until the phone disconnects or
/// that server ends, whatever becomes of the bench. So one that is there is
/// used, and one is made only when there is none: a phone has at most one,
/// however often the bench starts, unless two start at the same moment. It
/// stays for the next start. None is removed, not even after a setup that
/// failed, because another bench may be using it.
pub fn setupForward(allocator: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8) !u16 {
    if (try existingForward(allocator, io, adb, serial)) |port| return port;
    // Port 0 has the system choose one, which adb prints.
    const res = try run(allocator, io, adb, &.{ "adb", "-s", serial, "forward", "tcp:0", device_socket }, adb.query_ms, 1024);
    defer res.deinit(allocator);
    if (!res.succeeded()) {
        tty.diag("zzzbench:   adb forward failed for {f} (stderr: {f})\n", .{
            tty.safe(serial),
            tty.quoted(std.mem.trim(u8, res.stderr, " \n\r\t"), 512),
        });
        return error.AdbForwardFailed;
    }
    const trimmed = std.mem.trim(u8, res.stdout, " \n\r\t");
    return std.fmt.parseInt(u16, trimmed, 10) catch {
        tty.diag("zzzbench:   adb forward returned unparseable port '{f}' for {f}\n", .{
            tty.quoted(trimmed, 128),
            tty.safe(serial),
        });
        return error.AdbForwardUnparseable;
    };
}

/// The port of a forward the phone already has. Null when it has none, and also
/// when adb does not say: one more forward does no harm.
fn existingForward(gpa: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8) error{ OutOfMemory, Canceled }!?u16 {
    const result = run(gpa, io, adb, &.{ "adb", "-s", serial, "forward", "--list" }, adb.query_ms, 64 * 1024) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    defer result.deinit(gpa);
    return if (result.succeeded()) forwardedPort(result.stdout, serial) else null;
}

/// The port of the first forward to the probe on `serial` in what
/// `adb forward --list` prints: a line `SERIAL LOCAL REMOTE` for each forward
/// of every phone, whichever was asked. A line that is not that is passed over.
fn forwardedPort(list: []const u8, serial: []const u8) ?u16 {
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const owner = fields.next() orelse continue;
        const local = fields.next() orelse continue;
        const remote = fields.next() orelse continue;
        if (fields.next() != null) continue;
        if (!std.mem.eql(u8, owner, serial) or !std.mem.eql(u8, remote, device_socket)) continue;
        return localPort(local) orelse continue;
    }
    return null;
}

/// The port in `tcp:PORT`. Null for the other sockets adb forwards from, and
/// for what is no port one can connect to.
fn localPort(socket: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, socket, "tcp:")) return null;
    const digits = socket["tcp:".len..];
    // `parseInt` also takes a sign and underscores.
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const port = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (port > 0) port else null;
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

/// Told, at every look at an upload, how much of it the device has, and, when
/// adb gives up on it, why (`whyFailed`): unfiltered, "" when adb did not say, and
/// valid only during the call.
pub const UploadProgress = struct {
    context: *anyopaque,
    arrived: *const fn (context: *anyopaque, bytes: u64) void,
    failed: *const fn (context: *anyopaque, reason: []const u8) void,
};

/// All that adb said, for the caller to free. It says why an upload failed on
/// stderr, but before 35.0.2 on stdout, whatever else is on stderr then.
pub fn allSaid(gpa: std.mem.Allocator, output: process.Output) error{OutOfMemory}![]u8 {
    const stderr = std.mem.trim(u8, output.stderr, " \t\r\n");
    const stdout = std.mem.trim(u8, output.stdout, " \t\r\n");
    const between = if (stderr.len > 0 and stdout.len > 0) "\n" else "";
    return std.mem.concat(gpa, u8, &.{ stderr, between, stdout });
}

/// How much of `allSaid` a message quotes: room for the paths of an upload,
/// which adb names before the reason and once more after it.
pub const quoted_bytes_max = 4 * 1024;

/// Why adb failed, as a part of all it `said`, for a place without room for that:
/// the first line it calls an error. That is seldom the last, since adb sums up an
/// upload that failed as it does any. Without one it is the last line adb says in
/// its own name, or else everything, as from a command on the device.
pub fn whyFailed(said: []const u8) []const u8 {
    var own: ?[]const u8 = null;
    var lines = std.mem.tokenizeAny(u8, said, "\r\n");
    while (lines.next()) |line| {
        for ([_][]const u8{ "adb: error: ", "error: " }) |mark| {
            if (std.mem.startsWith(u8, line, mark)) return line;
        }
        if (std.mem.startsWith(u8, line, "adb: ") and !std.mem.startsWith(u8, line, "adb: warning: ")) own = line;
    }
    return own orelse said;
}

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
    const result = process.run(gpa, io, &.{ "adb", "-s", serial, "push", local_path, remote_path }, .{
        .timeout_ms = null,
        .idle_ms = adb.upload_idle_ms,
        .watch = .{ .context = &arriving, .interval_ms = adb.upload_look_ms, .advanced = Arriving.look },
        // However much adb says over a long upload, what explains a failure
        // comes at the end of it.
        .overflow = .drop_oldest,
        .environ_map = adb.environ_map,
    }) catch |err| switch (err) {
        error.ProgramMissing => return error.AdbMissing,
        error.Stalled => {
            tty.diag("zzzbench: {f}: the upload stalled; nothing arrived for {d} s\n", .{ tty.safe(serial), adb.upload_idle_ms / std.time.ms_per_s });
            return error.UploadStalled;
        },
        else => |e| return e,
    };
    defer result.deinit(gpa);
    if (result.succeeded()) return;
    const said = try allSaid(gpa, result);
    defer gpa.free(said);
    tty.diag("zzzbench: {f}: upload failed: {f}\n", .{ tty.safe(serial), tty.quoted(said, quoted_bytes_max) });
    if (progress) |to| to.failed(to.context, whyFailed(said));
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

/// Remove what an upload left at `path`, for a caller about to return the error
/// the upload ended in. Whatever goes wrong here is ignored, so that it does not
/// replace that error: a phone that is gone or refuses keeps the file, and one
/// that does not answer is given up on after `adb.query_ms`.
///
/// It works in a cancelled task too: a task is told of that once, by the error
/// the caller has, and may go on. A task cancelled only while this runs is told
/// at its next wait instead, because nobody here could pass that on.
pub fn removeUpload(gpa: std.mem.Allocator, io: std.Io, adb: Adb, serial: []const u8, path: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var quiet = adb;
    quiet.on_timeout = null;
    const result = run(gpa, io, quiet, &.{ "adb", "-s", serial, "shell", "rm", "-f", path }, adb.query_ms, 1024) catch return;
    result.deinit(gpa);
}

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
    inline for (.{ error.OutOfMemory, error.Canceled }) |failure| {
        const io = failing_io.spawn(failure);
        try std.testing.expectError(failure, scan(gpa, arena, io));
        try std.testing.expectError(failure, setupForward(gpa, io, .{}, "test0001"));
        // Going on would make a forward, which ends in another error.
        try std.testing.expectError(failure, setupForward(gpa, failing_io.spawnAfter(&.{}, failure), .{}, "test0001"));
        try std.testing.expectError(failure, probeState(gpa, io, .{}, "test0001"));
        try std.testing.expectError(failure, appendCandidates(gpa, arena, io, .{}, &entries, &candidates));
        // Only reading its SoC fails: the probe query after it finds no adb.
        try std.testing.expectError(failure, appendCandidates(gpa, arena, failing_io.spawnAfter(&.{}, failure), .{}, &entries, &candidates));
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

/// An adb that remembers its forwards, in `$STAND_IN/forwards` as it lists
/// them, and numbers new ones from 40001. Its list can go wrong.
const forwarding_adb =
    \\made="$STAND_IN/forwards"
    \\case "$*" in
    \\  *" forward --list") case "$STAND_IN_DOES" in
    \\      fail) cat "$made"; exit 1 ;;
    \\      hang) exec sleep 30 ;;
    \\      flood) while :; do echo 'test0001 tcp:39001 tcp:7779'; done ;;
    \\      garble) tr ' ' '\n' <"$made" ;;
    \\      *) cat "$made" ;;
    \\    esac ;;
    \\  *" forward tcp:0 tcp:7779") port=$((40001 + $(wc -l <"$made"))); echo "$2 tcp:$port tcp:7779" >>"$made"; echo $port ;;
    \\  *) exit 1 ;;
    \\esac
;

test "a phone has one forward, however often the bench starts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("adb", forwarding_adb);
    defer tool.deinit();
    // Another phone's, and one to something else on this phone.
    try tool.tmp.dir.writeFile(io, .{ .sub_path = "forwards", .data = "test00012 tcp:39001 tcp:7779\ntest0001 tcp:39002 tcp:8000\n" });
    const adb = standInAdb(&tool);
    for (0..3) |_| try std.testing.expectEqual(@as(u16, 40003), try setupForward(gpa, io, adb, "test0001"));
    for (0..2) |_| try std.testing.expectEqual(@as(u16, 40004), try setupForward(gpa, io, adb, "test0002"));
    try std.testing.expectEqual(@as(usize, 2), try tool.calls(" forward tcp:0 "));
    try std.testing.expectEqual(@as(usize, 0), try tool.calls("--remove"));
    try tool.expectNothingLeft();
}

test "a phone gets a forward of its own when adb does not say which it has" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("adb", forwarding_adb);
    defer tool.deinit();
    try tool.tmp.dir.writeFile(io, .{ .sub_path = "forwards", .data = "test0001 tcp:39001 tcp:7779\n" });
    var adb = standInAdb(&tool);
    // How long the list is waited for, and the time there is to make one.
    adb.query_ms = 1000;
    for ([_][]const u8{ "fail", "hang", "flood", "garble" }, 40002..) |does, made| {
        try tool.environ.put("STAND_IN_DOES", does);
        try std.testing.expectEqual(made, try setupForward(gpa, io, adb, "test0001"));
    }
    try std.testing.expectEqual(@as(usize, 4), try tool.calls(" forward tcp:0 "));
    try std.testing.expectEqualStrings("zzzbench: `adb -s test0001 forward --list` did not answer within 1 s\n", TimeoutReport.take());
    try tool.expectNothingLeft();
}

test "only a whole line for the probe on this phone names a forward to use" {
    const Case = struct { list: []const u8, port: ?u16 };
    for ([_]Case{
        .{ .list = "", .port = null },
        .{ .list = "\n", .port = null },
        .{ .list = "test0001 tcp:39001 tcp:7779", .port = 39001 },
        .{ .list = "test0001\ttcp:39001\ttcp:7779\r\n", .port = 39001 },
        // The first of two, whatever else is listed.
        .{ .list = "test0002 tcp:1 tcp:7779\ntest0001 tcp:39001 tcp:7779\ntest0001 tcp:39002 tcp:7779\n", .port = 39001 },
        // Another phone whose serial begins or ends alike.
        .{ .list = "test00011 tcp:39001 tcp:7779\n0001 tcp:39001 tcp:7779\nxtest0001 tcp:39001 tcp:7779\n", .port = null },
        // Another port on the phone, and a forward the other way.
        .{ .list = "test0001 tcp:39001 tcp:77790\ntest0001 tcp:7779 tcp:39001\n(reverse) tcp:39001 tcp:7779\n", .port = null },
        // The lowest and the highest port, and one past either.
        .{ .list = "test0001 tcp:1 tcp:7779\n", .port = 1 },
        .{ .list = "test0001 tcp:65535 tcp:7779\n", .port = 65535 },
        .{ .list = "test0001 tcp:0 tcp:7779\n", .port = null },
        .{ .list = "test0001 tcp:65536 tcp:7779\n", .port = null },
        // Not a port, and then one.
        .{ .list = "test0001 tcp: tcp:7779\ntest0001 tcp:+80 tcp:7779\ntest0001 tcp:8_0 tcp:7779\ntest0001 39001 tcp:7779\ntest0001 localabstract:example tcp:7779\ntest0001 tcp:39001 tcp:7779\n", .port = 39001 },
        // Less than a line, and more.
        .{ .list = "test0001\ntest0001 tcp:39001\ntest0001 tcp:39001 tcp:7779 tcp:1\n", .port = null },
    }) |case| try std.testing.expectEqual(case.port, forwardedPort(case.list, "test0001"));
}

fn useForward(gpa: std.mem.Allocator, adb: Adb) !void {
    try std.testing.expectEqual(@as(u16, 39001), try setupForward(gpa, std.testing.io, adb, "test0001"));
}

test "a list of forwards there is no memory for is not an empty one" {
    const failing_allocator = @import("../failing_allocator.zig");
    var tool: StandIn = try .init("adb", forwarding_adb);
    defer tool.deinit();
    try tool.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "forwards", .data = "test0001 tcp:39001 tcp:7779\n" });
    try failing_allocator.checkEach(useForward, .{standInAdb(&tool)});
    try std.testing.expectEqual(@as(usize, 0), try tool.calls(" forward tcp:0 "));
    try tool.expectNothingLeft();
}

/// What an upload told its `UploadProgress`.
const Arrivals = struct {
    count: usize = 0,
    last: u64 = 0,
    failures: usize = 0,

    fn sink(self: *Arrivals) UploadProgress {
        return .{ .context = self, .arrived = arrived, .failed = failed };
    }

    fn failed(context: *anyopaque, _: []const u8) void {
        const self: *Arrivals = @ptrCast(@alignCast(context));
        self.failures += 1;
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
        // It was given up on here, not by adb.
        try std.testing.expectEqual(@as(usize, 0), arrivals.failures);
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

test "a phone that cannot be asked to remove an upload is no error, and holds nobody up" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tool: StandIn = try .init("adb", "exec sleep 30");
    defer tool.deinit();
    var adb = standInAdb(&tool);
    adb.query_ms = 100;
    const started = process.now();
    removeUpload(gpa, io, adb, "test0001", "/data/example.upload");
    try std.testing.expect(process.now() - started < 10 * std.time.ns_per_s);
    // What the upload failed of has been said, and this is not it.
    try std.testing.expectEqualStrings("", TimeoutReport.take());
    try tool.environ.put("PATH", "/nonexistent-zzzbench");
    removeUpload(gpa, io, adb, "test0001", "/data/example.upload");
    try tool.expectNothingLeft();
}

test "a cancelled task still removes its upload, and learns that it was cancelled" {
    const io = std.testing.io;
    const Task = struct {
        const gpa = std.testing.allocator;

        fn cancelledBefore(adb: Adb) !void {
            errdefer removeUpload(gpa, io, adb, "test0001", "/data/example.upload");
            _ = try sha256(gpa, io, adb, "test0001", "/data/example.upload");
        }

        fn cancelledMeanwhile(adb: Adb) !void {
            removeUpload(gpa, io, adb, "test0001", "/data/example.upload");
            try std.Io.sleep(io, .fromSeconds(30), .awake);
        }
    };
    inline for (.{ Task.cancelledBefore, Task.cancelledMeanwhile }) |work| {
        var tool: StandIn = try .init("adb",
            \\echo >"$STAND_IN/started"
            \\case "$*" in
            \\  *sha256sum*) exec sleep 30 ;;
            \\  *" rm -f "*) sleep 0.2; echo >"$STAND_IN/removed" ;;
            \\esac
        );
        defer tool.deinit();
        var adb = standInAdb(&tool);
        adb.query_ms = 30_000;
        adb.hash_ms = 30_000;
        var task = try io.concurrent(work, .{adb});
        defer task.cancel(io) catch {};
        const patience: process.Limits = .within(30 * std.time.ns_per_s);
        var buf: [8]u8 = undefined;
        while ((try tool.read("started", &buf)).len == 0) {
            try patience.check();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
        try std.testing.expectError(error.Canceled, task.cancel(io));
        try std.testing.expectEqualStrings("\n", try tool.read("removed", &buf));
        try tool.expectNothingLeft();
    }
}

/// The last of what `push` said of why it failed.
const Reasons = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn keep(context: *anyopaque, reason: []const u8) void {
        const self: *Reasons = @ptrCast(@alignCast(context));
        self.len = @min(reason.len, self.buf.len);
        @memcpy(self.buf[0..self.len], reason[reason.len - self.len ..]);
    }

    fn ignore(_: *anyopaque, _: u64) void {}
};

test "why an upload failed is said, wherever in what adb wrote it is" {
    const gpa = std.testing.allocator;
    const local = "/home/example/" ++ "models/" ** 30 ++ "Demo-1B-Q4_0.gguf";
    const copying = "adb: error: failed to copy '" ++ local ++ "' to '/data/Demo-1B-Q4_0.gguf.upload': remote ";
    const why = "couldn't create file: No space left on device";
    const summary = local ++ ": 1 file pushed, 0 skipped. 7.4 MB/s (42 bytes in 0.000s)";
    // It names both files first, and sums up what it did also when that failed.
    const report = "echo \"adb: error: failed to copy '$4' to '$5': remote " ++ why ++ "\"; echo \"$4: 1 file pushed, 0 skipped. 7.4 MB/s (42 bytes in 0.000s)\"";
    const Case = struct { adb: []const u8, said: []const u8, reason: []const u8 };
    for ([_]Case{
        // adb 35.0.2 and later say all of it on stderr, those before it on stdout.
        .{ .adb = "{ " ++ report ++ "; } >&2; exit 1", .said = copying ++ why ++ "\n  | " ++ summary, .reason = why },
        .{ .adb = report ++ "; exit 1", .said = copying ++ why ++ "\n  | " ++ summary, .reason = why },
        .{
            .adb = "echo '* daemon started successfully' >&2; " ++ report ++ "; exit 1",
            .said = "* daemon started successfully\n  | " ++ copying ++ why ++ "\n  | " ++ summary,
            .reason = why,
        },
        // Something else has the last word.
        .{ .adb = "printf 'No space left on device\\nlast note\\n' >&2; exit 1", .said = "No space left on device\n  | last note", .reason = "No space left on device\nlast note" },
        // Longer than a message quotes: the end of a line, and the first of many.
        .{ .adb = "printf '%05000d: No space left on device\\nlast note' 0 >&2; exit 1", .said = "0: No space left on device\n  | last note", .reason = "last note" },
        .{ .adb = "echo 'adb: error: device offline' >&2; printf '%05000d\\n%05000d' 0 0 >&2; exit 1", .said = "adb: error: device offline\n  | 0", .reason = "adb: error: device offline" },
    }) |case| {
        errdefer std.debug.print("with {s}\n", .{case.adb});
        var tool: StandIn = try .init("adb", case.adb);
        defer tool.deinit();
        var reasons: Reasons = .{};
        var stderr: stand_in.Stderr = try .begin();
        defer stderr.deinit();
        const failed = push(gpa, std.testing.io, standInAdb(&tool), "test0001", local, "/data/Demo-1B-Q4_0.gguf.upload", .{ .context = &reasons, .arrived = Reasons.ignore, .failed = Reasons.keep });
        const said = try stderr.take();
        errdefer std.debug.print("said {s}\n", .{said});
        try std.testing.expectError(error.AdbCommandFailed, failed);
        try std.testing.expectStringStartsWith(said, "zzzbench: test0001: upload failed: ");
        try std.testing.expect(std.mem.indexOf(u8, said, case.said) != null);
        try std.testing.expectStringEndsWith(reasons.buf[0..reasons.len], case.reason);
    }
}

test "why adb failed is what it calls an error, or what it said last in its own name" {
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "mkdir: denied", "mkdir: denied" },
        .{ "adb: slow\r\nadb: offline\r\nlast note", "adb: offline" },
        .{ "adb: warning: slow\nmkdir: denied", "adb: warning: slow\nmkdir: denied" },
        // The first is what led to the rest.
        .{ "adb: slow\nadb: error: refused\nadb: error: closed", "adb: error: refused" },
        .{ "* daemon started\nerror: no devices\nadb: closed", "error: no devices" },
    }) |case| try std.testing.expectEqualStrings(case[1], whyFailed(case[0]));
}
