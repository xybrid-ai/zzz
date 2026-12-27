//! Resolve the relocatable distribution's aarch64 payload, without building it.
//!
//! The payload is static `aarch64-linux-android` executables. Static and
//! libc-free, the same bytes run on Android and on aarch64 Linux — a
//! Raspberry Pi reached over SSH — so both bootstraps resolve from this one
//! directory. That is the build's ABI only; which platform a device is
//! comes from its probe's Hello.
//!
//! The Mac's own engine is tiered too: `bin/zzz` is an `apple_m1` build for
//! M1 and M2, and `macos_dir` holds one with i8mm for M3 and later.
const std = @import("std");
const builtin = @import("builtin");
const contract = @import("engine_contract");

const tty = @import("tty.zig");

// `build.zig` exports both paths to the packages that assemble bundles.
pub const android_dir = "share/zzzbench/v1/aarch64-linux-android";
pub const macos_dir = "share/zzzbench/v1/aarch64-macos";
pub const Artifact = enum { probe, engine };

/// The engine build a CPU needs. Builds do not substitute in either
/// direction: an engine missing a feature the CPU has is refused by its own
/// feature guard (a degraded capture is worse than none), and one using a
/// feature the CPU lacks dies on an illegal instruction.
pub const Tier = enum {
    /// ARMv8.0, no SDOT.
    baseline,
    /// SDOT without SMMLA: Cortex-A76/A78 class (Raspberry Pi 5, Pixel 6/7,
    /// Snapdragon 855–888).
    dotprod,
    /// SDOT and SMMLA.
    i8mm,

    fn relative(self: Tier) []const u8 {
        return switch (self) {
            .baseline => "baseline/zzz",
            .dotprod => "dotprod/zzz",
            .i8mm => "i8mm/zzz",
        };
    }
};

/// The tier every CPU listed in `/proc/cpuinfo` supports: a mixed cluster
/// takes its weakest core, since the scheduler may run the engine anywhere.
/// No `Features` line at all reads as baseline — never guess up from a
/// device name.
pub fn deviceTier(cpuinfo: []const u8) Tier {
    var lines = std.mem.splitScalar(u8, cpuinfo, '\n');
    var found = false;
    var weakest: Tier = .i8mm;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), "Features")) continue;
        found = true;
        var features = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        var dotprod = false;
        var i8mm = false;
        while (features.next()) |feature| {
            if (std.mem.eql(u8, feature, "asimddp")) dotprod = true;
            if (std.mem.eql(u8, feature, "i8mm")) i8mm = true;
        }
        const tier: Tier = if (dotprod and i8mm) .i8mm else if (dotprod) .dotprod else .baseline;
        if (@intFromEnum(tier) < @intFromEnum(weakest)) weakest = tier;
    }
    return if (found) weakest else .baseline;
}

/// The tier an engine was built for, from the `dotprod` and `i8mm` fields
/// of its `bench-info`. Null when it does not say. A build with i8mm but
/// not dotprod is no tier: the i8mm tier carries both, and on any host
/// with both the engine's feature guard would refuse every run.
pub fn engineTier(allocator: std.mem.Allocator, info: []const u8) !?Tier {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, info, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidEngineInfo;
    const dotprod = parsed.value.object.get("dotprod") orelse return null;
    const i8mm = parsed.value.object.get("i8mm") orelse return null;
    if (dotprod != .bool or i8mm != .bool) return error.InvalidEngineInfo;
    if (i8mm.bool and !dotprod.bool) return error.EngineTierUnknown;
    return if (i8mm.bool) .i8mm else if (dotprod.bool) .dotprod else .baseline;
}

/// `contract.queryInfo` for an engine that must run on `expected`. Returns what
/// it said, owned by the caller, once `checkInfo` has accepted it.
pub fn queryInfo(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, expected: contract.Platform) ![]u8 {
    const info = contract.queryInfo(allocator, io, argv) catch |err| return infoError(err);
    errdefer allocator.free(info);
    try checkInfo(allocator, info, expected);
    return info;
}

