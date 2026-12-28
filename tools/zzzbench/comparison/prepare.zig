//! From a request to a comparison ready to run: the engines it names, the
//! model, the device it reaches them on, and the digests that identify both.
//!
//! Only `prepareComparison` reads the command line's options here.

const std = @import("std");
const engine_contract = @import("engine_contract");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");

const bundle = @import("../bundle.zig");
const cli = @import("../cli.zig");
const bootstrap_android = @import("../discovery/bootstrap_android.zig");
const discovery_setup = @import("../discovery/setup.zig");
const engine_command = @import("../engine_command.zig");
const engine_manifest = @import("../engine_manifest.zig");
const engine_registry = @import("../engine_registry.zig");
const exec_client = @import("../exec_client.zig");
const model_catalog = @import("../model_catalog.zig");
const model_sync = @import("../model_sync.zig");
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

/// Everything a comparison needs, resolved and connected, for the headless
/// `compare` and the dashboard's `--vs` alike.
///
/// Owns the connection. The rest belongs to the arena it was prepared with or
/// borrows from the options, and both must outlive it.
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

    /// The receipt of this comparison, its plan already in it. What of that
    /// could not be saved is said on stderr now, while a long run can still be
    /// called off, and again by the caller beside the numbers.
    pub fn startReceipt(self: *const PreparedComparison, gpa: std.mem.Allocator, io: std.Io) !receipt_mod.Receipt {
        var receipt: receipt_mod.Receipt = try .create(gpa, io, self.receipt_root, self.stamp, self.plan.run_id, self.engine_ids);
        errdefer receipt.deinit();
        try receipt.writePlan(self.plan, self.sources);
        tty.diag("{f}", .{std.fmt.alt(receipt, .writeLost)});
        return receipt;
    }
};

