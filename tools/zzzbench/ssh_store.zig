//! Files the bench keeps on an SSH host.
//!
//! One directory per workspace, `${XDG_CACHE_HOME:-~/.cache}/zzzbench/
//! zzz-<hash12>/`, named like Android's `/data/local/tmp/zzz-<hash12>` so
//! two workspaces sharing a host never replace each other's files. It holds
//! the probe and engine. Models go to `models/<sha12>/<name>` beneath the
//! directory the device's endpoint names — this one, or one the operator
//! typed — content addressed by directory, so the basename the probe
//! reports in Hello stays the model's own.
//!
//! Every write here is the same move: stream the file through ssh into a
//! uniquely named temporary beside its destination, check its SHA-256 on
//! the host, and only then rename it into place. An interrupted or
//! corrupted transfer never replaces a good file, and the rename is atomic,
//! so a probe already running keeps the file it opened.

const std = @import("std");

const process = @import("process.zig");
const remote_digest = @import("remote_digest.zig");
const ssh_client = @import("ssh_client.zig");
const ssh_transport = @import("ssh_transport.zig");
const Stderr = @import("stand_in.zig").Stderr;
const tty = @import("tty.zig");

/// The first line every query prints. Anything ahead of it came from the
/// host's login scripts writing to stdout, and the probe session that
/// follows cannot skip that: its binary stream must start at byte zero.
pub const marker = "zzzbench-ssh-1";

/// The reply must open with the marker. Text before it is a login script
/// writing to stdout, which no session can carry a binary stream past;
/// scp and rsync refuse such shells for the same reason.
pub fn expectQuietShell(stdout: []const u8) error{ SshShellOutput, SshMarkerMissing }!void {
    if (std.mem.startsWith(u8, stdout, marker ++ "\n")) return;
    return if (std.mem.indexOf(u8, stdout, marker ++ "\n") != null) error.SshShellOutput else error.SshMarkerMissing;
}

/// `zzz-` and the first 12 hex digits of SHA-256(workspace path).
pub const workspace_name_len = 16;

/// The directory this workspace's files go to. Written to `out`, and borrows it.
pub fn workspaceDirName(workspace_path: []const u8, out: *[workspace_name_len]u8) []const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(workspace_path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.bufPrint(out, "zzz-{s}", .{hex[0..12]}) catch unreachable;
}

pub const Mode = enum {
    executable,
    data,

    fn chmod(self: Mode) []const u8 {
        return switch (self) {
            .executable => "755",
            .data => "644",
        };
    }
};

/// Exit statuses of the stage script, beside ssh's own 255. A digest the host
/// could not compute, as when it has no `sha256sum`, is not a mismatch.
const stage_io_failed = 2;
const stage_digest_mismatch = 3;

/// How long the host may take to hash a file, after an upload too. It is what
/// a phone gets: either may read gigabytes off an SD card.
const hash_timeout_s = @divExact(remote_digest.timeout_ms, std.time.ms_per_s);

/// Put `local_path` at `dir/name` on `host`, verified against `expected`.
/// `limits` caps the whole upload; ordinary uploads pass none and keep only
/// their per-stall budget.
pub fn stage(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    dir: []const u8,
    name: []const u8,
    local_path: []const u8,
    expected: [32]u8,
    mode: Mode,
    progress: ?ssh_transport.Progress,
    limits: ssh_transport.Limits,
) !void {
    var command_buf: [std.fs.max_path_bytes + 1024]u8 = undefined;
    const hex = std.fmt.bytesToHex(expected, .lower);
    const command = try stageCommand(&command_buf, dir, name, &hex, mode);
    const local = try std.Io.Dir.cwd().openFile(io, local_path, .{});
    defer local.close(io);
    const result = try runReported(gpa, io, host, command, .{
        .timeout_s = hash_timeout_s,
        .input = .{ .file = local, .progress = progress },
        .limits = limits,
    });
    defer result.deinit(gpa);
    if (result.succeeded()) return;
    if (result.term == .exited and result.term.exited == stage_digest_mismatch) {
        // Named as this side knows it: `name` may be a candidate's.
        tty.diag("zzzbench: {f}: {f} arrived with a different SHA-256; nothing was replaced\n", .{
            tty.safe(host),
            tty.safe(std.fs.path.basename(local_path)),
        });
        return error.UploadChecksumMismatch;
    }
    return remoteFailure(host, "uploading", result);
}

