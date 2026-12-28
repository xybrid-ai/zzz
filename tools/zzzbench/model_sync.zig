//! Maps one selected host model onto every dashboard target. Android and
//! SSH models are content-addressed, checksum-verified, and recorded in a
//! host cache; host runs keep the original path. iOS/manual targets stay
//! unsupported until their transport can upload files safely.

const std = @import("std");

const android = @import("discovery/android.zig");
const bootstrap_android = @import("discovery/bootstrap_android.zig");
const catalog = @import("model_catalog.zig");
const device_picker = @import("device_picker.zig");
const ssh_store = @import("ssh_store.zig");
const ssh_transport = @import("ssh_transport.zig");
const stand_in = @import("stand_in.zig");
const tty = @import("tty.zig");

const StandIn = stand_in.StandIn;
const TimeoutReport = stand_in.TimeoutReport;

/// One entry per device the dashboard can drive, so this array and the
/// device selection can never disagree about the cap.
pub const max_targets: usize = device_picker.max_selected;

pub const Kind = enum { android, host, ssh, unsupported };

/// A device to put a model on. Its strings are borrowed and must outlive the
/// sync.
pub const Target = struct {
    kind: Kind,
    /// The device: an adb serial, `ssh:HOST`, `localhost`.
    id: []const u8 = "",
    /// Where an `ssh` target's models go: its `ssh:HOST:DIR` endpoint, set
    /// when a sync starts. They land in `DIR/models/` on HOST, beside the
    /// probe that opens them.
    endpoint: []const u8 = "",
};

/// The path each target opens, in their order; `prepare` says whose they are.
pub const Prepared = struct {
    paths: [max_targets][]const u8 = @splat(""),
    len: usize = 0,
};

/// What sync is doing right now. Every step here blocks — a 500 MiB
/// push plus an on-device SHA-256 is tens of seconds — so the caller
/// gets one of these before each phase starts and repeatedly during
/// the upload, and paints a frame from it. Without that the screen
/// keeps the picker up and looks hung. `model` and `device` are only
/// lent for the call that reports it.
pub const Status = struct {
    pub const Phase = enum {
        scanning,
        hashing,
        checking,
        uploading,
        verifying,
        pointing,

        /// What the screen says is going on. Static.
        pub fn label(self: Phase) []const u8 {
            return switch (self) {
                .scanning => "scanning for models",
                .hashing => "hashing on this Mac",
                .checking => "checking the device",
                .uploading => "uploading to the device",
                .verifying => "verifying on the device",
                .pointing => "pointing the probe at it",
            };
        }
    };

    phase: Phase,
    model: []const u8 = "",
    /// The device this phase is for, when it is device-specific.
    device: []const u8 = "",
    done_bytes: u64 = 0,
    /// Zero when this phase has no measurable size at all; equal to
    /// `done_bytes`-less when the size is known but progress is not
    /// (an on-device `sha256sum` reports nothing until it returns).
    total_bytes: u64 = 0,
    /// Advances once per report so a phase with no measurable progress
    /// still visibly ticks.
    tick: usize = 0,

    /// Whole percent, or null when there is nothing honest to draw.
    pub fn percent(self: Status) ?u32 {
        if (self.total_bytes == 0 or self.done_bytes == 0) return null;
        return @intCast(@min(@as(u128, self.done_bytes) * 100 / self.total_bytes, 100));
    }
};

test "percent is null until a phase has measurable progress" {
    try std.testing.expectEqual(@as(?u32, null), (Status{ .phase = .verifying }).percent());
    try std.testing.expectEqual(@as(?u32, null), (Status{
        .phase = .verifying,
        .total_bytes = 1024,
    }).percent());
    try std.testing.expectEqual(@as(?u32, 50), (Status{
        .phase = .uploading,
        .done_bytes = 512,
        .total_bytes = 1024,
    }).percent());
    // Sizes a device reports are any 64-bit number.
    const huge: u64 = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(?u32, 100), (Status{
        .phase = .uploading,
        .done_bytes = huge,
        .total_bytes = huge,
    }).percent());
    try std.testing.expectEqual(@as(?u32, 49), (Status{
        .phase = .uploading,
        .done_bytes = huge / 2,
        .total_bytes = huge,
    }).percent());
    // A stale, larger file already at the remote path must not make
    // the bar read 400%.
    try std.testing.expectEqual(@as(?u32, 100), (Status{
        .phase = .uploading,
        .done_bytes = 4096,
        .total_bytes = 1024,
    }).percent());
}

/// How sync paints. Type-erased so this module stays free of the UI —
/// it knows what it is doing, not how that looks.
pub const Reporter = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, status: Status) void,
    /// Told the last line adb wrote before `prepare` returns
    /// `error.AdbCommandFailed`: unfiltered, "" when it wrote none, and only lent
    /// for the call. stderr has it too, which is enough where nothing is drawn
    /// over it: then this is null.
    failed: ?*const fn (ctx: *anyopaque, reason: []const u8) void = null,

    pub fn report(self: Reporter, status: Status) void {
        self.paint(self.ctx, status);
    }
};

fn report(reporter: ?Reporter, status: Status) void {
    if (reporter) |r| r.report(status);
}

fn reportFailure(reporter: ?Reporter, reason: []const u8) void {
    const to = reporter orelse return;
    if (to.failed) |failed| failed(to.ctx, reason);
}

const CacheEntry = struct {
    /// The adb serial, or `ssh:HOST`.
    serial: []const u8,
    sha256: []const u8,
    remote_path: []const u8,
    size_bytes: u64,
};

