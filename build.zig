const std = @import("std");

/// The v1 runtime bundle layout, for packages that assemble bundles. A
/// dependent build.zig reads it as `@import("zzz").bundle_layout`.
pub const bundle_layout = struct {
    const layout = @import("tools/zzzbench/bundle.zig");
    pub const android_dir = layout.android_dir;
    pub const macos_dir = layout.macos_dir;
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = @import("build_support.zig").add(b, .{
        .target = target,
        .optimize = optimize,
        .is_macos = target.result.os.tag == .macos,
        .strip = b.option(bool, "strip", "Strip installed tools") orelse false,
    });
}
