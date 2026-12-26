//! From a request to a comparison ready to run: the engines it names, the
//! model, the device it reaches them on, and the digests that identify both.
//!
//! Only `prepareComparison` reads the command line's options here.

const std = @import("std");
const engine_contract = @import("engine_contract");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");

const cli = @import("../cli.zig");
const bootstrap_android = @import("../discovery/bootstrap_android.zig");
const discovery_setup = @import("../discovery/setup.zig");
const engine_command = @import("../engine_command.zig");
const engine_manifest = @import("../engine_manifest.zig");
const engine_registry = @import("../engine_registry.zig");
const exec_client = @import("../exec_client.zig");
const model_catalog = @import("../model_catalog.zig");
const model_sync = @import("../model_sync.zig");
const Peer = @import("../peer.zig").Peer;
const remote_digest = @import("../remote_digest.zig");
const ssh_store = @import("../ssh_store.zig");
const ssh_transport = @import("../ssh_transport.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");
const plan_mod = @import("plan.zig");
const ProbeTransport = @import("probe_transport.zig").ProbeTransport;
const receipt_mod = @import("receipt.zig");

/// The manifest compiled in for zzz itself.
const builtin_zzz = "builtin:zzz.toml";

/// Everything a comparison needs, resolved and connected. Shared by the
/// headless `compare` and the dashboard's `--vs`, so the two front-ends
/// differ only in what they draw — a second resolution path is a second
/// set of numbers waiting to disagree.
///
/// Owns the connection; the rest is the arena's it was prepared with.
pub const PreparedComparison = struct {
    connection: exec_client.Connection,
    telemetry_available: bool,
    /// Already spent waiting for the device, while hashing on it.
    busy_waited_ms: u64 = 0,
    plan: plan_mod.Plan,
    engine_ids: []const []const u8,
    sources: []const []const u8,
    receipt_root: []const u8,
    stamp: []const u8,

    pub fn deinit(self: *PreparedComparison) void {
        net.close(self.connection.fd);
    }

    /// Runs the plan's repetitions on the connection, which it borrows.
    pub fn transport(self: *PreparedComparison) ProbeTransport {
        return .{
            .connection = &self.connection,
            .run_id = self.plan.run_id << 8,
            .telemetry_available = self.telemetry_available,
            .busy_waited_ms = self.busy_waited_ms,
        };
    }

    /// The receipt of this comparison, its plan already in it.
    pub fn startReceipt(self: *const PreparedComparison, gpa: std.mem.Allocator, io: std.Io) !receipt_mod.Receipt {
        var receipt: receipt_mod.Receipt = try .create(gpa, io, self.receipt_root, self.stamp, self.plan.run_id, self.engine_ids);
        errdefer receipt.deinit();
        try receipt.writePlan(self.plan, self.sources);
        return receipt;
    }
};