fn stageCommand(buf: []u8, dir: []const u8, name: []const u8, hex: []const u8, mode: Mode) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    try writer.writeAll("sh -c ");
    try ssh_transport.writeQuoted(&writer, std.fmt.comptimePrint(
        \\umask 077; mkdir -p "$1" || exit {[io]d}
        \\[ ! -d "$1/$2" ] || {{ echo "$1/$2 is a directory" >&2; exit {[io]d}; }}
        \\t="$1/.upload.$$"
        \\cat >"$t" || {{ rm -f "$t"; exit {[io]d}; }}
        \\h=$(sha256sum <"$t") || {{ rm -f "$t"; exit {[io]d}; }}
        \\[ "${{h%% *}}" = "$3" ] || {{ rm -f "$t"; exit {[digest]d}; }}
        \\chmod "$4" "$t" && mv -f "$t" "$1/$2" || {{ rm -f "$t"; exit {[io]d}; }}
    , .{ .io = stage_io_failed, .digest = stage_digest_mismatch }));
    for ([_][]const u8{ "sh", dir, name, hex, mode.chmod() }) |arg| {
        try writer.writeByte(' ');
        try ssh_transport.writeQuoted(&writer, arg);
    }
    return writer.buffered();
}

/// Where a model goes on the host, what is there already, and the room
/// left beside it.
pub const ModelSlot = struct {
    /// Absolute path the probe opens.
    path: []const u8,
    /// Size of the file already at `path`; null when there is none.
    size: ?u64,
    /// Free bytes on the filesystem holding `path`; null when `df` said
    /// nothing usable.
    available: ?u64,
};

/// One round trip, which also creates the slot's directory under `dir`,
/// the directory the device's endpoint names. The path is `arena`'s.
pub fn modelSlot(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    dir: []const u8,
    sha12: []const u8,
    name: []const u8,
) !ModelSlot {
    var command_buf: [std.fs.max_path_bytes + 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&command_buf);
    try writer.writeAll("sh -c ");
    try ssh_transport.writeQuoted(&writer, slot_script);
    for ([_][]const u8{ "sh", dir, sha12, name }) |arg| {
        try writer.writeByte(' ');
        try ssh_transport.writeQuoted(&writer, arg);
    }
    const result = try runReported(gpa, io, host, writer.buffered(), .{ .timeout_s = query_timeout_s });
    defer result.deinit(gpa);
    if (!result.succeeded()) return remoteFailure(host, "preparing the model directory", result);
    const slot = try parseSlot(result.stdout);
    return .{ .path = try arena.dupe(u8, slot.path), .size = slot.size, .available = slot.available };
}

pub const query_timeout_s = 15;

const slot_script = std.fmt.comptimePrint(
    \\umask 077
    \\m="$1/models/$2"
    \\mkdir -p "$m" || exit 2
    \\printf "%s\n%s/%s\n" {s} "$m" "$3"
    \\if [ -f "$m/$3" ]; then wc -c <"$m/$3"; else echo -; fi
    \\df -Pk "$m" | tail -n 1
, .{marker});

