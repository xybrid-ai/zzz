//! `std.testing.io` with one operation made to fail, for tests of what a
//! caller does when this machine fails rather than the device it asks.

const std = @import("std");

/// Every process launch fails with `failure`, whatever the command.
pub fn spawn(comptime failure: std.process.SpawnError) std.Io {
    return replacing("processSpawn", struct {
        fn fail(_: ?*anyopaque, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            return failure;
        }
    }.fail);
}

/// Every path resolution fails with `failure`, whether the path exists or not.
pub fn realPath(comptime failure: std.Io.Dir.RealPathFileError) std.Io {
    return replacing("dirRealPathFile", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: []u8) std.Io.Dir.RealPathFileError!usize {
            return failure;
        }
    }.fail);
}

/// Every file open fails with `failure`, whether the file exists or not.
pub fn openFile(comptime failure: std.Io.File.OpenError) std.Io {
    return replacing("dirOpenFile", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            return failure;
        }
    }.fail);
}

/// The table outlives the returned `Io`: there is one per operation and
/// replacement.
fn replacing(comptime operation: []const u8, comptime replacement: anytype) std.Io {
    const Table = struct {
        const name = operation;
        const function = replacement;
        var vtable: std.Io.VTable = undefined;
    };
    const real = std.testing.io;
    Table.vtable = real.vtable.*;
    @field(Table.vtable, Table.name) = Table.function;
    return .{ .userdata = real.userdata, .vtable = &Table.vtable };
}