/// The caller owns what is returned and releases it with `deinit`. `arena`
/// must outlive it. Anything wrong with the request has been explained on
/// stderr by the time it is an error; see `compare_command.reportComparisonError`.
pub fn prepareComparison(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    workspace_path: []const u8,
    opts: cli.Options,
    peers: []const Peer,
) !PreparedComparison {
    if (opts.model.len == 0) return error.ModelRequired;
    if (opts.comparator_count == 0) return error.NoComparators;

    var diagnostic: engine_manifest.Diagnostic = .{};
    const manifests = engine_registry.load(gpa, arena, io, .{
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
        .engine_dirs = opts.engine_dirs[0..opts.engine_dir_count],
    }, &diagnostic) catch |err| {
        reportEngineRegistryError(err, diagnostic);
        return error.InvalidManifest;
    };

    // `--probe` names extra peers for the dashboard. A comparison runs
    // on exactly one device, and silently benchmarking the first peer
    // instead of the endpoint the operator typed would record the run
    // against the wrong phone.
    if (peers.len > 0) {
        std.debug.print(
            "zzzbench compare: runs one device at a time — pass it as the endpoint" ++
                " (zzzbench compare {f} ...), not as --probe\n",
            .{tty.safe(peers[0].endpoint)},
        );
        return error.MultiDeviceCompare;
    }
    // `compare ssh:HOST` stages the probe and engine first, like the
    // dashboard does for a discovered host.
    const endpoint = try discovery_setup.resolveSshEndpoint(gpa, arena, io, workspace_path, opts.endpoint);
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const fd = wire.connectAndReadHello(endpoint, &hello_buf) catch |err| {
        std.debug.print(
            "zzzbench compare: no probe at {f} ({s})\n",
            .{ tty.safe(endpoint), @errorName(err) },
        );
        return error.ProbeUnavailable;
    };
    // Handed to the caller, who owns closing it: the socket has to
    // outlive this function for the run itself.
    errdefer net.close(fd);
    var connection: exec_client.Connection = .{ .fd = fd };
    const hello: *const proto.Hello = @ptrCast(@alignCast(&hello_buf));

    if (!exec_client.available(hello)) {
        std.debug.print(
            "zzzbench compare: the probe at {f} was not started with --allow-exec," ++
                " so it cannot run a comparator.\n" ++
                "  Restart it with: zzzprobe {f} --allow-exec ...\n",
            .{ tty.safe(endpoint), tty.safe(endpoint) },
        );
        return error.ExecUnavailable;
    }

    // A probe at a typed `ssh:HOST:DIR` may predate heartbeats: its run
    // goes on if this bench vanishes, until the host's TCP gives up.
    if (ssh_transport.isSsh(endpoint) and hello.capabilities & proto.capability_heartbeat == 0) {
        std.debug.print("zzzbench compare: this probe predates heartbeats, so its run would outlive this bench if it vanished; " ++
            "a bare ssh:HOST stages a current one\n", .{});
    }

    // The probe reports its operating system, which says whether the
    // manifests' android, linux or host paths apply.
    const platform: engine_manifest.Platform = switch (wire.probePlatform(hello)) {
        .android => .android,
        .linux => .linux,
        .darwin, .unknown => .host,
    };

    // A relative `--model` means one file to the bench (which hashes it)
    // and another to the probe (which opens it in its own working
    // directory). Resolve it once, here, so the digest and the engines
    // are provably talking about the same bytes. Only on the host: an
    // android path names a file this process cannot see.
    var model_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = if (platform == .host) resolved: {
        const length = std.Io.Dir.cwd().realPathFile(io, opts.model, &model_path_buf) catch |err| {
            std.debug.print(
                "zzzbench compare: --model '{f}' is not readable on this host: {s}\n",
                .{ tty.safe(opts.model), @errorName(err) },
            );
            return error.ModelUnreadable;
        };
        break :resolved try arena.dupe(u8, model_path_buf[0..length]);
    } else if (ssh_transport.isSsh(endpoint))
        try sshComparisonModel(gpa, arena, io, environ, workspace_path, endpoint, opts.model)
    else
        opts.model;

    var remote_workspace_buf: [96]u8 = undefined;
    const workspace: ?[]const u8 = switch (platform) {
        .android => bootstrap_android.remoteWorkspacePath(workspace_path, &remote_workspace_buf),
        // The remote directory is part of the endpoint; no other source
        // knows the remote home. A Linux probe reached any other way can
        // still run manifests whose `bin.linux` is absolute.
        .linux => if (ssh_transport.parse(endpoint)) |ep| ep.dir else |_| null,
        .host => workspace_path,
    };

    // One policy for every arm; only the engine differs.
    const policy: plan_mod.Policy = .{
        .reps = opts.reps,
        .warmup = true,
        .stat = opts.stat,
        .threads = opts.threads,
        .n_prompt = opts.n_prompt,
        .n_generate = opts.n_generate,
    };
    const arms = try arena.alloc(plan_mod.ArmPlan, 1 + opts.comparator_count);
    const sources = try arena.alloc([]const u8, arms.len);
    const engine_ids = try arena.alloc([]const u8, arms.len);
    // The baseline is first by construction: every ratio is against it.
    // `--vs` has already refused the baseline and duplicates at parse
    // time, so every id here is a distinct comparator.
    engine_ids[0] = cli.baseline_engine_id;
    @memcpy(engine_ids[1..], opts.comparators[0..opts.comparator_count]);
    for (arms, sources, engine_ids) |*arm, *source, id| {
        const manifest = try findManifest(manifests, id, platform);
        source.* = manifest.source;
        arm.* = try planArm(arena, io, manifest, .{
            .platform = platform,
            .binary = if (platform == .host and std.mem.eql(u8, id, "zzz") and opts.engine_bin.len > 0 and
                (opts.engine_bin_override or std.mem.eql(u8, manifest.source, builtin_zzz)))
                try std.Io.Dir.cwd().realPathFileAlloc(io, opts.engine_bin, arena)
            else
                null,
            .home = environ.get("HOME"),
            .model = model_path,
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .prompt = opts.prompt,
            .kernel = opts.kernel.label(),
            .workspace = workspace,
        });
    }

    // Duped, not borrowed: `hello_buf` and `model_path_buf` are locals
    // of this function, and the plan outlives it — the run reads both
    // while rendering and while writing the receipt. Borrowing them
    // renders as mojibake in the device row, which is how this was
    // caught.
    const device_label = try arena.dupe(u8, proto.Hello.nameSlice(&hello.device_name));
    // Waiting for a busy device starts here, while the device hashes the
    // files; the comparison's runs share what is left of the limit.
    var busy_waited_ms: u64 = 0;
    const run_id = comparisonRunId();
    const telemetry_available = !std.mem.eql(u8, proto.Hello.sourceSlice(&hello.source), "synthetic");
    var model_digest_buf: [64]u8 = undefined;
    const model_digest = switch (platform) {
        .host => try arena.dupe(u8, hostFileSha256(io, model_path, &model_digest_buf)),
        // What the engines on the device will read, hashed there. The
        // comparison's own exec runs count up from `run_id << 8`, so that
        // id itself is free.
        .android, .linux => try deviceDigests(
            gpa,
            arena,
            io,
            &connection,
            endpoint,
            run_id << 8,
            if (platform == .android) .android else .linux,
            telemetry_available,
            model_path,
            arms,
            .{ .notice = ProbeTransport.waitingNotice(&device_label), .waited_ms = &busy_waited_ms },
        ),
    };
    var stamp_buf: [32]u8 = undefined;
    const stamp = try arena.dupe(u8, formatStamp(&stamp_buf, time_compat.realtimeSeconds()));
    const receipt_root = if (environ.get("ZZZBENCH_RUNS_DIR")) |path|
        try arena.dupe(u8, path)
    else if (environ.get("XDG_STATE_HOME")) |path|
        try std.fs.path.join(arena, &.{ path, "zzzbench", "runs" })
    else if (environ.get("HOME")) |home|
        try std.fs.path.join(arena, &.{ home, ".local", "state", "zzzbench", "runs" })
    else
        try std.fs.path.join(arena, &.{ workspace_path, "zzzbench-runs" });
    return .{
        .connection = connection,
        .plan = .{
            .run_id = run_id,
            .device = device_label,
            .model_path = model_path,
            .model_sha256 = model_digest,
            .policy = policy,
            .conditions = conditionsFor(platform, hello),
            .arms = arms,
        },
        .telemetry_available = telemetry_available,
        .busy_waited_ms = busy_waited_ms,
        .engine_ids = engine_ids,
        .sources = sources,
        .receipt_root = receipt_root,
        .stamp = stamp,
    };
}