fn parseSlot(stdout: []const u8) !ModelSlot {
    expectQuietShell(stdout) catch |err| switch (err) {
        error.SshMarkerMissing => return error.SshQueryMalformed,
        error.SshShellOutput => return error.SshShellOutput,
    };
    var lines = std.mem.splitScalar(u8, stdout[marker.len + 1 ..], '\n');
    const path = std.mem.trimEnd(u8, lines.next() orelse return error.SshQueryMalformed, "\r");
    if (path.len == 0 or path[0] != '/') return error.SshQueryMalformed;
    const size_text = std.mem.trim(u8, lines.next() orelse return error.SshQueryMalformed, " \t\r");
    const size: ?u64 = if (std.mem.eql(u8, size_text, "-"))
        null
    else
        std.fmt.parseInt(u64, size_text, 10) catch return error.SshQueryMalformed;
    // POSIX `df -P`: filesystem, 1024-blocks, used, available, capacity,
    // mount point.
    var fields = std.mem.tokenizeAny(u8, lines.next() orelse "", " \t\r");
    var available: ?u64 = null;
    var index: usize = 0;
    while (fields.next()) |field| : (index += 1) {
        if (index != 3) continue;
        const kib = std.fmt.parseInt(u64, field, 10) catch break;
        available = std.math.mul(u64, kib, 1024) catch null;
    }
    return .{ .path = path, .size = size, .available = available };
}

/// SHA-256 of a file on the host; null when it cannot be read.
pub fn sha256(gpa: std.mem.Allocator, io: std.Io, host: []const u8, path: []const u8) !?[32]u8 {
    var command_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&command_buf);
    try writer.writeAll("sha256sum -- ");
    try ssh_transport.writeQuoted(&writer, path);
    const result = try runReported(gpa, io, host, writer.buffered(), .{ .timeout_s = hash_timeout_s });
    defer result.deinit(gpa);
    if (!result.succeeded()) return null;
    return parseDigest(result.stdout);
}

/// SHA-256 of each of `paths` on the host, as lowercase hex, "" where it
/// could not be read: one `sha256sum` run through the login shell, which
/// finds it wherever the host's PATH does — as staging's own checks do —
/// where the probe's exec channel would need its absolute path. The list and
/// the digests are `arena`'s, in the order of `paths`.
pub fn sha256Paths(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    paths: []const []const u8,
) ![]const []const u8 {
    var command: std.Io.Writer.Allocating = .init(arena);
    const asked = writeDigestCommand(&command.writer, paths) catch |err| switch (err) {
        // The only way growing memory fails to take a write.
        error.WriteFailed => return error.OutOfMemory,
    };
    if (asked == 0) return remote_digest.digestsFor(arena, "", paths);
    const result = try runReported(gpa, io, host, command.written(), .{ .timeout_s = hash_timeout_s });
    defer result.deinit(gpa);
    // Any exit status: sha256sum hashes what it can read and names the rest.
    return remote_digest.digestsFor(arena, result.stdout, paths);
}

/// `sha256sum` over the paths it can be asked about; how many those are.
fn writeDigestCommand(writer: *std.Io.Writer, paths: []const []const u8) !usize {
    try writer.writeAll("sha256sum --");
    var asked: usize = 0;
    for (paths) |path| {
        if (!remote_digest.hashable(path)) continue;
        try writer.writeByte(' ');
        try ssh_transport.writeQuoted(writer, path);
        asked += 1;
    }
    return asked;
}

/// The digest at the start of a `sha256sum` line.
pub fn parseDigest(line: []const u8) ?[32]u8 {
    const text = std.mem.trimStart(u8, line, " \t\r\n");
    if (text.len < 64) return null;
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, text[0..64]) catch return null;
    return digest;
}