/// Put `model` on every target and name the file each one opens, in the order
/// of `targets`. A target it fails for ends the sync; the ones before it keep
/// what they were sent, and the cache spares them the next upload.
///
/// `arena` takes the remote paths the result points into and nothing else;
/// after a failure it may hold those of the targets already done. A host
/// target's path is `model.path` itself and lives as long as `model`. All
/// other memory comes from `gpa` and is freed before this returns.
pub fn prepare(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    cache_root: []const u8,
    targets: []const Target,
    model: catalog.Model,
    reporter: ?Reporter,
) !Prepared {
    if (targets.len > max_targets) return error.TooManyDevices;
    var result: Prepared = .{ .len = targets.len };
    var digest: ?[32]u8 = null;
    var record_unsaved = false;
    for (targets, 0..) |target, index| {
        result.paths[index] = switch (target.kind) {
            .host => model.path,
            .unsupported => return error.ModelSelectionUnsupported,
            .android => blk: {
                // Hashed once for the whole selection, not per device:
                // it is the slowest local step on a multi-GB model.
                if (digest == null) digest = try localSha256(io, model, reporter);
                break :blk try prepareAndroid(
                    gpa,
                    arena,
                    io,
                    .{},
                    workspace_path,
                    cache_root,
                    target.id,
                    model,
                    digest.?,
                    reporter,
                    &record_unsaved,
                );
            },
            .ssh => blk: {
                const endpoint = ssh_transport.parse(target.endpoint) catch return error.SshTargetMalformed;
                if (digest == null) digest = try localSha256(io, model, reporter);
                break :blk try prepareSsh(gpa, arena, io, cache_root, endpoint, model, digest.?, reporter, &record_unsaved);
            },
        };
    }
    return result;
}

fn prepareAndroid(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    adb: android.Adb,
    workspace_path: []const u8,
    cache_root: []const u8,
    serial: []const u8,
    model: catalog.Model,
    digest: [32]u8,
    reporter: ?Reporter,
    record_unsaved: *bool,
) ![]const u8 {
    report(reporter, .{
        .phase = .checking,
        .model = model.name,
        .device = serial,
        .total_bytes = model.size_bytes,
    });
    var root_buf: [96]u8 = undefined;
    const workspace_root = bootstrap_android.remoteWorkspacePath(workspace_path, &root_buf);
    const name = safeBasename(std.fs.path.basename(model.path));
    const hex = std.fmt.bytesToHex(digest, .lower);
    // The content address goes in the directory, not the filename: the
    // probe derives its Hello model name from the basename, and the title
    // bar shows that.
    const remote_dir = try std.fmt.allocPrint(gpa, "{s}/models/{s}", .{ workspace_root, hex[0..12] });
    defer gpa.free(remote_dir);
    const remote_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ remote_dir, name });
    try adbChecked(gpa, io, adb, &.{ "adb", "-s", serial, "shell", "mkdir", "-p", remote_dir }, reporter);

    const cache_path = try cachePath(gpa, cache_root);
    defer gpa.free(cache_path);
    var cache = try loadCache(gpa, io, cache_path);
    defer deinitCache(gpa, &cache);
    const digest_text = hex[0..64];
    const known = cacheContains(cache.items, serial, digest_text, remote_path, model.size_bytes);
    // A file the device cannot stat or hash is not there yet: upload it. A
    // device that has stopped answering would not take it.
    const remote_matches = blk: {
        if (known) {
            const size = android.fileSize(gpa, io, adb, serial, remote_path) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled, error.AdbTimeout => |e| return e,
                else => break :blk false,
            };
            break :blk size == model.size_bytes;
        }
        const remote_digest = android.sha256(gpa, io, adb, serial, remote_path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.AdbTimeout => |e| return e,
            else => break :blk false,
        };
        break :blk std.mem.eql(u8, &digest, &remote_digest);
    };
    if (!remote_matches) {
        // No log line here: the sync screen already names the device,
        // the model, and the byte count, and a stderr write lands on
        // top of that frame.
        const upload = try std.fmt.allocPrint(gpa, "{s}.upload", .{remote_path});
        defer gpa.free(upload);
        errdefer android.removeUpload(gpa, io, adb, serial, upload);
        var progress: PushProgress = .{ .reporter = reporter, .status = .{
            .phase = .uploading,
            .model = model.name,
            .device = serial,
            .total_bytes = model.size_bytes,
        } };
        report(reporter, progress.status);
        try android.push(gpa, io, adb, serial, model.path, upload, progress.sink());
        report(reporter, .{
            .phase = .verifying,
            .model = model.name,
            .device = serial,
            .total_bytes = model.size_bytes,
        });
        const uploaded = try android.sha256(gpa, io, adb, serial, upload);
        if (!std.mem.eql(u8, &digest, &uploaded)) return error.UploadChecksumMismatch;
        try adbChecked(gpa, io, adb, &.{ "adb", "-s", serial, "shell", "mv", upload, remote_path }, reporter);
    }
    try upsertCache(gpa, &cache, serial, digest_text, remote_path, model.size_bytes);
    try saveCache(gpa, io, cache_path, cache.items, record_unsaved);
    return remote_path;
}

/// An upload to a phone for the sync screen, repainted at every look at the
/// file there: a stalled upload still ticks, and shows the last size.
const PushProgress = struct {
    reporter: ?Reporter,
    status: Status,

    fn sink(self: *PushProgress) android.UploadProgress {
        return .{ .context = self, .arrived = arrived, .failed = failed };
    }

    fn failed(context: *anyopaque, reason: []const u8) void {
        const self: *PushProgress = @ptrCast(@alignCast(context));
        reportFailure(self.reporter, reason);
    }

    fn arrived(context: *anyopaque, bytes: u64) void {
        const self: *PushProgress = @ptrCast(@alignCast(context));
        self.status.done_bytes = bytes;
        self.status.tick += 1;
        report(self.reporter, self.status);
    }
};

/// Headroom left free beside a model: the host keeps running, and a
/// filesystem filled to the last block fails in ways that look like
/// anything but a full disk.
const free_space_margin_bytes: u64 = 64 * 1024 * 1024;