/// Whether this comparison's repetitions can be voided by the device's
/// state. A Linux device is judged on what its probe reports: firmware
/// throttle bits and swap. Android's behaviour is unchanged, and a probe
/// that predates the reports is left unjudged rather than passed as clean.
fn conditionsFor(platform: engine_manifest.Platform, hello: *const proto.Hello) plan_mod.Conditions {
    if (platform != .linux) return .unjudged;
    if (hello.capabilities & proto.capability_device_conditions == 0) {
        std.debug.print("zzzbench compare: this probe predates device-condition reports, so throttling and swap are not judged; " ++
            "a bare ssh:HOST stages a current one\n", .{});
        return .unjudged;
    }
    return .linux;
}

test "a Linux device's runs are judged only on a probe that reports conditions" {
    var hello: proto.Hello = .{};
    try std.testing.expectEqual(plan_mod.Conditions.unjudged, conditionsFor(.android, &hello));
    try std.testing.expectEqual(plan_mod.Conditions.unjudged, conditionsFor(.linux, &hello));
    hello.capabilities = proto.capability_device_conditions;
    try std.testing.expectEqual(plan_mod.Conditions.linux, conditionsFor(.linux, &hello));
    try std.testing.expectEqual(plan_mod.Conditions.unjudged, conditionsFor(.android, &hello));
}

/// `--model` for an SSH device: a GGUF this host can read is synced to the
/// endpoint's `DIR/models/` — content-addressed and verified, as the
/// dashboard does — and runs from there. Anything else is taken as a path
/// on the device.
fn sshComparisonModel(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    workspace_path: []const u8,
    endpoint: []const u8,
    wanted: []const u8,
) ![]const u8 {
    const model = model_catalog.inspect(gpa, arena, wanted, .config) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return wanted,
    };
    const cache_root = try model_sync.cacheRoot(arena, workspace_path, environ);
    const targets = [_]model_sync.Target{.{ .kind = .ssh, .endpoint = endpoint }};
    var log: SyncPhaseLog = .{};
    const prepared = try model_sync.prepare(gpa, arena, io, workspace_path, cache_root, &targets, model, log.reporter());
    return prepared.paths[0];
}