/// `contract.validateInfo`, where what is no JSON is as little a zzz engine's
/// answer as JSON without the fields.
pub fn checkInfo(allocator: std.mem.Allocator, info: []const u8, expected: contract.Platform) !void {
    contract.validateInfo(allocator, info, expected) catch |err| switch (err) {
        error.OutOfMemory,
        error.InvalidEngineInfo,
        error.IncompatibleEngineProtocol,
        error.EngineTargetMismatch,
        => |e| return e,
        // The JSON parser's.
        else => return error.InvalidEngineInfo,
    };
}

/// `err` from asking an engine for its `bench-info`: one that says more than
/// that can be is no zzz engine.
pub fn infoError(err: anyerror) anyerror {
    return if (err == error.StreamTooLong) error.InvalidEngineInfo else err;
}

/// The absolute path of `override`, else of the artifact in the bundle that
/// `executable` is part of. Caller owns it.
fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    executable: []const u8,
    artifact: Artifact,
    override: ?[]const u8,
    tier: Tier,
) ![:0]const u8 {
    if (override) |path| return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator);
    const bin_dir = std.fs.path.dirname(executable) orelse return error.BundleMissing;
    const prefix = std.fs.path.dirname(bin_dir) orelse return error.BundleMissing;
    if (artifact == .engine and tier != .baseline) {
        if (try candidate(allocator, io, prefix, android_dir, tier.relative())) |path| return path;
    }
    const relative = switch (artifact) {
        .probe => "zzzprobe",
        .engine => Tier.baseline.relative(),
    };
    return try candidate(allocator, io, prefix, android_dir, relative) orelse error.BundleMissing;
}

/// The tier of the Mac this runs on, from the features macOS reports. Null
/// anywhere else: the engine beside zzzbench is a Mac build.
pub fn hostTier() ?Tier {
    return if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) darwinTier() else null;
}

fn darwinTier() Tier {
    const dotprod = darwinFeature("hw.optional.arm.FEAT_DotProd");
    const i8mm = darwinFeature("hw.optional.arm.FEAT_I8MM");
    return if (dotprod and i8mm) .i8mm else if (dotprod) .dotprod else .baseline;
}

/// One `hw.optional` flag; a name this kernel does not know reads as absent.
fn darwinFeature(name: [*:0]const u8) bool {
    var value: c_int = 0;
    var size: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname(name, &value, &size, null, 0) != 0) return false;
    return value != 0;
}

/// The bundle's engine for a Mac with i8mm (M3 and later): beside
/// `executable`, else in `workspace`'s `zig-out`, as the runner itself is
/// looked for. Null for any other tier, which `bin/zzz` serves, and when the
/// bundle has none. Caller owns the path.
pub fn hostEngine(
    allocator: std.mem.Allocator,
    io: std.Io,
    executable: []const u8,
    workspace: []const u8,
    tier: Tier,
) !?[:0]const u8 {
    if (tier != .i8mm) return null;
    if (std.fs.path.dirname(executable)) |bin_dir| if (std.fs.path.dirname(bin_dir)) |prefix| {
        if (try candidate(allocator, io, prefix, macos_dir, tier.relative())) |path| return path;
    };
    const installed = try std.fs.path.join(allocator, &.{ workspace, "zig-out" });
    defer allocator.free(installed);
    return candidate(allocator, io, installed, macos_dir, tier.relative());
}

