//! The one place the bench decides how much sample history it keeps.
//!
//! Capacity bounds how far back `peak`/`avg` can see, and — because
//! the hero chart draws one cell per sample — how much of a wide chart
//! a filled history can cover. It is therefore never less than the
//! widest screen the layout draws: short of that, a full history would
//! still leave blank columns on the left of the chart forever.

const tui = @import("tuiz");

const viewport = @import("viewport.zig");

pub const capacity: usize = @max(256, viewport.limits.max_cols);

pub const Series = tui.Series(capacity);

test "a full history fills the widest chart the layout draws" {
    const std = @import("std");
    const widest = tui.Viewport.fromWinsize(.{
        .col = std.math.maxInt(u16),
        .row = 50,
        .xpixel = 0,
        .ypixel = 0,
    }, viewport.limits).content_w;
    var series: Series = .{};
    for (0..capacity) |_| series.push(1);
    var buf: [16 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try series.sparkline(&writer, widest);
    try std.testing.expectEqual(widest, tui.cell.width(writer.buffered()));
    try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, writer.buffered(), ' '));
}