test "a local model that cannot be read for want of memory is not a path on the device" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The smallest GGUF: version 3, no tensors, no metadata.
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = "GGUF" ++ "\x03\x00\x00\x00" ++ "\x00" ** 16 });
    const path = try tmp.dir.realPathFileAlloc(io, "Demo-1B-Q4_0.gguf", gpa);
    defer gpa.free(path);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    // The path, name, quantization and architecture `inspect` copies.
    for (0..4) |fail_index| {
        var no_memory = std.testing.FailingAllocator.init(arena_state.allocator(), .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, sshComparisonModel(gpa, no_memory.allocator(), io, &environ, "/workspace", "ssh:example-pi", path));
    }
    const remote = "/srv/models/Demo-1B-Q4_0.gguf";
    try std.testing.expectEqualStrings(remote, try sshComparisonModel(gpa, arena_state.allocator(), io, &environ, "/workspace", "ssh:example-pi", remote));
}

/// Model sync for a headless `compare`: one stderr line per phase it
/// actually goes through, so an upload of several hundred MiB is not a
/// silent minute, and a model already in place does not claim one.
const SyncPhaseLog = struct {
    last: ?model_sync.Status.Phase = null,

    fn reporter(self: *SyncPhaseLog) model_sync.Reporter {
        return .{ .ctx = self, .paint = paint };
    }

    fn paint(ctx: *anyopaque, status: model_sync.Status) void {
        const self: *SyncPhaseLog = @ptrCast(@alignCast(ctx));
        if (self.last == status.phase) return;
        self.last = status.phase;
        std.debug.print("zzzbench compare: {f} — {s} ({d} MiB)\n", .{ tty.safe(status.model), status.phase.label(), status.total_bytes >> 20 });
    }
};

/// SHA-256 of the model and of every arm's executable, computed on the
/// device: over ssh for an SSH host, by the probe otherwise
/// (`remote_digest`). Fills each arm's `binary_sha256` and returns the
/// model's. A device that cannot hash leaves them empty — unknown, not the
/// digest of something else — and says so.
fn deviceDigests(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    connection: *exec_client.Connection,
    endpoint: []const u8,
    run_id: u64,
    platform: remote_digest.Platform,
    telemetry_available: bool,
    model_path: []const u8,
    arms: []plan_mod.ArmPlan,
    wait: exec_client.Wait,
) ![]const u8 {
    const paths = try arena.alloc([]const u8, arms.len + 1);
    paths[0] = model_path;
    for (arms, paths[1..]) |arm, *path| path.* = arm.argv[0];
    const hashed = if (ssh_transport.parse(endpoint)) |ep|
        ssh_store.sha256Paths(gpa, arena, io, ep.host, paths)
    else |_|
        remote_digest.hash(arena, connection, run_id, remote_digest.sha256sumPath(platform), paths, telemetry_available, wait);
    const digests = hashed catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            std.debug.print("zzzbench compare: could not hash files on the device ({s}); the receipt records them as unknown\n", .{@errorName(err)});
            return "";
        },
    };
    for (arms, digests[1..]) |*arm, digest| arm.binary_sha256 = digest;
    return digests[0];
}

test "digests missing for want of memory are not digests the device could not give" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // Fails before anything is sent, so nothing reads the connection.
    var connection: exec_client.Connection = .{ .fd = -1 };
    for (0..2) |fail_index| {
        var no_memory = std.testing.FailingAllocator.init(arena_state.allocator(), .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, deviceDigests(
            std.testing.allocator,
            no_memory.allocator(),
            std.testing.io,
            &connection,
            "/no-such-zzzbench-probe.sock",
            1,
            .android,
            false,
            "/data/local/tmp/model.gguf",
            &.{},
            .{},
        ));
    }
}

/// The manifest `id` names, or an error once stderr says why it cannot run.
pub fn findManifest(
    manifests: []const engine_manifest.Manifest,
    id: []const u8,
    platform: engine_manifest.Platform,
) !engine_manifest.Manifest {
    const manifest = for (manifests) |manifest| {
        if (std.mem.eql(u8, manifest.id, id)) break manifest;
    } else {
        std.debug.print(
            "zzzbench compare: no engine manifest with id '{f}'. See `zzzbench engines`.\n",
            .{tty.safe(id)},
        );
        return error.UnknownEngine;
    };
    if (!manifest.available(platform)) {
        std.debug.print(
            "zzzbench compare: engine '{s}' has no {s} binary in {f}\n",
            .{ manifest.id, @tagName(platform), tty.safe(manifest.source) },
        );
        return error.PlatformUnavailable;
    }
    return manifest;
}

