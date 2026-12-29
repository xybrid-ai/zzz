//! `zzzbench --logos`: says that this build has no artwork to show.

const std = @import("std");
const tty = @import("tty.zig");

const message = "zzzbench: artwork is not included in this build; logos are deferred.\n";

/// Fails with what kept stdout from taking the message, such as a full disk.
pub fn run(io: std.Io) std.Io.File.Writer.Error!void {
    var buffer: [message.len]u8 = undefined;
    var stdout = tty.output(io, &buffer);
    stdout.interface.writeAll(message) catch return stdout.err.?;
    stdout.interface.flush() catch return stdout.err.?;
}

test "the deferred artwork preview is plain text" {
    try std.testing.expect(std.mem.indexOfScalar(u8, message, 0x1b) == null);
}

test "a message stdout does not take fails with the reason" {
    try std.testing.expectError(error.NoSpaceLeft, run(@import("failing_io.zig").write(error.NoSpaceLeft)));
}
