//! Linux preparation over SSH: stage the probe and engine in this
//! workspace's directory on the host (`ssh_store`), verified by SHA-256,
//! and check the engine is one the host's CPU runs.
//!
//! Nothing is left running. Every dashboard connection starts its own probe
//! session (`ssh_transport.connect`), so there is no daemon to adopt, no
//! port to clear and no foreign probe to ask about — the questions most of
//! `bootstrap_android` exists to answer.

const std = @import("std");
const contract = @import("engine_contract");
const proto = @import("proto");

const bundle = @import("../bundle.zig");
const exec_client = @import("../exec_client.zig");
const failing_io = @import("../failing_io.zig");
const ssh_store = @import("../ssh_store.zig");
const ssh_transport = @import("../ssh_transport.zig");
const stand_in = @import("../stand_in.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");

/// A staged probe that answered at `endpoint`, which is the `arena`'s of
/// `prepare`.
pub const Prepared = struct {
    endpoint: []const u8,
    /// Whether anything had to be uploaded.
    bootstrapped: bool,
};

pub fn prepare(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    host: []const u8,
) !Prepared {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = try std.process.executablePath(io, &exe_buf);

    var name_buf: [ssh_store.workspace_name_len]u8 = undefined;
    var command_buf: [1024]u8 = undefined;
    const command = try queryCommand(&command_buf, ssh_store.workspaceDirName(workspace_path, &name_buf));
    const query = try ssh_store.runReported(gpa, io, host, command, .{ .timeout_s = ssh_store.query_timeout_s });
    defer query.deinit(gpa);
    if (!query.succeeded()) return ssh_store.remoteFailure(host, "inspecting the workspace", query);
    const state = parseQuery(query.stdout) catch |err| {
        if (err == error.SshShellOutput) tty.diag(
            "zzzbench: {f}: its shell prints text before running a command (a login script writing to stdout); " ++
                "the probe's stream needs a quiet non-interactive shell, as scp and rsync do\n",
            .{tty.safe(host)},
        ) else tty.diag("zzzbench: {f}: unexpected reply while inspecting the workspace\n", .{tty.safe(host)});
        return err;
    };
    if (!std.mem.eql(u8, state.machine, "aarch64")) {
        tty.diag("zzzbench: {f}: {f} hosts are not supported; the bundle carries aarch64 binaries\n", .{ tty.safe(host), tty.safe(state.machine) });
        return error.UnsupportedLinuxArchitecture;
    }

    // Unknown CPU features select the baseline; never guess up.
    const tier = bundle.deviceTier(state.cpuinfo);
    const probe_path = try bundle.supplied(gpa, io, exe_buf[0..exe_len], .probe, tier, bundle.linux_overrides);
    defer gpa.free(probe_path);
    const engine_path = try bundle.supplied(gpa, io, exe_buf[0..exe_len], .engine, tier, bundle.linux_overrides);
    defer gpa.free(engine_path);

    // A changed file arrives as a candidate beside the live one and is
    // checked there. Only candidates that pass are renamed over the live
    // files, so a bad override never breaks a workspace that manual
    // endpoints and other sessions are using. Candidate names carry a
    // random tag per setup: two benches preparing the same host, from this
    // machine or another, check and promote only what each uploaded.
    var tag_bytes: [8]u8 = undefined;
    io.random(&tag_bytes);
    const tag = std.fmt.bytesToHex(tag_bytes, .lower);
    var probe_candidate_buf: [48]u8 = undefined;
    var engine_candidate_buf: [48]u8 = undefined;
    const files = [_]Staged{
        .{
            .name = "zzzprobe",
            .candidate = try std.fmt.bufPrint(&probe_candidate_buf, ".zzzprobe.candidate.{s}", .{&tag}),
            .local = probe_path,
            .current = state.probe,
        },
        .{
            .name = "zzz",
            .candidate = try std.fmt.bufPrint(&engine_candidate_buf, ".zzz.candidate.{s}", .{&tag}),
            .local = engine_path,
            .current = state.engine,
        },
    };
    var changed: [files.len]bool = @splat(false);
    errdefer discardCandidates(gpa, io, host, state.dir, &files, &changed);
    for (files, &changed) |file, *is_changed| {
        const expected = try bundle.sha256File(io, file.local);
        if (file.current) |current| {
            if (std.mem.eql(u8, &current, &expected)) continue;
        }
        // Verified on arrival, and renamed to the candidate only then: an
        // interrupted or corrupted upload leaves no candidate behind.
        try ssh_store.stage(gpa, io, host, state.dir, file.candidate, file.local, expected, .executable, null, .{});
        is_changed.* = true;
    }

    const engine_name = files[1].checked(changed[1]);
    try checkEngine(gpa, io, host, state.dir, engine_name, tier);
    try checkProbe(gpa, io, host, state.dir, files[0].checked(changed[0]), engine_name);
    try promote(gpa, io, host, state.dir, &files, &changed);
    const uploaded = changed[0] or changed[1];

    const endpoint = try std.fmt.allocPrint(arena, "{s}{s}:{s}", .{ ssh_transport.prefix, host, state.dir });
    // The same path the dashboard takes next: a session from the staged
    // files that answers Hello.
    if (wire.probeHello(endpoint) == null) {
        tty.diag(
            "zzzbench: {f}: the staged probe did not answer; `ssh {f} {f}/zzzprobe --stdio` shows its error\n",
            .{ tty.safe(host), tty.safe(host), tty.safe(state.dir) },
        );
        return error.SshProbeNoHello;
    }
    return .{ .endpoint = endpoint, .bootstrapped = uploaded };
}