/// The caller owns what is returned and releases it with `deinit`. `arena` and
/// the strings of `opts` must outlive it. An error that only this module has a
/// name for has been explained on stderr; `compare_command` names the others.
pub fn prepareComparison(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    workspace_path: []const u8,
    opts: cli.Comparison,
) !PreparedComparison {
    var diagnostic: engine_manifest.Diagnostic = .{};
    const manifests = engine_registry.load(gpa, arena, io, .{
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
        .engine_dirs = opts.engine_dirs.slice(),
    }, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            engine_registry.reportError(err, diagnostic);
            return if (err == error.InvalidManifest) error.InvalidManifest else error.EnginesUnreadable;
        },
    };

    // `ssh:HOST` is staged first, as the dashboard does.
    const endpoint = try discovery_setup.resolveSshEndpoint(gpa, arena, io, workspace_path, opts.endpoint);
    var hello_buf: [@sizeOf(proto.Hello)]u8 align(@alignOf(proto.Hello)) = undefined;
    const fd = wire.connectAndReadHello(endpoint, &hello_buf) catch |err| {
        tty.diag(
            "zzzbench compare: no probe at {f} ({s})\n",
            .{ tty.safe(endpoint), @errorName(err) },
        );
        return error.ProbeUnavailable;
    };
    // The caller closes it, with what is returned.
    errdefer net.close(fd);
    var connection: exec_client.Connection = .{ .fd = fd };
    const hello: *const proto.Hello = @ptrCast(@alignCast(&hello_buf));

    if (!exec_client.available(hello)) {
        tty.diag(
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
        tty.diag("zzzbench compare: this probe predates heartbeats, so its run would outlive this bench if it vanished; " ++
            "a bare ssh:HOST stages a current one\n", .{});
    }

    // Which of a manifest's android, linux or host paths apply.
    const platform: engine_manifest.Platform = switch (wire.probePlatform(hello)) {
        .android => .android,
        .linux => .linux,
        .darwin, .unknown => .host,
    };

    // The probe opens the model in a working directory of its own, so a
    // relative `--model` is made absolute here, and the file this process
    // hashes is the one the engines read. A path on another device stays.
    var model_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const model_path = if (platform == .host) resolved: {
        const length = std.Io.Dir.cwd().realPathFile(io, opts.model, &model_path_buf) catch |err| {
            tty.diag(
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

    const policy = policyOf(opts);
    const arms = try arena.alloc(plan_mod.ArmPlan, 1 + opts.comparators.len);
    const sources = try arena.alloc([]const u8, arms.len);
    const engine_ids = try arena.alloc([]const u8, arms.len);
    // Every ratio is against the first. `cli.parse` has refused the baseline
    // and duplicates among the rest.
    engine_ids[0] = cli.baseline_engine_id;
    @memcpy(engine_ids[1..], opts.comparators.slice());
    for (arms, sources, engine_ids) |*arm, *source, id| {
        const manifest = try findManifest(manifests, id, platform);
        source.* = manifest.source;
        arm.* = try planArm(arena, io, manifest, .{
            .platform = platform,
            .binary = if (platform == .host and std.mem.eql(u8, id, "zzz") and opts.engine_bin.len > 0 and
                (opts.engine_bin_override or std.mem.eql(u8, manifest.source, builtin_zzz)))
                std.Io.Dir.cwd().realPathFileAlloc(io, opts.engine_bin, arena) catch |err| return engineUnusable(opts.engine_bin, err)
            else
                null,
            .home = environ.get("HOME"),
            .model = model_path,
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .prompt = opts.workload.prompt,
            .kernel = policy.kernel.label(),
            .workspace = workspace,
        });
    }

    // Copied, like the model's path: the plan outlives `hello_buf` and
    // `model_path_buf`.
    const device_label = try arena.dupe(u8, proto.Hello.nameSlice(&hello.device_name));
    // Waiting for a busy device starts here, while the device hashes the
    // files; the comparison's runs share what is left of the limit.
    var busy_waited_ms: u64 = 0;
    const run_id = comparisonRunId();
    const telemetry_available = !std.mem.eql(u8, proto.Hello.sourceSlice(&hello.source), "synthetic");
    var model_digest_buf: [64]u8 = undefined;
    const model_digest = switch (platform) {
        .host => try arena.dupe(u8, try hostFileSha256(io, model_path, &model_digest_buf)),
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

/// What `opts` ask of every engine alike.
fn policyOf(opts: cli.Comparison) plan_mod.Policy {
    return .{
        .reps = opts.reps,
        .warmup = true,
        .stat = opts.stat,
        .threads = opts.workload.policy().threads,
        .n_prompt = opts.workload.n_prompt,
        .n_generate = opts.workload.n_generate,
        .prompt_kind = if (opts.workload.prompt.len > 0) .text else .synthetic,
        .kernel = opts.workload.kernel,
    };
}

test "a policy says whether the prompt was typed, and which kernel was asked for" {
    const typed = policyOf(.{ .model = "m", .workload = .{ .prompt = "Explain gravity", .n_prompt = 512, .kernel = .scalar } });
    try std.testing.expectEqual(null, typed.promptTokens());
    try std.testing.expectEqual(.scalar, typed.kernel);
    // An empty prompt asks for none.
    const synthetic = policyOf(.{ .model = "m", .workload = .{ .prompt = "", .n_prompt = 512 } });
    try std.testing.expectEqual(512, synthetic.promptTokens());
    try std.testing.expectEqual(.auto, synthetic.kernel);
}

/// Prepares a comparison on a probe that is not there, with the user's engines
/// under `config_home`.
fn prepareWithoutProbe(arena: std.mem.Allocator, io: std.Io, config_home: []const u8) !void {
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("XDG_CONFIG_HOME", config_home);
    const opts: cli.Comparison = .{ .endpoint = "/no-such-zzzbench-probe.sock", .model = "model.gguf" };
    if (prepareComparison(arena, arena, io, &environ, "/workspace", opts)) |_| return error.TestUnexpectedResult else |err| {
        // Past the engines, which is where this ends.
        if (err != error.ProbeUnavailable) return err;
    }
}

test "engines that cannot be read are not invalid manifests, and a passing failure keeps its name" {
    const failing_io = @import("../failing_io.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "zzzbench/engines");
    const config_home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(config_home);
    try @import("../failing_allocator.zig").checkEachInArena(prepareWithoutProbe, .{ std.testing.io, config_home });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.Canceled, prepareWithoutProbe(arena_state.allocator(), failing_io.openDir(error.Canceled), config_home));
    try std.testing.expectError(error.EnginesUnreadable, prepareWithoutProbe(arena_state.allocator(), failing_io.openDir(error.SystemResources), config_home));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zzzbench/engines/broken.toml", .data = "schema = 2\n" });
    try std.testing.expectError(error.InvalidManifest, prepareWithoutProbe(arena_state.allocator(), std.testing.io, config_home));
}

/// Whether this comparison's repetitions can be voided by the device's state,
/// which takes a Linux device whose probe reports it. One with an older probe
/// is unjudged, not clean.
fn conditionsFor(platform: engine_manifest.Platform, hello: *const proto.Hello) plan_mod.Conditions {
    if (platform != .linux) return .unjudged;
    if (hello.capabilities & proto.capability_device_conditions == 0) {
        tty.diag("zzzbench compare: this probe predates device-condition reports, so throttling and swap are not judged; " ++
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
    const model = model_catalog.inspect(arena, wanted, .config) catch |err| return ownFailure(err) orelse wanted;
    const cache_root = try model_sync.cacheRoot(arena, workspace_path, environ);
    const targets = [_]model_sync.Target{.{ .kind = .ssh, .endpoint = endpoint }};
    var log: SyncPhaseLog = .{};
    const prepared = try model_sync.prepare(gpa, arena, io, workspace_path, cache_root, &targets, model, log.reporter());
    return prepared.paths[0];
}

test "a local model this computer has no room to read is not a path on the device" {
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
    {
        // Nor is one there was no descriptor to open it with.
        const limits = try std.posix.getrlimit(.NOFILE);
        try std.posix.setrlimit(.NOFILE, .{ .cur = 0, .max = limits.max });
        const result = sshComparisonModel(gpa, arena_state.allocator(), io, &environ, "/workspace", "ssh:example-pi", path);
        try std.posix.setrlimit(.NOFILE, limits);
        try std.testing.expectError(error.ProcessFdQuotaExceeded, result);
    }
    const remote = "/srv/models/Demo-1B-Q4_0.gguf";
    try std.testing.expectEqualStrings(remote, try sshComparisonModel(gpa, arena_state.allocator(), io, &environ, "/workspace", "ssh:example-pi", remote));
}

/// One stderr line for each phase a headless `compare`'s model sync goes
/// through.
const SyncPhaseLog = struct {
    last: ?model_sync.Status.Phase = null,

    fn reporter(self: *SyncPhaseLog) model_sync.Reporter {
        return .{ .ctx = self, .paint = paint };
    }

    fn paint(ctx: *anyopaque, status: model_sync.Status) void {
        const self: *SyncPhaseLog = @ptrCast(@alignCast(ctx));
        if (self.last == status.phase) return;
        self.last = status.phase;
        tty.diag("zzzbench compare: {f} — {s} ({d} MiB)\n", .{ tty.safe(status.model), status.phase.label(), status.total_bytes >> 20 });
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
            tty.diag("zzzbench compare: could not hash files on the device ({s}); the receipt records them as unknown\n", .{@errorName(err)});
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

/// The manifest `id` names, which still borrows from the list, or an error once
/// stderr says why it cannot run.
pub fn findManifest(
    manifests: []const engine_manifest.Manifest,
    id: []const u8,
    platform: engine_manifest.Platform,
) !engine_manifest.Manifest {
    const manifest = for (manifests) |manifest| {
        if (std.mem.eql(u8, manifest.id, id)) break manifest;
    } else {
        tty.diag(
            "zzzbench compare: no engine manifest with id '{f}'. See `zzzbench engines`.\n",
            .{tty.safe(id)},
        );
        return error.UnknownEngine;
    };
    if (!manifest.available(platform)) {
        tty.diag(
            "zzzbench compare: engine '{s}' has no {s} binary in {f}\n",
            .{ manifest.id, @tagName(platform), tty.safe(manifest.source) },
        );
        return error.PlatformUnavailable;
    }
    return manifest;
}

/// Failures of this computer.
const OwnFailure = error{ OutOfMemory, Canceled, SystemResources, ProcessFdQuotaExceeded, SystemFdQuotaExceeded };

/// `err`, if it is this computer's: then it says nothing about the file it was
/// met with. Null for any other.
fn ownFailure(err: anyerror) ?OwnFailure {
    return switch (err) {
        error.OutOfMemory,
        error.Canceled,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => |e| e,
        else => null,
    };
}

/// What `err`, met with the zzz engine at `path`, ends the comparison with.
/// Says on stderr which engine it was, unless this computer is to blame.
fn engineUnusable(path: []const u8, err: anyerror) (OwnFailure || error{EngineUnusable}) {
    if (ownFailure(err)) |own| return own;
    tty.diag(
        "zzzbench compare: engine '{f}' cannot be used: {s}; check --engine-bin or ZZZBENCH_ENGINE_BIN\n",
        .{ tty.safe(path), @errorName(err) },
    );
    return error.EngineUnusable;
}

/// How the engine of `manifest` runs with `options`. What is new is the
/// arena's; names are the manifest's.
pub fn planArm(
    arena: std.mem.Allocator,
    io: std.Io,
    manifest: engine_manifest.Manifest,
    options: engine_command.ResolveOptions,
) !plan_mod.ArmPlan {
    const command = engine_command.resolve(arena, manifest, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            tty.diag(
                "zzzbench compare: engine '{s}' cannot run this policy: {s}\n",
                .{ manifest.id, @errorName(err) },
            );
            return error.PolicyUnsupported;
        },
    };

    // Third-party streaming adapters may emit these frames without implementing
    // zzz's CLI. Only the bundled zzz adapter owns this identity contract.
    if (options.platform == .host and std.mem.eql(u8, manifest.source, builtin_zzz)) {
        engine_contract.check(arena, io, command.argv[0]) catch |err| return engineUnusable(command.argv[0], err);
    }

    // Only of a file on this host. The path alone would not tell which build
    // of the engine ran.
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
        .binary_sha256 = if (options.platform == .host) try hostFileSha256(io, command.argv[0], digest_buf) else "",
    };
}

test "a digest is unknown for a file that cannot be read, not for a failure of this computer" {
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: engine_manifest.Diagnostic = .{};
    const manifests = try engine_registry.loadBuiltins(arena, &diagnostic);
    const manifest = try findManifest(manifests, "llamacpp", .host);
    const options: engine_command.ResolveOptions = .{ .platform = .host, .home = "/home/bench", .model = "model.gguf" };
    inline for (.{ error.FileNotFound, error.AccessDenied }) |unreadable| {
        const arm = try planArm(arena, failing_io.openFile(unreadable), manifest, options);
        try std.testing.expectEqualStrings("", arm.binary_sha256);
    }
    inline for (.{ error.Canceled, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded }) |failure| {
        try std.testing.expectError(failure, planArm(arena, failing_io.openFile(failure), manifest, options));
    }
}

test "an engine is not blamed for a failure of this computer" {
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: engine_manifest.Diagnostic = .{};
    const manifest = try findManifest(try engine_registry.loadBuiltins(arena, &diagnostic), "zzz", .host);
    const options: engine_command.ResolveOptions = .{ .platform = .host, .binary = "/bench/zzz", .model = "model.gguf" };
    inline for (.{ error.Canceled, error.SystemResources }) |failure| {
        try std.testing.expectError(failure, planArm(arena, failing_io.access(failure), manifest, options));
    }
    for ([_]anyerror{ error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded }) |failure| {
        try std.testing.expectEqual(failure, @as(anyerror, engineUnusable("/bench/zzz", failure)));
    }
    try std.testing.expectError(error.EngineUnusable, planArm(arena, failing_io.access(error.AccessDenied), manifest, options));
}

/// An ID that names the receipt's directory and numbers the runs on the probe.
/// The monotonic clock is in it because two scripted comparisons can start in
/// the same second.
fn comparisonRunId() u64 {
    const seconds: u64 = @bitCast(time_compat.realtimeSeconds());
    const monotonic: u64 = @truncate(@as(u128, @bitCast(time_compat.nanoTimestamp())));
    return ((seconds & 0xFFFF_FFFF) << 20) | (monotonic % (1 << 20));
}

/// Digest of a file on this computer, empty if it cannot be read: unknown,
/// not the digest of something else. The files of a phone or a Linux host
/// are hashed there, by `deviceDigests`.
fn hostFileSha256(io: std.Io, path: []const u8, out: *[64]u8) ![]const u8 {
    const digest = bundle.sha256File(io, path) catch |err| return ownFailure(err) orelse "";
    out.* = std.fmt.bytesToHex(digest, .lower);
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