fn prepareSsh(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    endpoint: ssh_transport.Endpoint,
    model: catalog.Model,
    digest: [32]u8,
    reporter: ?Reporter,
    record_unsaved: *bool,
) ![]const u8 {
    const host = endpoint.host;
    // The cache names the machine, not the directory: a remote path is
    // only unique on its own host.
    const device = try std.fmt.allocPrint(gpa, "{s}{s}", .{ ssh_transport.prefix, host });
    defer gpa.free(device);
    report(reporter, .{
        .phase = .checking,
        .model = model.name,
        .device = host,
        .total_bytes = model.size_bytes,
    });
    const hex = std.fmt.bytesToHex(digest, .lower);
    const name = safeBasename(std.fs.path.basename(model.path));
    // Content address in the directory, as on Android: the probe names
    // the model in Hello from its basename.
    const slot = try ssh_store.modelSlot(gpa, arena, io, host, endpoint.dir, hex[0..12], name);

    const cache_path = try cachePath(gpa, cache_root);
    defer gpa.free(cache_path);
    var cache = try loadCache(gpa, io, cache_path);
    defer deinitCache(gpa, &cache);
    const digest_text = hex[0..64];
    // A file of the right size is trusted on the cache's word that this
    // bench put it there; otherwise the host hashes it. The 12-digit
    // directory name is never the identity — the full digest is.
    const present = slot.size != null and slot.size.? == model.size_bytes;
    const in_place = present and (cacheContains(cache.items, device, digest_text, slot.path, model.size_bytes) or blk: {
        report(reporter, .{ .phase = .verifying, .model = model.name, .device = host, .total_bytes = model.size_bytes });
        const remote = ssh_store.sha256(gpa, io, host, slot.path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => break :blk false,
        };
        break :blk remote != null and std.mem.eql(u8, &remote.?, &digest);
    });
    if (!in_place) {
        if (!roomFor(slot.available, model.size_bytes)) {
            tty.diag(
                "zzzbench: {f}: {d} MiB free beside {f}; the model needs {d} MiB and {d} MiB of headroom\n",
                .{ tty.safe(host), slot.available.? >> 20, tty.safe(slot.path), model.size_bytes >> 20, free_space_margin_bytes >> 20 },
            );
            return error.NoSpaceOnDevice;
        }
        var progress: UploadProgress = .{ .reporter = reporter, .status = .{
            .phase = .uploading,
            .model = model.name,
            .device = host,
            .total_bytes = model.size_bytes,
        } };
        report(reporter, progress.status);
        const dir = std.fs.path.dirname(slot.path) orelse return error.SshQueryMalformed;
        try ssh_store.stage(gpa, io, host, dir, name, model.path, digest, .data, progress.sink(), .{});
    }
    try upsertCache(gpa, &cache, device, digest_text, slot.path, model.size_bytes);
    try saveCache(gpa, io, cache_path, cache.items, record_unsaved);
    return slot.path;
}

/// Whether a model of `size` fits with the headroom to spare. Free space
/// `df` did not report is no reason to refuse: the upload itself fails
/// cleanly on a full disk, and leaves nothing behind.
fn roomFor(available: ?u64, size: u64) bool {
    const free = available orelse return true;
    const needed = std.math.add(u64, size, free_space_margin_bytes) catch return false;
    return free >= needed;
}

test "a model needs its size plus headroom, and unknown space does not refuse" {
    const mib: u64 = 1024 * 1024;
    try std.testing.expect(roomFor(1000 * mib, 400 * mib));
    try std.testing.expect(roomFor(464 * mib, 400 * mib));
    try std.testing.expect(!roomFor(463 * mib, 400 * mib));
    try std.testing.expect(!roomFor(0, 1));
    try std.testing.expect(roomFor(null, 400 * mib));
    // The largest size the headroom can be added to, and one past it.
    const full: u64 = std.math.maxInt(u64);
    try std.testing.expect(roomFor(full, full - free_space_margin_bytes));
    try std.testing.expect(!roomFor(full, full - free_space_margin_bytes + 1));
}

/// Upload progress for the sync screen: bytes handed to ssh, repainted
/// every 8 MiB, then "verifying" once the last byte is out — the host
/// hashes the file before the command returns.
const UploadProgress = struct {
    reporter: ?Reporter,
    status: Status,
    reported: u64 = 0,

    fn sink(self: *UploadProgress) ssh_transport.Progress {
        return .{ .context = self, .sent = sent };
    }

    fn sent(context: *anyopaque, bytes: u64) void {
        const self: *UploadProgress = @ptrCast(@alignCast(context));
        self.status.done_bytes = bytes;
        if (bytes >= self.status.total_bytes) {
            report(self.reporter, .{
                .phase = .verifying,
                .model = self.status.model,
                .device = self.status.device,
                .total_bytes = self.status.total_bytes,
            });
            return;
        }
        if (bytes - self.reported < 8 * 1024 * 1024) return;
        self.reported = bytes;
        self.status.tick += 1;
        report(self.reporter, self.status);
    }
};

fn safeBasename(name: []const u8) []const u8 {
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) return "model.gguf";
    }
    return name;
}

fn cachePath(gpa: std.mem.Allocator, cache_root: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ cache_root, "zzzbench", "pushed.json" });
}

/// The recorded uploads; the caller frees them with `deinitCache`. A cache
/// that is missing, unreadable or malformed is an empty one: that costs a
/// digest check on the device, never a wrong model.
fn loadCache(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !std.ArrayListUnmanaged(CacheEntry) {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return .empty,
    };
    defer gpa.free(text);
    const parsed = std.json.parseFromSlice([]CacheEntry, gpa, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .empty,
    };
    defer parsed.deinit();
    var entries: std.ArrayListUnmanaged(CacheEntry) = .empty;
    errdefer deinitCache(gpa, &entries);
    try entries.ensureTotalCapacityPrecise(gpa, parsed.value.len);
    for (parsed.value) |entry| entries.appendAssumeCapacity(try dupeEntry(gpa, entry));
    return entries;
}

fn deinitCache(gpa: std.mem.Allocator, entries: *std.ArrayListUnmanaged(CacheEntry)) void {
    for (entries.items) |entry| deinitEntry(gpa, entry);
    entries.deinit(gpa);
}