/// How the engine of `manifest` runs with `options`. What is new is the
/// arena's; names are the manifest's.
pub fn planArm(
    arena: std.mem.Allocator,
    io: std.Io,
    manifest: engine_manifest.Manifest,
    options: engine_command.ResolveOptions,
) !plan_mod.ArmPlan {
    const command = engine_command.resolve(arena, manifest, options) catch |err| {
        std.debug.print(
            "zzzbench compare: engine '{s}' cannot run this policy: {s}\n",
            .{ manifest.id, @errorName(err) },
        );
        return err;
    };

    // Third-party streaming adapters may emit these frames without implementing
    // zzz's CLI. Only the bundled zzz adapter owns this identity contract.
    if (options.platform == .host and std.mem.eql(u8, manifest.source, builtin_zzz)) {
        try engine_contract.check(arena, io, command.argv[0]);
    }

    // What actually ran, when this host can see it. A receipt that names
    // a path proves nothing once that path has been rebuilt.
    const digest_buf = try arena.create([64]u8);
    return .{
        .profile = if (options.prompt.len != 0 or !std.mem.eql(u8, options.kernel, "auto"))
            .unverified
        else if (std.mem.eql(u8, manifest.source, builtin_zzz))
            .zzz
        else if (std.mem.eql(u8, manifest.source, "builtin:llamacpp.toml"))
            .llama_empty
        else if (std.mem.eql(u8, manifest.source, "builtin:llamacpp-depth.toml"))
            .llama_depth
        else
            .unverified,
        .id = manifest.id,
        .label = manifest.label,
        .parser = manifest.parser,
        .fidelity = manifest.fidelity,
        .metrics = manifest.metrics,
        .argv = command.argv,
        .environment = command.environment,
        .binary_sha256 = if (options.platform == .host) hostFileSha256(io, command.argv[0], digest_buf) else "",
    };
}

/// Run IDs also name the receipt directory, and whole seconds are not
/// enough to keep two scripted comparisons started in the same second
/// from writing into each other's evidence. Mixing the monotonic clock
/// in gives the sub-second entropy the wall clock does not have.
fn comparisonRunId() u64 {
    const seconds: u64 = @bitCast(time_compat.realtimeSeconds());
    const monotonic: u64 = @truncate(@as(u128, @bitCast(time_compat.nanoTimestamp())));
    return ((seconds & 0xFFFF_FFFF) << 20) | (monotonic % (1 << 20));
}

/// Digest of a file *if this host can read the path*. On Android the
/// paths name files on the device, which the host cannot hash from here;
/// those digests come from the push manifest, and reach this once
/// `compare` is given the device serial rather than a bare endpoint. An
/// empty digest is recorded as empty rather than as a hash of something
/// else.
///
/// Distinct from `model_sync`'s hashing, which interleaves progress
/// reporting for a multi-gigabyte push; this one is silent and only runs
/// on a path that is already local.
fn hostFileSha256(io: std.Io, path: []const u8, out: *[64]u8) []const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return "",
        };
        if (n == 0) break;
        hash.update(buf[0..n]);
    }
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    @memcpy(out, &hex);
    return out;
}

/// `YYYYMMDD-HHMMSS` in UTC, for a receipt directory that sorts by time.
fn formatStamp(buf: []u8, unix_seconds: i64) []const u8 {
    const seconds: u64 = @intCast(@max(unix_seconds, 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time_of_day = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        time_of_day.getHoursIntoDay(),
        time_of_day.getMinutesIntoHour(),
        time_of_day.getSecondsIntoMinute(),
    }) catch "00000000-000000";
}

pub fn reportEngineRegistryError(err: anyerror, diagnostic: engine_manifest.Diagnostic) void {
    if (err != error.InvalidManifest) {
        std.debug.print("zzzbench: engine discovery failed: {s}\n", .{@errorName(err)});
        return;
    }
    std.debug.print("zzzbench: invalid engine manifest {f}", .{tty.safe(diagnostic.source)});
    if (diagnostic.line > 0) std.debug.print(":{d}", .{diagnostic.line});
    std.debug.print(": {s}", .{diagnostic.message()});
    if (diagnostic.field.len > 0) std.debug.print(" ({f})", .{tty.safe(diagnostic.field)});
    std.debug.print("\n", .{});
}