/// `ssh_transport.run`, with ssh's own failures reported against the host
/// with their fix. The caller frees the result.
pub fn runReported(
    gpa: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    command: []const u8,
    options: ssh_transport.RunOptions,
) !ssh_transport.Run {
    const result = ssh_transport.run(gpa, io, host, command, options) catch |err| {
        switch (err) {
            error.SshMissing, error.SshUnusable => tty.diag("zzzbench: {f}: {s}\n", .{ tty.safe(host), ssh_client.hint(err).? }),
            error.Timeout => tty.diag("zzzbench: {f}: no answer within {d}s\n", .{ tty.safe(host), options.timeout_s }),
            error.UploadStalled => tty.diag("zzzbench: {f}: the upload stalled; nothing was taken for {d}s\n", .{ tty.safe(host), options.input.?.stall_ms / std.time.ms_per_s }),
            else => {},
        }
        return err;
    };
    if (result.sshFailure()) |failure| {
        tty.diag("zzzbench: {f}: {s} — {s}\n", .{ tty.safe(host), failure.state(), failure.hint() });
        result.deinit(gpa);
        return error.SshFailed;
    }
    return result;
}

/// Report the remote command's own last word, and fail.
pub fn remoteFailure(host: []const u8, doing: []const u8, result: ssh_transport.Run) error{RemoteCommandFailed} {
    const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
    const last = if (std.mem.lastIndexOfScalar(u8, stderr, '\n')) |at| stderr[at + 1 ..] else stderr;
    tty.diag("zzzbench: {f}: failed while {s}: {f}\n", .{ tty.safe(host), doing, tty.quoted(last, 160) });
    return error.RemoteCommandFailed;
}

test "workspace directories are named like Android's, by workspace path" {
    var a: [workspace_name_len]u8 = undefined;
    var b: [workspace_name_len]u8 = undefined;
    const one = workspaceDirName("/Users/example/src/zzz-alpha", &a);
    const two = workspaceDirName("/Users/example/src/zzz-beta", &b);
    try std.testing.expect(std.mem.startsWith(u8, one, "zzz-"));
    try std.testing.expectEqual(@as(usize, workspace_name_len), one.len);
    try std.testing.expect(!std.mem.eql(u8, one, two));
    // Same derivation as Android's remote root, so a workspace has one id.
    var android_buf: [96]u8 = undefined;
    const android_root = @import("discovery/bootstrap_android.zig").remoteWorkspacePath("/Users/example/src/zzz-alpha", &android_buf);
    try std.testing.expect(std.mem.endsWith(u8, android_root, one));
}

test "staging quotes every value once and passes them as arguments" {
    var buf: [2048]u8 = undefined;
    const command = try stageCommand(&buf, "/home/it's me/.cache/zzzbench/zzz-1", "zzz", "ab" ** 32, .executable);
    try std.testing.expect(std.mem.startsWith(u8, command, "sh -c '"));
    try std.testing.expect(std.mem.indexOf(u8, command, " 'sh' '/home/it'\\''s me/.cache/zzzbench/zzz-1' 'zzz' '") != null);
    try std.testing.expect(std.mem.endsWith(u8, command, "' '755'"));
    // The script reads its paths only as "$1" and "$2".
    try std.testing.expect(std.mem.indexOf(u8, command, "/home/it") == std.mem.lastIndexOf(u8, command, "/home/it"));
    const model = try stageCommand(&buf, "/srv/m", "Qwen3-0.6B-Q4_0.gguf", "cd" ** 32, .data);
    try std.testing.expect(std.mem.endsWith(u8, model, "' '644'"));
}