/// A copy that owns its text, for `deinitEntry` to free.
fn dupeEntry(gpa: std.mem.Allocator, entry: CacheEntry) !CacheEntry {
    const serial = try gpa.dupe(u8, entry.serial);
    errdefer gpa.free(serial);
    const sha256 = try gpa.dupe(u8, entry.sha256);
    errdefer gpa.free(sha256);
    const remote_path = try gpa.dupe(u8, entry.remote_path);
    return .{ .serial = serial, .sha256 = sha256, .remote_path = remote_path, .size_bytes = entry.size_bytes };
}

fn deinitEntry(gpa: std.mem.Allocator, entry: CacheEntry) void {
    gpa.free(entry.serial);
    gpa.free(entry.sha256);
    gpa.free(entry.remote_path);
}

fn cacheContains(entries: []const CacheEntry, serial: []const u8, sha: []const u8, path: []const u8, size: u64) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.serial, serial) and
            std.mem.eql(u8, entry.sha256, sha) and
            std.mem.eql(u8, entry.remote_path, path) and
            entry.size_bytes == size) return true;
    }
    return false;
}

/// Record what is at `path` on a device, in place of what was. The text is
/// copied. On failure the cache is as it was.
fn upsertCache(
    gpa: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged(CacheEntry),
    serial: []const u8,
    sha: []const u8,
    path: []const u8,
    size: u64,
) !void {
    for (entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.serial, serial) or !std.mem.eql(u8, entry.remote_path, path)) continue;
        const replacement = try gpa.dupe(u8, sha);
        gpa.free(entry.sha256);
        entry.sha256 = replacement;
        entry.size_bytes = size;
        return;
    }
    try entries.ensureUnusedCapacity(gpa, 1);
    entries.appendAssumeCapacity(try dupeEntry(gpa, .{
        .serial = serial,
        .sha256 = sha,
        .remote_path = path,
        .size_bytes = size,
    }));
}

/// `writeCache` for a model that is in place, which is used whether or not its
/// record can be saved: without one the next sync hashes it on the device again.
/// A file that cannot be written is therefore only reported, the first time in
/// a sync. `unsaved`, false when the sync starts, says whether it has been.
fn saveCache(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    entries: []const CacheEntry,
    unsaved: *bool,
) error{ OutOfMemory, Canceled }!void {
    writeCache(gpa, io, path, entries) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            if (unsaved.*) return;
            unsaved.* = true;
            tty.diag("zzzbench: the upload record {f} could not be saved: {s}; the next run verifies by checksum\n", .{ tty.safe(path), @errorName(err) });
        },
    };
}

/// Replace the cache file at `path`, creating its directory. The new text is
/// on disk under a temporary name before it takes the old one's place, so an
/// interrupted write leaves the previous cache whole.
///
/// Nothing locks it between `loadCache` and here, so of two benches at once
/// the later can drop what the other recorded, which costs a checksum on the
/// device. An entry it brings back is still true: the start of a model's
/// digest is in its path, so the file there does not become another model.
fn writeCache(gpa: std.mem.Allocator, io: std.Io, path: []const u8, entries: []const CacheEntry) !void {
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    renderCache(&output.writer, entries) catch |err| switch (err) {
        // The only way growing memory fails to take a write.
        error.WriteFailed => return error.OutOfMemory,
    };
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, output.written());
    try file.file.sync(io);
    try file.replace(io);
}

fn renderCache(writer: *std.Io.Writer, entries: []const CacheEntry) !void {
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.write(entries);
    try writer.writeByte('\n');
}

fn localSha256(io: std.Io, model: catalog.Model, reporter: ?Reporter) ![32]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, model.path, .{});
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var done: u64 = 0;
    var tick: usize = 0;
    report(reporter, .{ .phase = .hashing, .model = model.name, .total_bytes = model.size_bytes });
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hash.update(buf[0..n]);
        done += n;
        // Every 8 MiB rather than every chunk: a repaint per 64 KiB
        // would spend more time drawing than hashing.
        if (done % (8 * 1024 * 1024) < n) {
            tick += 1;
            report(reporter, .{
                .phase = .hashing,
                .model = model.name,
                .done_bytes = done,
                .total_bytes = model.size_bytes,
                .tick = tick,
            });
        }
    }
    return hash.finalResult();
}

fn adbChecked(gpa: std.mem.Allocator, io: std.Io, adb: android.Adb, argv: []const []const u8, reporter: ?Reporter) !void {
    const result = try android.run(gpa, io, adb, argv, adb.query_ms, 64 * 1024);
    defer result.deinit(gpa);
    if (result.succeeded()) return;
    const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
    tty.diag("zzzbench: adb model sync failed: {f}\n", .{tty.quoted(detail, 2048)});
    reportFailure(reporter, android.lastLine(detail));
    return error.AdbCommandFailed;
}

test "a failed adb command keeps the lines of its explanation and loses its escapes" {
    const failing_io = @import("failing_io.zig");
    const io = failing_io.spawnAfter(&.{
        "printf 'adb: error: \\033[2Jcannot create\\r\\nzzzbench: model selected\\n' >&2; exit 1",
    }, error.OutOfMemory);
    var stderr: stand_in.Stderr = try .begin();
    defer stderr.deinit();
    try std.testing.expectError(error.AdbCommandFailed, adbChecked(std.testing.allocator, io, .{}, &.{ "adb", "shell", "mkdir" }, null));
    // Marked, so that a line of the device's is not taken for the bench's.
    try std.testing.expectEqualStrings(
        "zzzbench: adb model sync failed: adb: error: ?[2Jcannot create\n  | zzzbench: model selected\n",
        try stderr.take(),
    );
}

test "cache identity includes device, digest, path, and size" {
    const entries = [_]CacheEntry{.{
        .serial = "pixel",
        .sha256 = "abc",
        .remote_path = "/data/model.gguf",
        .size_bytes = 42,
    }};
    try std.testing.expect(cacheContains(&entries, "pixel", "abc", "/data/model.gguf", 42));
    try std.testing.expect(!cacheContains(&entries, "oneplus", "abc", "/data/model.gguf", 42));
    try std.testing.expect(!cacheContains(&entries, "pixel", "abc", "/data/model.gguf", 43));
}

