//! Compatibility entry point for the deferred artwork gallery.
const std = @import("std");
const tty = @import("tty.zig");

const message = "zzzbench: artwork is not included in this build; logos are deferred.\n";

pub fn run() !void {
    try tty.write(message);
}

test "the deferred artwork preview is plain text" {
    try std.testing.expect(std.mem.indexOfScalar(u8, message, 0x1b) == null);
}
