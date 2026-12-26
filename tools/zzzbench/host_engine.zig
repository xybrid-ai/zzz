//! Which `zzz` engine this computer runs, for the commands that run one.

const std = @import("std");

const bundle = @import("bundle.zig");
const engine_mod = @import("engine.zig");
const tty = @import("tty.zig");

/// The engine this computer runs. `path` is empty when there is none.
pub const HostEngine = struct {
    path: []const u8,
    /// With `--engine-bin` or in the environment, not found with the bench.
    named: bool,
};

/// Both the build launcher and an installed TUI can find the local runner
/// automatically. One named on the command line always wins, then the
/// environment's. The path borrows from either or is in the process arena.
/// Null when the lookup failed, which it has reported.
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
    // Where this executable is, not what it was called. Started by
    // name through `PATH`, argv[0] is a bare `zzzbench` with no
    // directory in it, and the runner installed beside it was never
    // looked for.
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = if (std.process.executablePath(init.io, &exe_buf)) |len| exe_buf[0..len] else |_| argv0;
    // `bin/zzz` is an `apple_m1` build, which the engine's own feature
    // guard refuses on a Mac with i8mm: those take the bundle's i8mm one.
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