/// `pushed.json` as the bench writes it: one entry per device and path.
const sample_cache =
    \\[
    \\  {
    \\    "serial": "phone",
    \\    "sha256": "aaaa",
    \\    "remote_path": "/data/model.gguf",
    \\    "size_bytes": 42
    \\  },
    \\  {
    \\    "serial": "ssh:board",
    \\    "sha256": "bbbb",
    \\    "remote_path": "/srv/model.gguf",
    \\    "size_bytes": 7
    \\  }
    \\]
    \\
;

fn expectEntry(entry: CacheEntry, serial: []const u8, sha: []const u8, path: []const u8, size: u64) !void {
    try std.testing.expectEqualStrings(serial, entry.serial);
    try std.testing.expectEqualStrings(sha, entry.sha256);
    try std.testing.expectEqualStrings(path, entry.remote_path);
    try std.testing.expectEqual(size, entry.size_bytes);
}

fn testCacheFile(tmp: *std.testing.TmpDir, text: []const u8) ![:0]u8 {
    try tmp.dir.createDirPath(std.testing.io, "zzzbench");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zzzbench/pushed.json", .data = text });
    return tmp.dir.realPathFileAlloc(std.testing.io, "zzzbench/pushed.json", std.testing.allocator);
}

fn loadSample(gpa: std.mem.Allocator, path: []const u8) !void {
    var cache = try loadCache(gpa, std.testing.io, path);
    defer deinitCache(gpa, &cache);
    try std.testing.expectEqual(@as(usize, 2), cache.items.len);
    try expectEntry(cache.items[0], "phone", "aaaa", "/data/model.gguf", 42);
    try expectEntry(cache.items[1], "ssh:board", "bbbb", "/srv/model.gguf", 7);
}

test "a cache that cannot be loaded for want of memory is not an empty one" {
    const failing_allocator = @import("failing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testCacheFile(&tmp, sample_cache);
    defer std.testing.allocator.free(path);
    try failing_allocator.checkEach(loadSample, .{path});
}

test "a missing or malformed cache is empty" {
    var missing = try loadCache(std.testing.allocator, std.testing.io, "/nonexistent-zzzbench/pushed.json");
    defer deinitCache(std.testing.allocator, &missing);
    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
    for ([_][]const u8{ "", "[", "{}", "[{\"serial\": \"phone\"}]", sample_cache[0 .. sample_cache.len - 3] }) |text| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try testCacheFile(&tmp, text);
        defer std.testing.allocator.free(path);
        var cache = try loadCache(std.testing.allocator, std.testing.io, path);
        defer deinitCache(std.testing.allocator, &cache);
        try std.testing.expectEqual(@as(usize, 0), cache.items.len);
    }
}

/// Append one entry, then record a new digest for it, checking that a
/// failure of either leaves the cache as it was.
fn upsertTwice(gpa: std.mem.Allocator) !void {
    var cache: std.ArrayListUnmanaged(CacheEntry) = .empty;
    defer deinitCache(gpa, &cache);
    upsertCache(gpa, &cache, "phone", "aaaa", "/data/model.gguf", 42) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), cache.items.len);
        return err;
    };
    upsertCache(gpa, &cache, "phone", "cccc", "/data/model.gguf", 43) catch |err| {
        try std.testing.expectEqual(@as(usize, 1), cache.items.len);
        try expectEntry(cache.items[0], "phone", "aaaa", "/data/model.gguf", 42);
        return err;
    };
    try std.testing.expectEqual(@as(usize, 1), cache.items.len);
    try expectEntry(cache.items[0], "phone", "cccc", "/data/model.gguf", 43);
}

test "a cache update that fails leaves the cache as it was" {
    const failing_allocator = @import("failing_allocator.zig");
    try failing_allocator.checkEach(upsertTwice, .{});
}

fn writeSample(gpa: std.mem.Allocator, path: []const u8) !void {
    try writeCache(gpa, std.testing.io, path, &.{
        .{ .serial = "phone", .sha256 = "aaaa", .remote_path = "/data/model.gguf", .size_bytes = 42 },
        .{ .serial = "ssh:board", .sha256 = "bbbb", .remote_path = "/srv/model.gguf", .size_bytes = 7 },
    });
}

