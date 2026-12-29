//! SHA-256 of files on a device, computed there through the probe's exec
//! channel: the digest of the bytes the engines will actually read, for
//! receipts on platforms whose files this host cannot open.
//!
//! One `sha256sum` run for every path at once. A path it cannot read — a
//! file that is missing — gets no digest, recorded as empty rather than as
//! the digest of something else. So does a bare name, a comparator found
//! through PATH: hashed, it would name whatever file of that name sits in
//! the working directory, not the one that ran.
//!
//! An SSH host is hashed through ssh instead (`ssh_store.sha256Paths`),
//! where its own PATH finds `sha256sum`; this exec path serves Android and
//! any Linux probe reached another way.

const std = @import("std");
const proto = @import("proto");

const exec_client = @import("exec_client.zig");

pub const Platform = enum { android, linux };

/// The probe resolves no PATH: `argv[0]` must be a path it can `access`. Static.
pub fn sha256sumPath(platform: Platform) []const u8 {
    return switch (platform) {
        .android => "/system/bin/sha256sum",
        .linux => "/usr/bin/sha256sum",
    };
}

/// Hashing a multi-GB model on an SD card takes a while; it is bounded,
/// not hurried.
pub const timeout_ms: u32 = 10 * 60 * 1000;

/// Lowercase hex per path, in order; "" where the device gave none. The list
/// and the digests are `arena`'s. `error.HashIncomplete` when the device's
/// answer did not arrive whole.
pub fn hash(
    arena: std.mem.Allocator,
    connection: *exec_client.Connection,
    run_id: u64,
    sha256sum: []const u8,
    paths: []const []const u8,
    telemetry_available: bool,
    /// A device busy with another bench's run is waited for like an arm.
    wait: exec_client.Wait,
) ![]const []const u8 {
    // `--`: a path starting with `-` is a path, not an option.
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ sha256sum, "--" });
    for (paths) |path| {
        if (hashable(path)) try argv.append(arena, path);
    }
    if (argv.items.len == 2) return digestsFor(arena, "", paths);
    var collected: Collected = .{};
    const outcome = try exec_client.runWhenFree(connection, .{
        .run_id = run_id,
        .timeout_ms = timeout_ms,
        .argv = argv.items,
        .client_deadline_ms = timeout_ms + 30 * 1000,
        .telemetry_available = telemetry_available,
    }, collected.sink(), wait);
    if (outcome.kind == .rejected) return if (outcome.reason == .busy) error.DeviceBusy else error.HashRefused;
    // A gap can join two digests into one that names neither file, and a
    // run cut short leaves files unhashed that it could have read.
    const ended = outcome.kind == .exited and outcome.reason == .none and outcome.signal == 0;
    if (!ended or !outcome.outputComplete() or collected.overflow) return error.HashIncomplete;
    // Any exit status: `sha256sum` reports what it could hash even when
    // one path fails, and a failed path is simply left without a digest.
    return digestsFor(arena, collected.stdout(), paths);
}

/// Only an absolute path names one file whatever the working directory.
pub fn hashable(path: []const u8) bool {
    return std.fs.path.isAbsolutePosix(path);
}