fn candidate(
    allocator: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    dir: []const u8,
    relative: []const u8,
) !?[:0]const u8 {
    const path = try std.fs.path.join(allocator, &.{ prefix, dir, relative });
    defer allocator.free(path);
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// The environment variables that replace the bundled artifacts for one
/// kind of device.
pub const Overrides = struct {
    label: []const u8,
    probe: [:0]const u8,
    engine: [:0]const u8,
};

pub const android_overrides: Overrides = .{
    .label = "Android",
    .probe = "ZZZBENCH_ANDROID_PROBE_BIN",
    .engine = "ZZZBENCH_ANDROID_ENGINE_BIN",
};

pub const linux_overrides: Overrides = .{
    .label = "Linux",
    .probe = "ZZZBENCH_LINUX_PROBE_BIN",
    .engine = "ZZZBENCH_LINUX_ENGINE_BIN",
};

/// The probe or engine to stage on an aarch64 device: the operator's
/// override when set, else the bundle's. A host Mach-O or a
/// wrong-architecture ELF is refused before anything is uploaded. Caller owns
/// the path.
pub fn supplied(
    gpa: std.mem.Allocator,
    io: std.Io,
    executable: []const u8,
    artifact: Artifact,
    tier: Tier,
    overrides: Overrides,
) ![:0]const u8 {
    const name = switch (artifact) {
        .probe => overrides.probe,
        .engine => overrides.engine,
    };
    const override = if (std.c.getenv(name)) |raw| std.mem.span(raw) else null;
    return forDevice(gpa, io, executable, artifact, override, tier) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.WrongDeviceTarget => |e| return e,
        else => |e| {
            tty.diag(
                "zzzbench: {s} {s} unavailable ({s}); install the full zzzbench bundle or set {s}\n",
                .{ overrides.label, @tagName(artifact), @errorName(e), name },
            );
            return e;
        },
    };
}

/// `resolve`, for a file that can be read and is an aarch64 executable.
fn forDevice(
    gpa: std.mem.Allocator,
    io: std.Io,
    executable: []const u8,
    artifact: Artifact,
    override: ?[]const u8,
    tier: Tier,
) ![:0]const u8 {
    const path = try resolve(gpa, io, executable, artifact, override, tier);
    errdefer gpa.free(path);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var header: [20]u8 = undefined;
    const count = try file.readPositionalAll(io, &header, 0);
    if (!isAarch64Elf(header[0..count])) return error.WrongDeviceTarget;
    return path;
}

/// ELF64, little-endian, EM_AARCH64.
fn isAarch64Elf(header: []const u8) bool {
    return header.len >= 20 and std.mem.eql(u8, header[0..4], "\x7fELF") and
        header[4] == 2 and header[5] == 1 and
        std.mem.readInt(u16, header[18..20], .little) == 183;
}

pub fn sha256File(io: std.Io, path: []const u8) ![32]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        // EOF is signalled by EndOfStream above; treat a defensive
        // zero-byte read as EOF too rather than spinning on it.
        if (n == 0) break;
        hash.update(buf[0..n]);
    }
    return hash.finalResult();
}

test "device tier needs each instruction on every reported CPU" {
    try std.testing.expectEqual(Tier.i8mm, deviceTier("Features : fp asimddp i8mm\n"));
    try std.testing.expectEqual(Tier.baseline, deviceTier("Features : fp i8mm\n"));
    try std.testing.expectEqual(Tier.dotprod, deviceTier("Features : fp asimddp\n"));
    try std.testing.expectEqual(Tier.dotprod, deviceTier("Features : fp asimddp i8mm\nFeatures : fp asimddp\n"));
    try std.testing.expectEqual(Tier.baseline, deviceTier("Features : fp asimddp i8mm\nFeatures : fp\n"));
    try std.testing.expectEqual(Tier.baseline, deviceTier("Features : fp asimddp_x not_i8mm\n"));
    try std.testing.expectEqual(Tier.baseline, deviceTier(""));
}

test "a Raspberry Pi 5 is a dotprod device" {
    // Example /proc/cpuinfo entry for one Cortex-A76 core.
    const pi5 = "processor\t: 0\n" ++
        "Features\t: fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp asimdhp cpuid asimdrdm lrcpc dcpop asimddp\n" ++
        "CPU implementer\t: 0x41\n" ++
        "CPU part\t: 0xd0b\n";
    try std.testing.expectEqual(Tier.dotprod, deviceTier(pi5));
}

test "engine tier comes from bench-info and is unknown when not reported" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Tier.dotprod, (try engineTier(gpa, "{\"dotprod\":true,\"i8mm\":false}")).?);
    try std.testing.expectEqual(Tier.i8mm, (try engineTier(gpa, "{\"dotprod\":true,\"i8mm\":true}")).?);
    try std.testing.expectEqual(Tier.baseline, (try engineTier(gpa, "{\"dotprod\":false,\"i8mm\":false}")).?);
    try std.testing.expectEqual(@as(?Tier, null), try engineTier(gpa, "{\"engine\":\"zzz\"}"));
    try std.testing.expectError(error.InvalidEngineInfo, engineTier(gpa, "{\"dotprod\":1,\"i8mm\":false}"));
    // `baseline+i8mm` without dotprod matches no bundled tier.
    try std.testing.expectError(error.EngineTierUnknown, engineTier(gpa, "{\"dotprod\":false,\"i8mm\":true}"));
}