test "the cache file is replaced whole, never rewritten in place" {
    const failing_allocator = @import("failing_allocator.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try testCacheFile(&tmp, "previous");
    defer std.testing.allocator.free(path);
    // Whoever has the previous file open keeps all of it, as the disk does
    // when the bench dies halfway.
    const previous = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer previous.close(io);
    try failing_allocator.checkEach(writeSample, .{path});

    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("previous", buf[0..try previous.readPositionalAll(io, &buf, 0)]);
    try std.testing.expectEqualStrings(sample_cache, try std.Io.Dir.cwd().readFile(io, path, &buf));
    // No temporary is left beside it.
    var dir = try tmp.dir.openDir(io, "zzzbench", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
}

fn saveSample(gpa: std.mem.Allocator, path: []const u8) !void {
    var unsaved = false;
    try saveCache(gpa, std.testing.io, path, &.{
        .{ .serial = "phone", .sha256 = "aaaa", .remote_path = "/data/model.gguf", .size_bytes = 42 },
    }, &unsaved);
    try std.testing.expect(!unsaved);
}

test "only a cache file that cannot be written is let pass, and it stays as it was" {
    const failing_allocator = @import("failing_allocator.zig");
    const failing_io = @import("failing_io.zig");
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testCacheFile(&tmp, sample_cache);
    defer gpa.free(path);
    var unsaved = false;
    try std.testing.expectError(error.Canceled, saveCache(gpa, failing_io.write(error.Canceled), path, &.{}, &unsaved));
    try std.testing.expect(!unsaved);
    // A full disk, twice.
    for (0..2) |_| {
        try saveCache(gpa, failing_io.write(error.NoSpaceLeft), path, &.{}, &unsaved);
        try std.testing.expect(unsaved);
    }
    try loadSample(gpa, path);
    try failing_allocator.checkEach(saveSample, .{path});
}

test "the first upload recorded on a machine creates the cache directory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const cache_root = try std.fs.path.join(gpa, &.{ root, "home", ".cache" });
    defer gpa.free(cache_root);
    const path = try cachePath(gpa, cache_root);
    defer gpa.free(path);
    try writeSample(gpa, path);
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(sample_cache, try std.Io.Dir.cwd().readFile(io, path, &buf));
}

/// A model no test reads: only its name and size reach a device.
const sample_model: catalog.Model = .{
    .path = "/nonexistent-zzzbench/Demo-1B-Q4_0.gguf",
    .name = "Demo-1B",
    .quant = "Q4_0",
    .architecture = "llama",
    .parameter_count = 1,
    .size_bytes = 42,
    .source = .workspace,
};

/// Record in the cache under `cache_root` that test0001 already has
/// `sample_model`, with a digest of 0xab bytes, from the workspace
/// `/workspace`.
fn writeSampleUpload(arena: std.mem.Allocator, cache_root: []const u8) !void {
    var root_buf: [96]u8 = undefined;
    const remote_path = try std.fmt.allocPrint(arena, "{s}/models/abababababab/Demo-1B-Q4_0.gguf", .{bootstrap_android.remoteWorkspacePath("/workspace", &root_buf)});
    try writeCache(std.testing.allocator, std.testing.io, try cachePath(arena, cache_root), &.{
        .{ .serial = "test0001", .sha256 = "ab" ** 32, .remote_path = remote_path, .size_bytes = sample_model.size_bytes },
    });
}

test "running out of memory while asking a device what it has uploads nothing" {
    const failing_io = @import("failing_io.zig");
    const gpa = std.testing.allocator;
    var record_unsaved = false;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const digest: [32]u8 = @splat(0xab);

    // An earlier upload the cache records: its size is asked, not its digest.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cached_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    try writeSampleUpload(arena, cached_root);

    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const endpoint = try ssh_transport.parse("ssh:example-pi:/srv/zzz");
    // A file of the right size is there; whether it is the model is asked next.
    const slot = "printf '" ++ ssh_store.marker ++ "\\n/srv/zzz/models/abababababab/Demo-1B-Q4_0.gguf\\n42\\n/dev/sda1 9 1 8 1%% /srv\\n'";

    inline for (.{ error.OutOfMemory, error.Canceled }) |failure| {
        // The directory is made, and the question after it fails. An upload
        // would need another process, which fails otherwise.
        const made = failing_io.spawnAfter(&.{"exit 0"}, failure);
        try std.testing.expectError(failure, prepareAndroid(gpa, arena, made, .{}, "/workspace", "/nonexistent-zzzbench", "test0001", sample_model, digest, null, &record_unsaved));
        try std.testing.expect(std.mem.indexOf(u8, failing_io.lastCommand(), "shell sha256sum") != null);
        const known = failing_io.spawnAfter(&.{"exit 0"}, failure);
        try std.testing.expectError(failure, prepareAndroid(gpa, arena, known, .{}, "/workspace", cached_root, "test0001", sample_model, digest, null, &record_unsaved));
        try std.testing.expect(std.mem.indexOf(u8, failing_io.lastCommand(), "shell stat") != null);
        const answered = failing_io.spawnAfter(&.{slot}, failure);
        try std.testing.expectError(failure, prepareSsh(gpa, arena, answered, "/nonexistent-zzzbench", endpoint, sample_model, digest, null, &record_unsaved));
    }
}

test "an upload is stopped when its progress can no longer be read" {
    const failing_io = @import("failing_io.zig");
    const process = @import("process.zig");
    const started = process.now();
    // Quiet for longer than one progress poll, then a success.
    const io = failing_io.spawnAfter(&.{"exec sleep 2"}, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, android.push(std.testing.allocator, io, .{}, "test0001", sample_model.path, "/data/model.gguf.upload", null));
    try std.testing.expect(process.now() - started < 2 * std.time.ns_per_s);
}

test "a phone that stops answering is not sent the model" {
    const process = @import("process.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var record_unsaved = false;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tool: StandIn = try .init("adb", "case \"$*\" in *mkdir*) ;; *) exec sleep 30 ;; esac");
    defer tool.deinit();
    const started = process.now();
    // Nothing is known of the phone, so it is asked for the file's digest.
    var adb: android.Adb = .{ .query_ms = 5000, .hash_ms = 100, .environ_map = &tool.environ, .on_timeout = TimeoutReport.keep };
    try std.testing.expectError(error.AdbTimeout, prepareAndroid(gpa, arena, io, adb, "/workspace", tool.dir, "test0001", sample_model, @splat(0xab), null, &record_unsaved));
    try std.testing.expect(std.mem.indexOf(u8, TimeoutReport.take(), " shell sha256sum ") != null);
    // The cache has an earlier upload, so the file's size is enough.
    try writeSampleUpload(arena, tool.dir);
    adb.query_ms = 300;
    adb.hash_ms = 5000;
    try std.testing.expectError(error.AdbTimeout, prepareAndroid(gpa, arena, io, adb, "/workspace", tool.dir, "test0001", sample_model, @splat(0xab), null, &record_unsaved));
    try std.testing.expect(std.mem.indexOf(u8, TimeoutReport.take(), " shell stat ") != null);
    try std.testing.expectEqual(@as(usize, 0), try tool.calls(" push "));
    try std.testing.expect(process.now() - started < 3 * std.time.ns_per_s);
    try tool.expectNothingLeft();
}

/// What the sync screen is shown of an upload.
const Uploading = struct {
    count: usize = 0,
    ticks: usize = 0,
    percent: ?u32 = null,
    last: Status.Phase = .scanning,
    reason_buf: [64]u8 = undefined,
    reason_len: ?usize = null,

    fn reason(self: *const Uploading) []const u8 {
        return self.reason_buf[0 .. self.reason_len orelse return "none"];
    }

    fn failed(context: *anyopaque, said: []const u8) void {
        const self: *Uploading = @ptrCast(@alignCast(context));
        @memcpy(self.reason_buf[0..said.len], said);
        self.reason_len = said.len;
    }

    fn paint(context: *anyopaque, status: Status) void {
        const self: *Uploading = @ptrCast(@alignCast(context));
        self.last = status.phase;
        if (status.phase != .uploading) return;
        self.count += 1;
        self.ticks = status.tick;
        self.percent = status.percent();
    }
};

test "an upload to a phone is shown as it arrives, then recorded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var record_unsaved = false;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Half of the 42 bytes are there until the third look has been answered.
    var tool: StandIn = try .init("adb",
        \\case "$*" in
        \\  *" stat "*) echo 21; echo look >>"$STAND_IN/looks" ;;
        \\  *" push "*) until [ -e "$STAND_IN/looks" ] && [ $(wc -l <"$STAND_IN/looks") -ge 3 ]; do sleep 0.01; done
        \\    : >"$STAND_IN/arrived" ;;
        \\  *sha256sum*) [ -e "$STAND_IN/arrived" ] || exit 1
        \\    for i in 1 2 3 4 5 6 7 8; do printf abababab; done; echo "  $5" ;;
        \\esac
    );
    defer tool.deinit();
    const adb: android.Adb = .{ .query_ms = 5000, .hash_ms = 5000, .upload_idle_ms = 5000, .upload_look_ms = 10, .environ_map = &tool.environ };
    var shown: Uploading = .{};
    const reporter: Reporter = .{ .ctx = &shown, .paint = Uploading.paint };
    const remote = try prepareAndroid(gpa, arena, io, adb, "/workspace", tool.dir, "test0001", sample_model, @splat(0xab), reporter, &record_unsaved);
    try std.testing.expect(std.mem.endsWith(u8, remote, "/models/abababababab/Demo-1B-Q4_0.gguf"));
    // Once before the first look, then at each.
    try std.testing.expect(shown.ticks >= 2 and shown.count == shown.ticks + 1);
    try std.testing.expectEqual(@as(?u32, 50), shown.percent);
    try std.testing.expectEqual(Status.Phase.verifying, shown.last);
    try std.testing.expectEqual(@as(usize, 1), try tool.calls("shell mv "));
    try std.testing.expectEqual(@as(usize, 0), try tool.calls("shell rm "));
    var recorded = try loadCache(gpa, io, try cachePath(arena, tool.dir));
    defer deinitCache(gpa, &recorded);
    try std.testing.expect(!record_unsaved);
    try std.testing.expect(cacheContains(recorded.items, "test0001", "ab" ** 32, remote, sample_model.size_bytes));
    try tool.expectNothingLeft();
}