test "an upload is called corrupted only when its digest is known and wrong" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "new", .data = "new probe" });
    const local = try std.fs.path.join(arena, &.{ root, "new" });
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("new probe", &digest, .{});
    // The host: the script's tools and no others, beside a stand-in for ssh
    // that runs its last argument with them.
    try tmp.dir.createDir(io, "bin", .default_dir);
    for ([_][]const u8{ "sh", "mkdir", "cat", "chmod", "mv", "rm" }) |tool| {
        try tmp.dir.symLink(io, try std.fs.path.join(arena, &.{ "/bin", tool }), try std.fs.path.join(arena, &.{ "bin", tool }), .{});
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "ssh",
        .data = try std.fmt.allocPrint(arena, "#!/bin/sh\nfor command; do :; done\nPATH='{s}/bin' exec /bin/sh -c \"$command\"\n", .{root}),
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    ssh_transport.setClient(.{ .path = try std.fs.path.join(arena, &.{ root, "ssh" }), .failure = null });
    defer ssh_transport.setClient(.{});

    const Case = struct { sha256sum: ?[]const u8, failure: ?anyerror, said: []const u8 };
    for ([_]Case{
        .{ .sha256sum = null, .failure = error.RemoteCommandFailed, .said = "sha256sum" },
        .{ .sha256sum = "echo 'sha256sum: read error' >&2; exit 1", .failure = error.RemoteCommandFailed, .said = "sha256sum: read error" },
        .{ .sha256sum = "cat >/dev/null; echo '" ++ "0" ** 64 ++ "  -'", .failure = error.UploadChecksumMismatch, .said = "arrived with a different SHA-256; nothing was replaced" },
        .{ .sha256sum = try std.fmt.allocPrint(arena, "cat >/dev/null; echo '{x}  -'", .{&digest}), .failure = null, .said = "" },
    }) |case| {
        try tmp.dir.createDirPath(io, "store");
        try tmp.dir.writeFile(io, .{ .sub_path = "store/zzzprobe", .data = "old probe" });
        if (case.sha256sum) |script| try tmp.dir.writeFile(io, .{
            .sub_path = "bin/sha256sum",
            .data = try std.mem.concat(arena, u8, &.{ "#!/bin/sh\n", script, "\n" }),
            .flags = .{ .permissions = .fromMode(0o700) },
        });
        var stderr: Stderr = try .begin();
        defer stderr.deinit();
        const staged = stage(std.testing.allocator, io, "example-pi", try std.fs.path.join(arena, &.{ root, "store" }), "zzzprobe", local, digest, .executable, null, .{});
        const said = try stderr.take();
        try std.testing.expect(std.mem.indexOf(u8, said, case.said) != null);
        if (case.failure) |failure| try std.testing.expectError(failure, staged) else try staged;
        // Whatever happened, one whole file is left, and nothing beside it.
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(if (case.failure == null) "new probe" else "old probe", try tmp.dir.readFile(io, "store/zzzprobe", &buf));
        try tmp.dir.deleteFile(io, "store/zzzprobe");
        try tmp.dir.deleteDir(io, "store");
    }
}

test "a model slot reads its path, any file there, and the free space" {
    const fresh = try parseSlot(
        marker ++ "\n" ++
            "/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f/models/4b4b4b4b4b4b/Qwen3-0.6B-Q4_0.gguf\n" ++
            "-\n" ++
            "/dev/mmcblk0p2  80000000 20000000  60000000      25% /\n",
    );
    try std.testing.expectEqualStrings("/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f/models/4b4b4b4b4b4b/Qwen3-0.6B-Q4_0.gguf", fresh.path);
    try std.testing.expectEqual(@as(?u64, null), fresh.size);
    try std.testing.expectEqual(@as(?u64, 60000000 * 1024), fresh.available);

    const present = try parseSlot(marker ++ "\n/srv/m/a.gguf\n 400000000\n/dev/sda1 100 50 25 50% /srv\n");
    try std.testing.expectEqual(@as(?u64, 400000000), present.size);
    try std.testing.expectEqual(@as(?u64, 25 * 1024), present.available);

    // The most KiB whose bytes fit in 64 bits, and one more: not a size.
    const most = try parseSlot(marker ++ "\n/srv/m/a.gguf\n-\n/dev/sda1 1 1 18014398509481983 0% /srv\n");
    try std.testing.expectEqual(@as(?u64, 18446744073709550592), most.available);
    const past = try parseSlot(marker ++ "\n/srv/m/a.gguf\n-\n/dev/sda1 1 1 18014398509481984 0% /srv\n");
    try std.testing.expectEqual(@as(?u64, null), past.available);

    const no_df = try parseSlot(marker ++ "\n/srv/m/a.gguf\n-\n");
    try std.testing.expectEqual(@as(?u64, null), no_df.available);
    try std.testing.expectError(error.SshQueryMalformed, parseSlot(marker ++ "\nrelative/a.gguf\n-\n"));
    try std.testing.expectError(error.SshQueryMalformed, parseSlot(marker ++ "\n/srv/m/a.gguf\nlots\n"));
    try std.testing.expectError(error.SshShellOutput, parseSlot("motd\n" ++ marker ++ "\n/srv/m/a.gguf\n-\n"));
}