test "relocated bundle selects compatible engine and respects explicit paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, android_dir ++ "/baseline");
    try tmp.dir.createDirPath(io, android_dir ++ "/dotprod");
    try tmp.dir.createDirPath(io, android_dir ++ "/i8mm");
    const baseline = try tmp.dir.createFile(io, android_dir ++ "/baseline/zzz", .{});
    baseline.close(io);
    const probe = try tmp.dir.createFile(io, android_dir ++ "/zzzprobe", .{});
    probe.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const executable = try std.fs.path.join(allocator, &.{ root, "bin", "zzzbench" });
    defer allocator.free(executable);
    const expected = try std.fs.path.join(allocator, &.{ root, android_dir, "baseline/zzz" });
    defer allocator.free(expected);
    // A missing optional optimized binary falls back to the baseline.
    const fallback = try resolve(allocator, io, executable, .engine, null, .i8mm);
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings(expected, fallback);
    const fast = try tmp.dir.createFile(io, android_dir ++ "/i8mm/zzz", .{});
    fast.close(io);
    const selected = try resolve(allocator, io, executable, .engine, null, .i8mm);
    defer allocator.free(selected);
    try std.testing.expect(std.mem.endsWith(u8, selected, "/i8mm/zzz"));
    const dot = try tmp.dir.createFile(io, android_dir ++ "/dotprod/zzz", .{});
    dot.close(io);
    const for_pi = try resolve(allocator, io, executable, .engine, null, .dotprod);
    defer allocator.free(for_pi);
    try std.testing.expect(std.mem.endsWith(u8, for_pi, "/dotprod/zzz"));
    const conservative = try resolve(allocator, io, executable, .engine, null, .baseline);
    defer allocator.free(conservative);
    try std.testing.expectEqualStrings(expected, conservative);
    const overridden = try resolve(allocator, io, executable, .engine, expected, .i8mm);
    defer allocator.free(overridden);
    try std.testing.expectEqualStrings(expected, overridden);
    try std.testing.expectError(error.FileNotFound, resolve(allocator, io, executable, .engine, "/missing-explicit-zzz", .i8mm));
    const found_probe = try resolve(allocator, io, executable, .probe, null, .baseline);
    defer allocator.free(found_probe);
    try std.testing.expect(std.mem.endsWith(u8, found_probe, "/zzzprobe"));
    try std.testing.expectError(error.BundleMissing, resolve(allocator, io, "/missing-package/bin/zzzbench", .probe, null, .baseline));
}

test "a Mac with i8mm takes the bundle's i8mm engine, from beside zzzbench or the workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "package/bin");
    try tmp.dir.createDirPath(io, "workspace/zig-out/" ++ macos_dir ++ "/i8mm");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const executable = try std.fs.path.join(allocator, &.{ root, "package", "bin", "zzzbench" });
    defer allocator.free(executable);
    const workspace = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(workspace);
    // Nothing packaged: `bin/zzz` stays the engine, and is checked later.
    try std.testing.expectEqual(@as(?[:0]const u8, null), try hostEngine(allocator, io, executable, workspace, .i8mm));
    const installed = try tmp.dir.createFile(io, "workspace/zig-out/" ++ macos_dir ++ "/i8mm/zzz", .{});
    installed.close(io);
    const from_workspace = (try hostEngine(allocator, io, executable, workspace, .i8mm)).?;
    defer allocator.free(from_workspace);
    try std.testing.expect(std.mem.startsWith(u8, from_workspace, workspace));
    try tmp.dir.createDirPath(io, "package/" ++ macos_dir ++ "/i8mm");
    const packaged = try tmp.dir.createFile(io, "package/" ++ macos_dir ++ "/i8mm/zzz", .{});
    packaged.close(io);
    const beside = (try hostEngine(allocator, io, executable, workspace, .i8mm)).?;
    defer allocator.free(beside);
    try std.testing.expect(std.mem.endsWith(u8, beside, "package/" ++ macos_dir ++ "/i8mm/zzz"));
    // M1 and M2 keep `bin/zzz`.
    try std.testing.expectEqual(@as(?[:0]const u8, null), try hostEngine(allocator, io, executable, workspace, .dotprod));
}