const Staged = struct {
    name: []const u8,
    /// Where a changed file waits, beside `name`, until it is checked.
    candidate: []const u8,
    local: []const u8,
    current: ?[32]u8,

    /// The file to check: the candidate when one was uploaded.
    fn checked(self: Staged, changed: bool) []const u8 {
        return if (changed) self.candidate else self.name;
    }
};

/// One round trip: where the workspace directory is, what the machine is,
/// the digests of whatever is already staged, then `/proc/cpuinfo`.
///
/// It also links `llamacpp` to `~/llama.cpp/build` when that build exists
/// and the workspace has no `llamacpp` of its own. The built-in llama.cpp
/// manifests run `{workspace}/llamacpp/bin/llama-bench`, and a per-workspace
/// hash directory is not where anyone builds llama.cpp; `~/llama.cpp/build`
/// is upstream's default, and where the host manifest looks too. An
/// existing `llamacpp` — a link to another build, say — is never replaced.
fn queryCommand(buf: []u8, dir_name: []const u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    try writer.writeAll("sh -c ");
    try ssh_transport.writeQuoted(&writer, query_script);
    try writer.writeAll(" sh ");
    try ssh_transport.writeQuoted(&writer, dir_name);
    return writer.buffered();
}

/// Candidates and uploads left by a setup that died before promotion are
/// cleared once they are an hour old; a live setup takes seconds.
const query_script = std.fmt.comptimePrint(
    \\d="${{XDG_CACHE_HOME:-$HOME/.cache}}/zzzbench/$1"
    \\find "$d" -maxdepth 1 \( -name ".*.candidate.*" -o -name ".upload.*" \) -mmin +60 -exec rm -f {{}} + 2>/dev/null
    \\printf "%s\n%s\n%s\n" {s} "$d" "$(uname -m)"
    \\if [ ! -e "$d/llamacpp" ] && [ -x "$HOME/llama.cpp/build/bin/llama-bench" ]; then
    \\  (umask 077; mkdir -p "$d") && ln -s "$HOME/llama.cpp/build" "$d/llamacpp"
    \\fi
    \\cd "$d" 2>/dev/null && for f in zzzprobe zzz; do [ -x "$f" ] && sha256sum "$f"; done 2>/dev/null
    \\echo ---
    \\cat /proc/cpuinfo
, .{ssh_store.marker});