test "a sha256sum line yields its digest" {
    const digest = parseDigest("4b4b4b4b" ++ "0" ** 56 ++ "  /srv/model.gguf\n").?;
    try std.testing.expectEqual(@as(u8, 0x4b), digest[0]);
    try std.testing.expectEqual(@as(?[32]u8, null), parseDigest("sha256sum: /srv/model.gguf: No such file"));
}

test "a checksum has the same limit on a host as on a phone, and an upload its own" {
    const adb: @import("discovery/android.zig").Adb = .{};
    try std.testing.expectEqual(adb.hash_ms, hash_timeout_s * std.time.ms_per_s);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // More than a pipe holds, for a host that takes none of it.
    try tmp.dir.writeFile(io, .{ .sub_path = "model.gguf", .data = "x" ** (1 << 20) });
    const file = try tmp.dir.openFile(io, "model.gguf", .{});
    defer file.close(io);
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const stalled = @import("failing_io.zig").spawnAfter(&.{"exec sleep 30"}, error.OutOfMemory);
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    try std.testing.expectError(error.UploadStalled, runReported(std.testing.allocator, stalled, "example-pi", "cat", .{
        .timeout_s = hash_timeout_s,
        .input = .{ .file = file, .stall_ms = 50 },
    }));
    try std.testing.expectEqualStrings("zzzbench: example-pi: the upload stalled; nothing was taken for 0s\n", try stderr.take());
}

test "a digest query that cannot be built for want of memory says so" {
    var no_memory = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, sha256Paths(
        std.testing.allocator,
        no_memory.allocator(),
        std.testing.io,
        "example-pi",
        &.{"/srv/model.gguf"},
    ));
}

/// A host the config accepts and a terminal would act on: U+202E turns the
/// text after it around.
const hostile_host = "example-pi\u{202e}2J";

test "a host's name cannot reach the terminal as a command, whatever is said of it" {
    try std.testing.expect(ssh_transport.validHost(hostile_host));
    var said = "sh: \x1b[31mno space\n".*;
    const failed: ssh_transport.Run = .{ .term = .{ .exited = 1 }, .stdout = &.{}, .stderr = &said };
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    try std.testing.expectEqual(error.RemoteCommandFailed, remoteFailure(hostile_host, "uploading", failed));
    try std.testing.expectEqualStrings(
        "zzzbench: example-pi?2J: failed while uploading: sh: ?[31mno space\n",
        try stderr.take(),
    );
}

test "a model's file name cannot reach the terminal as a command or a line of its own" {
    const failing_io = @import("failing_io.zig");
    const name = "Demo\x1b[2J\nzzzbench: model selected.gguf";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, name });
    defer std.testing.allocator.free(path);
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    // The host's own check of what arrived, failing.
    const io = failing_io.spawnAfter(&.{"cat >/dev/null; exit 3"}, error.OutOfMemory);
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    try std.testing.expectError(
        error.UploadChecksumMismatch,
        stage(std.testing.allocator, io, "example-pi", "/srv/zzz", "model.gguf", path, @splat(0xab), .data, null, .{}),
    );
    try std.testing.expectEqualStrings(
        "zzzbench: example-pi: Demo?[2J?zzzbench: model selected.gguf arrived with a different SHA-256; nothing was replaced\n",
        try stderr.take(),
    );
}