test "an upload that a phone does not get into place is not left there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var record_unsaved = false;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    // The file the upload is sent to is "upload" here, and `rm` takes it away.
    var tool: StandIn = try .init("adb",
        \\case "$STAND_IN_FAILS $*" in
        \\  *" push "*) : >"$STAND_IN/upload"; case $STAND_IN_FAILS in *push*) printf 'adb: slow\nadb: \033[2Joffline\n' >&2; exit 1 ;; esac ;;
        \\  *" shell rm -f "*/Demo-1B-Q4_0.gguf.upload) rm "$STAND_IN/upload"; case $STAND_IN_FAILS in *rm*) echo 'rm: denied' >&2; exit 1 ;; esac ;;
        \\  hash*sha256sum*.upload) exit 1 ;;
        \\  digest*sha256sum*.upload) for i in 1 2 3 4 5 6 7 8; do printf cdcdcdcd; done; echo "  $5" ;;
        \\  *sha256sum*.upload) for i in 1 2 3 4 5 6 7 8; do printf abababab; done; echo "  $5" ;;
        \\  *sha256sum*) exit 1 ;;
        \\  mv*" shell mv "*) echo 'mv: denied' >&2; exit 1 ;;
        \\esac
    );
    defer tool.deinit();
    const adb: android.Adb = .{ .query_ms = 5000, .hash_ms = 5000, .upload_idle_ms = 5000, .upload_look_ms = 5000, .environ_map = &tool.environ };
    const Case = struct { fails: []const u8, expected: anyerror, reason: ?[]const u8 = null };
    for ([_]Case{
        .{ .fails = "push", .expected = error.AdbCommandFailed, .reason = "adb: \x1b[2Joffline" },
        .{ .fails = "hash", .expected = error.RemoteHashFailed },
        .{ .fails = "digest", .expected = error.UploadChecksumMismatch },
        .{ .fails = "mv", .expected = error.AdbCommandFailed, .reason = "mv: denied" },
        // What went wrong first is what is returned.
        .{ .fails = "digest-and-rm", .expected = error.UploadChecksumMismatch },
    }, 1..) |case, removals| {
        try tool.environ.put("STAND_IN_FAILS", case.fails);
        var shown: Uploading = .{};
        const reporter: Reporter = .{ .ctx = &shown, .paint = Uploading.paint, .failed = Uploading.failed };
        try std.testing.expectError(case.expected, prepareAndroid(gpa, arena_state.allocator(), io, adb, "/workspace", tool.dir, "test0001", sample_model, @splat(0xab), reporter, &record_unsaved));
        try std.testing.expectEqualStrings(case.reason orelse "none", shown.reason());
        try std.testing.expectEqual(removals, try tool.calls("shell rm -f "));
        try std.testing.expectError(error.FileNotFound, tool.tmp.dir.access(io, "upload", .{}));
    }
    try tool.expectNothingLeft();
}

test "an upload is removed when its sync is cancelled or out of memory" {
    const failing_io = @import("failing_io.zig");
    const gpa = std.testing.allocator;
    var record_unsaved = false;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    inline for (.{ error.OutOfMemory, error.Canceled }) |failure| {
        // The directory is made, the model is not there, and the upload
        // arrives. Asking for its digest fails.
        const io = failing_io.spawnAfter(&.{ "exit 0", "exit 1", "exit 0" }, failure);
        try std.testing.expectError(failure, prepareAndroid(gpa, arena_state.allocator(), io, .{}, "/workspace", "/nonexistent-zzzbench", "test0001", sample_model, @splat(0xab), null, &record_unsaved));
        try std.testing.expect(std.mem.indexOf(u8, failing_io.lastCommand(), " shell rm -f ") != null);
        try std.testing.expect(std.mem.endsWith(u8, failing_io.lastCommand(), "/models/abababababab/Demo-1B-Q4_0.gguf.upload"));
    }
}