test "the Mac's tier is read from macOS, and is unknown elsewhere" {
    const tier = hostTier();
    if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
        // Every Apple Silicon Mac has SDOT.
        try std.testing.expect(tier.? != .baseline);
    } else {
        try std.testing.expectEqual(@as(?Tier, null), tier);
    }
}

test "only aarch64 ELF is staged on a device" {
    var arm: [20]u8 = @splat(0);
    @memcpy(arm[0..4], "\x7fELF");
    arm[4] = 2;
    arm[5] = 1;
    std.mem.writeInt(u16, arm[18..20], 183, .little);
    try std.testing.expect(isAarch64Elf(&arm));
    var x86 = arm;
    std.mem.writeInt(u16, x86[18..20], 62, .little);
    try std.testing.expect(!isAarch64Elf(&x86));
    try std.testing.expect(!isAarch64Elf("\xcf\xfa\xed\xfe" ++ "\x00" ** 16));
    try std.testing.expect(!isAarch64Elf(arm[0..10]));
}

test "an engine to upload that cannot be read is reported with what to set" {
    const Stderr = @import("stand_in.zig").Stderr;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, android_dir ++ "/baseline/zzz");
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const executable = try std.fs.path.join(allocator, &.{ root, "bin", "zzzbench" });
    defer allocator.free(executable);
    const overrides: Overrides = .{ .label = "Linux", .probe = "NO_SUCH_PROBE", .engine = "NO_SUCH_ENGINE" };
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    const refused = supplied(allocator, io, executable, .engine, .baseline, overrides);
    const said = try stderr.take();
    try std.testing.expectError(error.IsDir, refused);
    try std.testing.expectEqualStrings(
        "zzzbench: Linux engine unavailable (IsDir); install the full zzzbench bundle or set NO_SUCH_ENGINE\n",
        said,
    );
}

test "a program that does not answer as an engine does is not one, whatever it says" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Says what it is asked to.
    try tmp.dir.writeFile(io, .{ .sub_path = "engine", .data = "#!/bin/sh\neval \"$1\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const path = try tmp.dir.realPathFileAlloc(io, "engine", allocator);
    defer allocator.free(path);
    for ([_][]const u8{ "", "echo 'usage: zzz'", "echo '{'", "echo '[]'", "echo '{}'", "head -c 20000 /dev/zero" }) |script| {
        try std.testing.expectError(error.InvalidEngineInfo, queryInfo(allocator, io, &.{ path, script }, .native));
    }
    const answer = "{\"engine\":\"zzz\",\"benchmark_protocol\":1,\"command\":\"bench-run\",\"backend\":\"cpu\",\"target\":\"" ++ contract.native_target ++ "\"}";
    const info = try queryInfo(allocator, io, &.{ path, "printf '%s' '" ++ answer ++ "'" }, .native);
    defer allocator.free(info);
    try std.testing.expectEqualStrings(answer, info);
    try std.testing.expectError(error.EngineInfoFailed, queryInfo(allocator, io, &.{ path, "exit 1" }, .native));
}

fn resolveFallback(gpa: std.mem.Allocator, executable: []const u8) !void {
    const path = try resolve(gpa, std.testing.io, executable, .engine, null, .i8mm);
    defer gpa.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "/baseline/zzz"));
}

test "a bundle that cannot be searched for want of memory is not a missing one" {
    const failing_allocator = @import("failing_allocator.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, android_dir ++ "/baseline");
    try tmp.dir.writeFile(io, .{ .sub_path = android_dir ++ "/baseline/zzz", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const executable = try std.fs.path.join(std.testing.allocator, &.{ root, "bin", "zzzbench" });
    defer std.testing.allocator.free(executable);
    try failing_allocator.checkEach(resolveFallback, .{executable});
}
