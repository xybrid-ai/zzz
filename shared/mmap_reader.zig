const std = @import("std");

/// A file mapped read-only into memory.
pub const MmapReader = struct {
    /// The whole file. It, and any slice of it, is valid until `deinit`.
    data: []align(std.heap.page_size_min) const u8,

    pub fn init(path: []const u8) !MmapReader {
        var threaded: std.Io.Threaded = .init_single_threaded;
        const io = threaded.io();
        // macOS calls mapping a directory an invalid argument, which `mmap` below
        // takes for a mistake of its caller and panics.
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.size == 0) return error.EmptyFile;
        const length = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        return .{ .data = try std.posix.mmap(
            null,
            length,
            .{ .READ = true },
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        ) };
    }

    pub fn deinit(self: MmapReader) void {
        std.posix.munmap(self.data);
    }
};
