//! Whether what a screen drew fits its terminal, and the terminals every
//! screen is tried on. Used only by tests.

const std = @import("std");
const tui = @import("tuiz");

const theme = @import("theme.zig");

/// Both sides of every width at which a layout changes: the least there is
/// room for (56), the columns of the stats (64, 100), the double-size digits
/// (192), the widest drawn (200). The narrower ones get a message.
pub const widths = [_]u16{ 2, 20, 40, 55, 56, 57, 63, 64, 65, 79, 80, 99, 100, 101, 131, 132, 160, 191, 192, 199, 200, 201, 240 };
/// The same of the heights: the least (20), where the rows close up (28), and
/// the double-size digits (30).
pub const heights = [_]u16{ 1, 6, 10, 19, 20, 21, 22, 23, 24, 25, 27, 28, 29, 30, 31, 36, 47, 60, 120 };

pub fn viewport(cols: u16, rows: u16) tui.Viewport {
    return .fromWinsize(.{ .col = cols, .row = rows, .xpixel = 0, .ypixel = 0 }, theme.limits);
}

/// Fails unless `frame` stays inside the viewport it was drawn for. A row wider
/// than the terminal wraps, and a frame taller than it scrolls its first rows
/// away, which the next frame, drawn from the top, does not bring back.
/// `label` is printed with a failure.
pub fn expectFits(frame: []const u8, v: tui.Viewport, label: []const u8) !void {
    errdefer std.debug.print("in a terminal of {d}x{d}\n", .{ v.cols, v.rows });
    try expectRowsFit(frame, cellsFor(frame, v), label);
    const rows = std.mem.count(u8, frame, "\n") + 1;
    errdefer std.debug.print("{s}: {d} rows\n", .{ label, rows });
    try std.testing.expect(rows <= v.rows);
}

/// `expectFits` for a part of a frame, whose rows may be `cells` wide.
pub fn expectRowsFit(part: []const u8, cells: usize, label: []const u8) !void {
    var rows = std.mem.splitScalar(u8, part, '\n');
    var at: usize = 1;
    while (rows.next()) |row| : (at += 1) {
        const width = tui.cell.width(row);
        errdefer std.debug.print("{s}: row {d} is {d} cells wide, and {d} fit\n", .{ label, at, width, cells });
        try std.testing.expect(width <= cells);
    }
}

/// Whether `frame` is one row: what is said in place of a screen that its
/// terminal is too small for.
pub fn isMessage(frame: []const u8) bool {
    return std.mem.indexOfScalar(u8, frame, '\n') == null;
}

/// Rows end where the content does, which leaves the gutter free. Only a
/// message may take the whole width.
fn cellsFor(frame: []const u8, v: tui.Viewport) usize {
    return if (isMessage(frame)) v.cols else @min(v.cols, theme.margin + theme.rowWidth(v));
}

test "a frame has the width of its content, and a message that of its terminal" {
    for ([_][3]usize{ .{ 2, 2, 2 }, .{ 40, 40, 37 }, .{ 56, 56, 53 }, .{ 80, 80, 77 }, .{ 240, 240, 198 } }) |case| {
        const v = viewport(@intCast(case[0]), 30);
        try std.testing.expectEqual(case[1], cellsFor("too small", v));
        try std.testing.expectEqual(case[2], cellsFor("title\nrow", v));
    }
}