const QueryState = struct {
    /// Absolute path of this workspace's directory on the host.
    dir: []const u8,
    machine: []const u8,
    probe: ?[32]u8 = null,
    engine: ?[32]u8 = null,
    cpuinfo: []const u8,
};

fn parseQuery(stdout: []const u8) !QueryState {
    ssh_store.expectQuietShell(stdout) catch |err| switch (err) {
        error.SshMarkerMissing => return error.SshQueryMalformed,
        error.SshShellOutput => return error.SshShellOutput,
    };
    const body = stdout[ssh_store.marker.len + 1 ..];
    const separator = std.mem.indexOf(u8, body, "\n---\n") orelse return error.SshQueryMalformed;
    var lines = std.mem.splitScalar(u8, body[0..separator], '\n');
    const dir = std.mem.trimEnd(u8, lines.next() orelse return error.SshQueryMalformed, "\r");
    const machine = std.mem.trim(u8, lines.next() orelse return error.SshQueryMalformed, " \t\r");
    // Never stage relative to wherever the remote shell happened to start.
    if (dir.len == 0 or dir[0] != '/') return error.SshQueryMalformed;
    var state: QueryState = .{ .dir = dir, .machine = machine, .cpuinfo = body[separator + "\n---\n".len ..] };
    while (lines.next()) |line| {
        // `sha256sum` prints `<64 hex>  <name>`.
        if (line.len < 66) continue;
        const digest = ssh_store.parseDigest(line) orelse continue;
        const name = std.mem.trim(u8, line[64..], " *\r");
        if (std.mem.eql(u8, name, "zzzprobe")) state.probe = digest;
        if (std.mem.eql(u8, name, "zzz")) state.engine = digest;
    }
    return state;
}

/// The staged engine must be a zzz build for aarch64 Linux whose CPU tier
/// is exactly this host's: a lower tier is refused by its own feature
/// guard on every run, a higher one dies on an illegal instruction.
fn checkEngine(gpa: std.mem.Allocator, io: std.Io, host: []const u8, dir: []const u8, name: []const u8, tier: bundle.Tier) !void {
    var command_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&command_buf);
    try ssh_transport.writeQuoted(&writer, dir);
    try writer.writeByte('/');
    try ssh_transport.writeQuoted(&writer, name);
    try writer.writeAll(" bench-info");
    const result = ssh_store.runReported(gpa, io, host, writer.buffered(), .{ .timeout_s = contract.info_timeout_s + ssh_store.query_timeout_s }) catch |err|
        return bundle.infoError(err);
    defer result.deinit(gpa);
    if (!result.succeeded()) return ssh_store.remoteFailure(host, "querying the engine", result);
    try bundle.checkInfo(gpa, result.stdout, .linux_aarch64);
    const built = bundle.engineTier(gpa, result.stdout) catch |err| {
        if (err == error.EngineTierUnknown) tty.diag(
            "zzzbench: {f}: the engine is built with i8mm but not dotprod, which matches no CPU tier, and its feature guard " ++
                "would refuse every run. Install a zzzbench bundle, or set {s} to a baseline, dotprod or i8mm+dotprod build\n",
            .{ tty.safe(host), bundle.linux_overrides.engine },
        );
        return err;
    } orelse {
        // Older builds do not say; their tier is a guess either way, and a
        // wrong one is a refused run or an illegal instruction.
        tty.diag(
            "zzzbench: {f}: the engine's bench-info does not report the CPU features it was built for (dotprod, i8mm), " ++
                "so it cannot be checked against this CPU; install a current zzzbench bundle or set {s} to a current build\n",
            .{ tty.safe(host), bundle.linux_overrides.engine },
        );
        return error.EngineTierUnknown;
    };
    if (built == tier) return;
    tty.diag(
        "zzzbench: {f}: the engine is built for {s} CPUs but this one is {s}; {s}. Install a zzzbench bundle with a {s} engine, or set {s}\n",
        .{
            tty.safe(host),
            @tagName(built),
            @tagName(tier),
            if (@intFromEnum(built) < @intFromEnum(tier))
                "its feature guard would refuse every run"
            else
                "it would stop on an illegal instruction",
            @tagName(tier),
            bundle.linux_overrides.engine,
        },
    );
    return error.EngineTierMismatch;
}