/// `sha256sum` output for a handful of paths: a few hundred bytes. The
/// request that names them is bounded by `ExecRequest.max_payload`, half of
/// this. `overflow` marks output that did not fit, and so is not whole.
const Collected = struct {
    buf: [16 * 1024]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn sink(self: *Collected) exec_client.Sink {
        return .{ .context = self, .write = write };
    }

    fn write(context: *anyopaque, stream: proto.RawOutput.Stream, bytes: []const u8) void {
        const self: *Collected = @ptrCast(@alignCast(context));
        if (stream != .stdout) return;
        if (bytes.len > self.buf.len - self.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn stdout(self: *const Collected) []const u8 {
        return self.buf[0..self.len];
    }
};

/// The digests in whole lines of `sha256sum` output, matched to `paths` and
/// copied into `arena`; "" for a path without one. A last line without its
/// newline was cut short, and could name a shorter path.
pub fn digestsFor(arena: std.mem.Allocator, output: []const u8, paths: []const []const u8) ![]const []const u8 {
    const digests = try arena.alloc([]const u8, paths.len);
    @memset(digests, "");
    const whole = if (std.mem.lastIndexOfScalar(u8, output, '\n')) |last| output[0..last] else "";
    var lines = std.mem.splitScalar(u8, whole, '\n');
    while (lines.next()) |line| {
        // `<64 hex>`, a space, the mode (` ` text, `*` binary), then the
        // path exactly. A path sha256sum had to escape starts the line
        // with a backslash and matches nothing, which leaves it unhashed.
        if (line.len < 67 or line[64] != ' ' or (line[65] != ' ' and line[65] != '*')) continue;
        const hex = line[0..64];
        var check: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&check, hex) catch continue;
        const name = line[66..];
        for (paths, digests) |path, *digest| {
            if (digest.len == 0 and std.mem.eql(u8, path, name)) digest.* = try arena.dupe(u8, hex);
        }
    }
    return digests;
}

test "digests map back to the paths that were asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const model = "/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f/models/4b4b4b4b4b4b/Qwen3-0.6B-Q4_0.gguf";
    const engine = "/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f/zzz";
    const bench = "/home/pi/.cache/zzzbench/zzz-1a2b3c4d5e6f/llamacpp/bin/llama-bench";
    const digests = try digestsFor(arena.allocator(), "4b" ** 32 ++ "  " ++ model ++ "\n" ++
        "99" ** 32 ++ "  " ++ engine ++ "\n", &.{ model, engine, bench });
    try std.testing.expectEqualStrings("4b" ** 32, digests[0]);
    try std.testing.expectEqualStrings("99" ** 32, digests[1]);
    // Missing from the output: recorded as unknown, not guessed.
    try std.testing.expectEqualStrings("", digests[2]);
}

test "a path is matched exactly, mode marker and all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Text mode for a file named `*model`, then binary mode for `/bin/zzz`:
    // neither may land on a path that only looks the same once trimmed.
    const digests = try digestsFor(arena.allocator(), "ab" ** 32 ++ "  *model\n" ++
        "cd" ** 32 ++ " */bin/zzz\n", &.{ "model", "*model", "/bin/zzz", "*/bin/zzz" });
    try std.testing.expectEqualStrings("", digests[0]);
    try std.testing.expectEqualStrings("ab" ** 32, digests[1]);
    try std.testing.expectEqualStrings("cd" ** 32, digests[2]);
    try std.testing.expectEqualStrings("", digests[3]);
}

test "only an absolute path is hashed; a bare name ran from PATH" {
    try std.testing.expect(hashable("/home/pi/llama.cpp/build/bin/llama-bench"));
    try std.testing.expect(!hashable("llama-bench"));
    try std.testing.expect(!hashable("bin/llama-bench"));
    try std.testing.expect(!hashable(""));
}

test "malformed and escaped lines leave paths unhashed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const digests = try digestsFor(arena.allocator(), "zz" ** 32 ++ "  /a\n" ++
        "\\" ++ "ab" ** 32 ++ "  /b\\nc\n", &.{ "/a", "/b\nc" });
    try std.testing.expectEqualStrings("", digests[0]);
    try std.testing.expectEqualStrings("", digests[1]);
}

test "a line cut short never names a shorter path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paths: []const []const u8 = &.{ "/bin/llama-bench", "/bin/llama" };
    const line = "ab" ** 32 ++ "  /bin/llama-bench\n";
    const whole = try digestsFor(arena.allocator(), line, paths);
    try std.testing.expectEqualStrings("ab" ** 32, whole[0]);
    // Cut at every byte, "/bin/llama" and the missing newline included.
    for (0..line.len) |cut| {
        for (try digestsFor(arena.allocator(), line[0..cut], paths)) |digest| {
            try std.testing.expectEqualStrings("", digest);
        }
    }
}

test "collected output is kept whole up to the buffer's size, and marked past it" {
    var collected: Collected = .{};
    const sink = collected.sink();
    const half: [8 * 1024]u8 = @splat('x');
    sink.write(sink.context, .stdout, &half);
    sink.write(sink.context, .stderr, &half);
    sink.write(sink.context, .stdout, &half);
    try std.testing.expectEqual(16 * 1024, collected.stdout().len);
    try std.testing.expect(!collected.overflow);
    sink.write(sink.context, .stdout, "x");
    try std.testing.expect(collected.overflow);
}
