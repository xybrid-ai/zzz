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

/// The first launches each run one of `stand_ins`, shell scripts, in place of
/// their commands. The next fails with `failure`, and any after it with
/// `error.FileNotFound`: a caller that goes on past the failure cannot end in
/// it by accident.
pub fn spawnAfter(comptime stand_ins: []const []const u8, comptime failure: std.process.SpawnError) std.Io {
    const Launches = struct {
        var count: std.atomic.Value(usize) = .init(0);

        fn launch(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            recordCommand(options.argv);
            const index = count.fetchAdd(1, .monotonic);
            if (stand_ins.len > 0 and index < stand_ins.len) {
                var stand_in = options;
                stand_in.argv = &.{ "/bin/sh", "-c", stand_ins[index] };
                return std.testing.io.vtable.processSpawn(userdata, stand_in);
            }
            return if (index == stand_ins.len) failure else error.FileNotFound;
        }
    };
    Launches.count.store(0, .monotonic);
    return replacing("processSpawn", Launches.launch);
}

/// For `lastCommand`, which only a test with one launch at a time can use.
var command_buf: [512]u8 = undefined;
var command_len: usize = 0;

/// The last command `spawnAfter` was asked for, its arguments joined by
/// spaces. Valid until the next launch.
pub fn lastCommand() []const u8 {
    return command_buf[0..command_len];
}

fn recordCommand(argv: []const []const u8) void {
    var writer: std.Io.Writer = .fixed(&command_buf);
    for (argv, 0..) |arg, i| {
        if (i > 0) writer.writeByte(' ') catch break;
        writer.writeAll(arg) catch break;
    }
    command_len = writer.end;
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

/// Every file creation fails with `failure`; directories can still be made.
pub fn createFile(comptime failure: std.Io.File.OpenError) std.Io {
    return replacing("dirCreateFile", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
            return failure;
        }
    }.fail);
}

/// Every write to a file, a standard stream included, fails with `failure`;
/// files can still be created.
pub fn write(comptime failure: std.Io.File.Writer.Error) std.Io {
    return replacing("operate", struct {
        fn fail(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            return switch (operation) {
                // A cancelation is the operation's own error, not the file's.
                .file_write_streaming => if (failure == error.Canceled)
                    error.Canceled
                else
                    .{ .file_write_streaming = @errorCast(failure) },
                else => std.testing.io.vtable.operate(userdata, operation),
            };
        }
    }.fail);
}

/// Every rename fails with `failure`, and what it would have moved stays put.
pub fn rename(comptime failure: std.Io.Dir.RenameError) std.Io {
    return replacing("dirRename", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8) std.Io.Dir.RenameError!void {
            return failure;
        }
    }.fail);
}

/// Every directory open fails with `failure`, whether it exists or not.
pub fn openDir(comptime failure: std.Io.Dir.OpenError) std.Io {
    return replacing("dirOpenDir", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            return failure;
        }
    }.fail);
}

/// Opening the directory `name` in another one fails with `failure`; every
/// other open is real.
pub fn openDirNamed(comptime name: []const u8, comptime failure: std.Io.Dir.OpenError) std.Io {
    return replacing("dirOpenDir", struct {
        fn open(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            if (std.mem.eql(u8, std.fs.path.basename(path), name)) return failure;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, path, options);
        }
    }.open);
}

/// Every access check fails with `failure`, whatever the path.
pub fn access(comptime failure: std.Io.Dir.AccessError) std.Io {
    return replacing("dirAccess", struct {
        fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.AccessOptions) std.Io.Dir.AccessError!void {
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