/// The staged probe must start the way every dashboard session starts it
/// (`ssh_transport.remoteCommand`: `--stdio --allow-exec --engine`), here
/// with the engine that is about to go live, and greet as a Linux probe
/// that has the engine and may execute. Its input stays open, as a
/// session's does, until the Hello is in: a probe whose input ends while
/// it checks its engine takes the bench for gone and fails (`HungUp`).
/// Then the input ends, and the probe with it.
fn checkProbe(gpa: std.mem.Allocator, io: std.Io, host: []const u8, dir: []const u8, name: []const u8, engine: []const u8) !void {
    var command_buf: [2 * std.fs.max_path_bytes + 96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&command_buf);
    try ssh_transport.writeQuoted(&writer, dir);
    try writer.writeByte('/');
    try ssh_transport.writeQuoted(&writer, name);
    try writer.writeAll(" --stdio --allow-exec --engine ");
    try ssh_transport.writeQuoted(&writer, dir);
    try writer.writeByte('/');
    try ssh_transport.writeQuoted(&writer, engine);
    const result = try ssh_store.runReported(gpa, io, host, writer.buffered(), .{
        .timeout_s = ssh_store.query_timeout_s,
        .answer_bytes = @sizeOf(proto.Hello),
    });
    defer result.deinit(gpa);
    if (!result.succeeded()) return ssh_store.remoteFailure(host, "starting the probe", result);
    if (!isSessionHello(result.stdout)) {
        tty.diag("zzzbench: {f}: the staged probe ran but did not greet as a Linux zzzprobe with its engine\n", .{tty.safe(host)});
        return error.SshProbeNoHello;
    }
}

/// A Linux probe's Hello from a session that has its engine and can
/// execute — by the same rule `compare` applies later, protocol level
/// included, so a probe promoted here is one every session can use.
fn isSessionHello(stdout: []const u8) bool {
    if (stdout.len < @sizeOf(proto.Hello)) return false;
    var hello: proto.Hello = undefined;
    @memcpy(std.mem.asBytes(&hello), stdout[0..@sizeOf(proto.Hello)]);
    return hello.magic == proto.hello_magic and hello.version == 1 and
        hello.platform == proto.platform_linux and hello.has_engine == 1 and
        exec_client.available(&hello);
}

/// Rename the checked candidates over the live files. Each rename is
/// atomic, so a session starting meanwhile opens one whole binary.
fn promote(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    dir: []const u8,
    files: []const Staged,
    changed: []const bool,
) !void {
    var command_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
    const command = try promoteCommand(&command_buf, dir, files, changed) orelse return;
    const result = try ssh_store.runReported(gpa, io, host, command, .{ .timeout_s = ssh_store.query_timeout_s });
    defer result.deinit(gpa);
    if (!result.succeeded()) return ssh_store.remoteFailure(host, "installing the checked binaries", result);
}

/// Best effort, on the way out of a failed setup: the live files were
/// never touched, and a candidate left behind is replaced by the next
/// upload anyway.
fn discardCandidates(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    dir: []const u8,
    files: []const Staged,
    changed: []const bool,
) void {
    var command_buf: [std.fs.max_path_bytes + 256]u8 = undefined;
    const command = (discardCommand(&command_buf, dir, files, changed) catch return) orelse return;
    const result = ssh_transport.run(gpa, io, host, command, .{ .timeout_s = ssh_store.query_timeout_s }) catch return;
    result.deinit(gpa);
}

