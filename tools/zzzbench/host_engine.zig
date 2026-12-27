//! Which `zzz` engine this computer runs, for the commands that run one.

const std = @import("std");

const bundle = @import("bundle.zig");
const engine_mod = @import("engine.zig");
const tty = @import("tty.zig");

/// The engine this computer runs. `path` is empty when there is none.
const HostEngine = struct {
    path: []const u8,
    /// With `--engine-bin` or in the environment, not found with the bench.
    named: bool,
};

/// The engine `typed` names, else the environment's, else the one that is with
/// this executable. The path borrows from the first two or is in the process
/// arena. Null when the lookup failed, which it has reported.
pub fn find(init: std.process.Init, argv0: []const u8, workspace_path: []const u8, typed: []const u8) ?HostEngine {
    const named = if (typed.len > 0) typed else init.environ_map.get("ZZZBENCH_ENGINE_BIN") orelse "";
    if (named.len > 0) return .{ .path = named, .named = true };
    const found = installed(init, argv0, workspace_path) catch |err| {
        tty.diag("zzzbench: engine lookup failed: {s}\n", .{@errorName(err)});
        return null;
    };
    return .{ .path = found orelse "", .named = false };
}

fn installed(init: std.process.Init, argv0: []const u8, workspace_path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const arena = init.arena.allocator();
    // Where this executable is: when it is started through `PATH`, argv[0] has
    // no directory in it.
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = if (std.process.executablePath(init.io, &exe_buf)) |len| exe_buf[0..len] else |_| argv0;
    // A Mac with i8mm takes the bundle's i8mm build. The engine in `bin/zzz` is
    // an `apple_m1` one, which refuses to run there.
    if (bundle.hostTier()) |tier| {
        const bundled = bundle.hostEngine(arena, init.io, exe_path, workspace_path, tier) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => null,
        };
        if (bundled) |path| return path;
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = engine_mod.defaultBin(init.io, exe_path, workspace_path, null, &path_buf) orelse return null;
    return try arena.dupe(u8, path);
}