test "an ssh target syncs to its endpoint; without one it is refused before a transfer" {
    const model: catalog.Model = .{
        .path = "/nonexistent/Qwen3-0.6B-Q4_0.gguf",
        .name = "Qwen3 0.6B",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    };
    // No endpoint, a bare host, a relative directory: none of them is
    // hashed, contacted, or written to the cache.
    for ([_][]const u8{ "", "ssh:pi", "ssh:pi:srv/zzz" }) |endpoint| {
        try std.testing.expectError(error.SshTargetMalformed, prepare(
            std.testing.allocator,
            std.testing.allocator,
            std.testing.io,
            "/workspace",
            "/nonexistent-cache",
            &.{.{ .kind = .ssh, .id = "ssh:pi", .endpoint = endpoint }},
            model,
            null,
        ));
    }
}

test "a sync leaves its caller the remote path and nothing else" {
    const failing_io = @import("failing_io.zig");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const local = try std.fs.path.join(gpa, &.{ root, "Demo-1B-Q4_0.gguf" });
    defer gpa.free(local);
    var model = sample_model;
    model.path = local;
    model.size_bytes = "abc".len;
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});

    // SHA-256 of "abc", from FIPS 180-2.
    const hashed = "echo 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  -'";
    const slot = "printf '" ++ ssh_store.marker ++ "\\n/srv/zzz/models/ba7816bf8f01/Demo-1B-Q4_0.gguf\\n3\\n/dev/sda1 9 1 8 1%% /srv\\n'";
    const target: Target = .{ .kind = .ssh, .id = "ssh:board", .endpoint = "ssh:board:/srv/zzz" };
    var kept: std.testing.FailingAllocator = .init(gpa, .{});
    // Hashed on the host the first time, taken from the cache the second.
    inline for (.{ &.{ slot, hashed }, &.{slot} }) |answers| {
        kept.allocated_bytes = 0;
        const answered = failing_io.spawnAfter(answers, error.FileNotFound);
        const prepared = try prepare(gpa, kept.allocator(), answered, "/workspace", root, &.{ .{ .kind = .host }, target }, model, null);
        defer kept.allocator().free(prepared.paths[1]);
        try std.testing.expectEqual(@as(usize, 2), prepared.len);
        // This machine opens the model where it is.
        try std.testing.expectEqual(local.ptr, prepared.paths[0].ptr);
        try std.testing.expectEqualStrings("/srv/zzz/models/ba7816bf8f01/Demo-1B-Q4_0.gguf", prepared.paths[1]);
        try std.testing.expectEqual(prepared.paths[1].len, kept.allocated_bytes);
    }
}

test "a model that is in place is used though the upload record cannot be saved" {
    const failing_io = @import("failing_io.zig");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = "abc" });
    var model = sample_model;
    model.path = try tmp.dir.realPathFileAlloc(io, "Demo-1B-Q4_0.gguf", arena);
    model.size_bytes = "abc".len;
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});

    // SHA-256 of "abc", from FIPS 180-2.
    const hashed = "echo 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  -'";
    const slot = "printf '" ++ ssh_store.marker ++ "\\n/srv/zzz/models/ba7816bf8f01/Demo-1B-Q4_0.gguf\\n3\\n/dev/sda1 9 1 8 1%% /srv\\n'";
    const phone: Target = .{ .kind = .android, .id = "test0001" };
    const board: Target = .{ .kind = .ssh, .id = "ssh:example-pi", .endpoint = "ssh:example-pi:/srv/zzz" };
    // Every device has the model. The record would be under a file, where no
    // directory can be.
    const cache_root = model.path;
    const said = try std.fmt.allocPrint(arena, "zzzbench: the upload record {s}/zzzbench/pushed.json could not be saved: NotDir; the next run verifies by checksum\n", .{cache_root});
    inline for (.{ &.{phone}, &.{board}, &.{ phone, board, phone } }, .{
        &.{ "exit 0", hashed },
        &.{ slot, hashed },
        &.{ "exit 0", hashed, slot, hashed, "exit 0", hashed },
    }) |targets, answers| {
        var stderr: stand_in.Stderr = try .begin();
        defer stderr.deinit();
        const prepared = try prepare(gpa, arena, failing_io.spawnAfter(answers, error.FileNotFound), "/workspace", cache_root, targets, model, null);
        // Once, however many devices there are.
        try std.testing.expectEqualStrings(said, try stderr.take());
        try std.testing.expectEqual(@as(usize, targets.len), prepared.len);
        for (prepared.paths[0..prepared.len]) |path| try std.testing.expect(std.mem.endsWith(u8, path, "/models/ba7816bf8f01/Demo-1B-Q4_0.gguf"));
    }
}

test "unsafe model basenames do not reach the Android shell" {
    try std.testing.expectEqualStrings("Qwen-Q4_0.gguf", safeBasename("Qwen-Q4_0.gguf"));
    try std.testing.expectEqualStrings("model.gguf", safeBasename("model;reboot.gguf"));
}

/// Parent of the `zzzbench/` cache directory, which records models already
/// pushed to devices. Follows XDG; without `HOME` it falls back to `./.cache`.
/// A path from `XDG_CACHE_HOME` is `environ`'s, any other `arena`'s.
pub fn cacheRoot(
    arena: std.mem.Allocator,
    workspace_path: []const u8,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (environ.get("XDG_CACHE_HOME")) |path| return path;
    if (environ.get("HOME")) |home| return std.fs.path.join(arena, &.{ home, ".cache" });
    return std.fs.path.join(arena, &.{ workspace_path, ".cache" });
}