/// `mv -f CANDIDATE NAME` for each changed file, in `dir`; null when
/// nothing changed. The renames run under a lock on the workspace, where
/// `flock` exists, so two setups promoting at once cannot interleave
/// their files into a pair neither one checked.
fn promoteCommand(buf: []u8, dir: []const u8, files: []const Staged, changed: []const bool) !?[]const u8 {
    return pairsCommand(buf, "cd \"$1\" || exit 2; shift; " ++
        "exec 9>.promote.lock && { ! command -v flock >/dev/null || flock -w 60 9; } || exit 2; " ++
        "while [ $# -gt 0 ]; do mv -f \"$1\" \"$2\" || exit 2; shift 2; done", dir, files, changed, true);
}

fn discardCommand(buf: []u8, dir: []const u8, files: []const Staged, changed: []const bool) !?[]const u8 {
    return pairsCommand(buf, "cd \"$1\" || exit 0; shift; rm -f -- \"$@\"", dir, files, changed, false);
}

fn pairsCommand(
    buf: []u8,
    comptime script: []const u8,
    dir: []const u8,
    files: []const Staged,
    changed: []const bool,
    with_names: bool,
) !?[]const u8 {
    for (changed) |is_changed| {
        if (is_changed) break;
    } else return null;
    var writer: std.Io.Writer = .fixed(buf);
    try writer.writeAll("sh -c ");
    try ssh_transport.writeQuoted(&writer, script);
    try writer.writeAll(" sh ");
    try ssh_transport.writeQuoted(&writer, dir);
    for (files, changed) |file, is_changed| {
        if (!is_changed) continue;
        try writer.writeByte(' ');
        try ssh_transport.writeQuoted(&writer, file.candidate);
        if (with_names) {
            try writer.writeByte(' ');
            try ssh_transport.writeQuoted(&writer, file.name);
        }
    }
    return writer.buffered();
}

test "the workspace query reads the directory, staged digests and CPU features" {
    const probe_hex = "a" ** 64;
    const engine_hex = "b" ** 64;
    const state = try parseQuery(
        ssh_store.marker ++ "\n" ++
            "/home/bench/.cache/zzzbench/zzz-1a2b3c4d5e6f\n" ++
            "aarch64\n" ++
            probe_hex ++ "  zzzprobe\n" ++
            engine_hex ++ "  zzz\n" ++
            "---\n" ++
            "processor\t: 0\nFeatures\t: fp asimd asimddp\n",
    );
    try std.testing.expectEqualStrings("/home/bench/.cache/zzzbench/zzz-1a2b3c4d5e6f", state.dir);
    try std.testing.expectEqualStrings("aarch64", state.machine);
    try std.testing.expectEqual(@as(u8, 0xaa), state.probe.?[0]);
    try std.testing.expectEqual(@as(u8, 0xbb), state.engine.?[31]);
    try std.testing.expectEqual(bundle.Tier.dotprod, bundle.deviceTier(state.cpuinfo));
}

test "a host that is no aarch64 is refused, and what it calls itself cannot drive the terminal" {
    const io = failing_io.spawnAfter(&.{
        "printf '" ++ ssh_store.marker ++ "\\n/srv/zzz\\n\\033[2J\\033]0;mine\\007x86_64\\n---\\n'",
    }, error.SystemResources);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    var stderr: stand_in.Stderr = try .begin();
    defer stderr.deinit();
    const prepared = prepare(std.testing.allocator, arena.allocator(), io, "/workspace", "bench-host");
    const said = try stderr.take();
    try std.testing.expectError(error.UnsupportedLinuxArchitecture, prepared);
    try std.testing.expectEqualStrings(
        "zzzbench: bench-host: ?[2J?]0;mine?x86_64 hosts are not supported; the bundle carries aarch64 binaries\n",
        said,
    );
}

test "a fresh workspace has nothing staged, and a relative directory is refused" {
    const fresh = try parseQuery(ssh_store.marker ++ "\n/home/pi/.cache/zzzbench/zzz-000000000000\naarch64\n---\nFeatures : fp\n");
    try std.testing.expect(fresh.probe == null and fresh.engine == null);
    try std.testing.expectError(error.SshQueryMalformed, parseQuery(ssh_store.marker ++ "\n.cache/zzzbench/zzz-0\naarch64\n---\n"));
    try std.testing.expectError(error.SshQueryMalformed, parseQuery(ssh_store.marker ++ "\n/home/pi\naarch64\n"));
    try std.testing.expectError(error.SshQueryMalformed, parseQuery("/home/pi\naarch64\n---\n"));
    // A login script's output ahead of the reply is named, not read past:
    // the probe session that follows could not skip it.
    try std.testing.expectError(error.SshShellOutput, parseQuery("motd line\n" ++ ssh_store.marker ++ "\n/home/pi\naarch64\n---\n"));
}

test "a staged probe counts only if it greets as a session-ready Linux probe" {
    const ready: proto.Hello = .{
        .platform = proto.platform_linux,
        .has_engine = 1,
        .capabilities = proto.capability_exec,
    };
    // Telemetry may follow the Hello before the probe sees end of input.
    var stream: [@sizeOf(proto.Hello) + 8]u8 = undefined;
    @memcpy(stream[0..@sizeOf(proto.Hello)], std.mem.asBytes(&ready));
    @memset(stream[@sizeOf(proto.Hello)..], 0xab);
    try std.testing.expect(isSessionHello(&stream));
    try std.testing.expect(!isSessionHello(stream[0 .. @sizeOf(proto.Hello) - 1]));

    var hello = ready;
    hello.platform = proto.platform_android;
    try std.testing.expect(!isSessionHello(std.mem.asBytes(&hello)));
    hello = ready;
    hello.magic = 0;
    try std.testing.expect(!isSessionHello(std.mem.asBytes(&hello)));
    // A probe that ignored `--engine` or `--allow-exec` fails the dashboard.
    hello = ready;
    hello.has_engine = 0;
    try std.testing.expect(!isSessionHello(std.mem.asBytes(&hello)));
    hello = ready;
    hello.capabilities = 0;
    try std.testing.expect(!isSessionHello(std.mem.asBytes(&hello)));
    // The exec capability on a protocol too old for exec frames is no use.
    hello = ready;
    hello.proto_version = proto.exec_min_version - 1;
    try std.testing.expect(!isSessionHello(std.mem.asBytes(&hello)));
}

test "only changed files are promoted, each candidate over its live name" {
    const files = [_]Staged{
        .{ .name = "zzzprobe", .candidate = ".zzzprobe.candidate", .local = "", .current = null },
        .{ .name = "zzz", .candidate = ".zzz.candidate", .local = "", .current = null },
    };
    var buf: [512]u8 = undefined;
    try std.testing.expect(try promoteCommand(&buf, "/srv/zzz", &files, &.{ false, false }) == null);
    const engine_only = (try promoteCommand(&buf, "/srv/zzz", &files, &.{ false, true })).?;
    try std.testing.expect(std.mem.endsWith(u8, engine_only, " sh '/srv/zzz' '.zzz.candidate' 'zzz'"));
    try std.testing.expect(std.mem.indexOf(u8, engine_only, "zzzprobe") == null);
    const discard = (try discardCommand(&buf, "/srv/zzz", &files, &.{ true, true })).?;
    try std.testing.expect(std.mem.endsWith(u8, discard, " sh '/srv/zzz' '.zzzprobe.candidate' '.zzz.candidate'"));
}

test "the workspace query passes the directory name as its one argument" {
    var buf: [1024]u8 = undefined;
    const query = try queryCommand(&buf, "zzz-1a2b3c4d5e6f");
    try std.testing.expect(std.mem.startsWith(u8, query, "sh -c '"));
    try std.testing.expect(std.mem.endsWith(u8, query, "' sh 'zzz-1a2b3c4d5e6f'"));
}
