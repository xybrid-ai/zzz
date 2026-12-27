//! The credit plate: a provider mark over the model it is running.
//!
//! Two rows of text go with the art: the model, then who made it and at what
//! precision. The engine is not named here, since the title bar names it.
//!
//! Drawn a row at a time, as the hero is: every column of a row is written
//! before the next row starts.

const std = @import("std");
const tui = @import("tuiz");

const mark_art = @import("mark.zig");
const theme = @import("theme.zig");
const tty = @import("../tty.zig");
const Mark = mark_art.Mark;

/// Rows of text under the art.
const text_rows: usize = 2;
/// Blank row between the art and the text.
const gap_rows: usize = 1;

/// Cells a text line is cut to. A model name has no limit of its own, and the
/// width of the plate comes out of the chart.
const text_w_max: usize = 28;

/// Cells of art a plate can hold, which is what the buffer for a row of it is
/// sized from: art is wider than `text_w_max`, and its colours take far more
/// bytes than text does.
pub const max_plate_w: usize = mark_art.max_cells;

/// Scratch for one text line: `tty.fitted` cuts to what the buffer holds, and
/// a code point takes at most four bytes.
const TextBuf = [4 * text_w_max]u8;

/// How the art and its two text lines are arranged.
pub const Layout = enum {
    /// Art over the text, both centred: for a plate in a column of its own,
    /// where width is scarce.
    stacked,
    /// Art with the text beside it: for a plate above the number, where rows
    /// are scarce.
    beside,
};

/// Cells between the art and text set beside it.
const beside_gap: usize = 2;
/// Least cells of text worth setting beside the art. With fewer the caller
/// picks `stacked` or drops the plate.
pub const beside_text_min: usize = 8;

pub const Credit = struct {
    mark: Mark,
    layout: Layout = .stacked,
    /// A smaller cut of the same mark, for when `mark` would tower over the
    /// headline digits. Null for a mark with none, which is then dropped.
    mark_sm: ?Mark = null,
    /// `Neutrino-0.6B` — the headline, brightest row.
    model: []const u8,
    /// `Example · Q4_K_M` — who made it and at what precision.
    detail: []const u8,

    /// The largest cut of this mark within `max_art_rows`, or null if even
    /// the smallest is too tall. Below 200 columns the digits are at single
    /// size and allow five rows of art, less than most marks need.
    pub fn forDigits(self: Credit, max_art_rows: usize) ?Credit {
        if (self.mark.rows() <= max_art_rows) return self;
        const small = self.mark_sm orelse return null;
        if (small.rows() > max_art_rows) return null;
        var out = self;
        out.mark = small;
        return out;
    }

    /// Widest of the two credit lines, filtered and clamped.
    fn textWidth(self: Credit) usize {
        var w: usize = 0;
        for ([_][]const u8{ self.model, self.detail }) |s| {
            var buf: TextBuf = undefined;
            w = @max(w, tui.cell.width(tty.fitted(&buf, s, text_w_max)));
        }
        return w;
    }

    /// Cells the plate occupies.
    pub fn width(self: Credit) usize {
        return switch (self.layout) {
            .stacked => @max(self.mark.cols(), self.textWidth()),
            .beside => self.mark.cols() + beside_gap + self.textWidth(),
        };
    }

    /// Rows the plate occupies.
    pub fn rows(self: Credit) usize {
        return switch (self.layout) {
            .stacked => self.mark.rows() + gap_rows + text_rows,
            .beside => @max(self.mark.rows(), text_rows),
        };
    }
};

/// Write row `r` of the plate into `lw`, padded to exactly `plate_w` cells so
/// that whatever follows on the line starts in its column. A row past the
/// plate's height is blank.
pub fn writeRow(lw: anytype, c: Credit, plate_w: usize, r: usize) !void {
    const start = tui.cell.width(lw.buffered());
    if (c.layout == .beside) {
        try writeBesideRow(lw, c, start, plate_w, r);
        try tui.cell.padTo(lw, start + plate_w);
        return;
    }

    const art_rows = c.mark.rows();
    if (r < art_rows) {
        try tui.padWidth(lw, centreOffset(c.mark.cols(), plate_w));
        try c.mark.writeRow(lw, r);
    } else if (r >= art_rows + gap_rows) {
        const i = r - art_rows - gap_rows;
        if (i < text_rows) {
            const text = if (i == 0) c.model else c.detail;
            const color = if (i == 0) theme.text else theme.sub;
            var text_buf: TextBuf = undefined;
            const cut = tty.fitted(&text_buf, text, @min(plate_w, text_w_max));
            try tui.padWidth(lw, centreOffset(tui.cell.width(cut), plate_w));
            try lw.writeAll(color);
            try lw.writeAll(cut);
            try lw.writeAll(theme.reset);
        }
    }

    try tui.cell.padTo(lw, start + plate_w);
}

/// `[art] model` / `[art] detail` — the text set beside the mark and
/// centred against its height.
fn writeBesideRow(lw: anytype, c: Credit, start: usize, plate_w: usize, r: usize) !void {
    const art_rows = c.mark.rows();
    const art_w = c.mark.cols();
    if (r < art_rows) try c.mark.writeRow(lw, r);

    const text_top = (art_rows -| text_rows) / 2;
    if (r < text_top or r - text_top >= text_rows) return;
    // The column may be narrower than the plate asked for. Only the text can
    // be cut.
    const room = plate_w -| (art_w + beside_gap);
    if (room == 0) return;

    const i = r - text_top;
    const text = if (i == 0) c.model else c.detail;
    const color = if (i == 0) theme.text else theme.sub;
    var text_buf: TextBuf = undefined;
    const cut = tty.fitted(&text_buf, text, @min(room, text_w_max));
    try tui.cell.padTo(lw, start + art_w + beside_gap);
    try lw.writeAll(color);
    try lw.writeAll(cut);
    try lw.writeAll(theme.reset);
}

fn centreOffset(w: usize, outer: usize) usize {
    return if (w < outer) (outer - w) / 2 else 0;
}

const testing = std.testing;

const test_mark = Mark{ .bitmap = .{
    .w = 6,
    .h = 4,
    .px = &(.{tui.logo.transparent} ** 24),
} };

fn testCredit() Credit {
    return .{
        .mark = test_mark,
        .model = "Neutrino-0.6B",
        .detail = "Example · Q4_K_M",
    };
}

test "the plate is as wide as its widest line, art included" {
    const c = testCredit();
    // `Example · Q4_K_M` is 16 cells; the art is 6.
    try testing.expectEqual(@as(usize, 16), c.width());
    try testing.expectEqual(@as(usize, 2 + 1 + 2), c.rows());
}

test "every row is padded to the plate width, drawn or not" {
    const c = testCredit();
    const plate_w = c.width();
    var r: usize = 0;
    while (r < c.rows() + 3) : (r += 1) {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeRow(&w, c, plate_w, r);
        try testing.expectEqual(plate_w, tui.cell.width(w.buffered()));
    }
}

test "a plate row respects a caller's existing column" {
    // `padTo` takes a column of the line, not of the plate.
    const c = testCredit();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try tui.padWidth(&w, 7);
    try writeRow(&w, c, c.width(), 0);
    try testing.expectEqual(7 + c.width(), tui.cell.width(w.buffered()));
}

test "an overlong model name is cut rather than widening the plate" {
    var c = testCredit();
    c.model = "a-model-name-far-longer-than-any-plate-should-carry";
    try testing.expectEqual(text_w_max, c.width());

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRow(&w, c, c.width(), c.mark.rows() + gap_rows);
    try testing.expectEqual(text_w_max, tui.cell.width(w.buffered()));
}

test "control bytes in credit text cannot widen the plate" {
    // `cell.width` counts an escape as no cells, and sanitizing it leaves a
    // `?` that takes one.
    var c = testCredit();
    c.model = "\x1b[31mowned\x1b[0m";
    c.detail = "\x1b]0;title\x07x";

    const plate_w = c.width();
    var r: usize = 0;
    while (r < c.rows()) : (r += 1) {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeRow(&w, c, plate_w, r);
        try testing.expectEqual(plate_w, tui.cell.width(w.buffered()));
    }
}

test "a mark too tall for the digits shrinks before it is dropped" {
    const tall = Mark{ .bitmap = .{ .w = 4, .h = 14, .px = &(.{tui.logo.transparent} ** 56) } }; // 7 rows
    const small = Mark{ .bitmap = .{ .w = 4, .h = 10, .px = &(.{tui.logo.transparent} ** 40) } }; // 5 rows

    var c = testCredit();
    c.mark = tall;
    c.mark_sm = small;

    // Roomy: the preferred cut is kept.
    try testing.expectEqual(@as(usize, 7), c.forDigits(11).?.mark.rows());
    try testing.expectEqual(@as(usize, 7), c.forDigits(7).?.mark.rows());
    // Tight: it shrinks rather than vanishing.
    try testing.expectEqual(@as(usize, 5), c.forDigits(6).?.mark.rows());
    try testing.expectEqual(@as(usize, 5), c.forDigits(5).?.mark.rows());
    // Tighter than even the small cut: nothing is drawn.
    try testing.expect(c.forDigits(4) == null);

    var no_small = c;
    no_small.mark_sm = null;
    try testing.expect(no_small.forDigits(7) != null);
    try testing.expect(no_small.forDigits(5) == null);
}

test "a beside plate sets its text next to the art, not under it" {
    var c = testCredit();
    c.layout = .beside;
    // Two rows of art, so the layout is as tall as the art and no more.
    try testing.expectEqual(c.mark.rows(), c.rows());
    try testing.expectEqual(
        c.mark.cols() + beside_gap + tui.cell.width("Example · Q4_K_M"),
        c.width(),
    );

    // Every row is padded to the plate width, from wherever the line was.
    const plate_w = c.width();
    for ([_]usize{ 0, 9 }) |indent| {
        var r: usize = 0;
        while (r < c.rows() + 2) : (r += 1) {
            var buf: [4096]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try tui.padWidth(&w, indent);
            try writeRow(&w, c, plate_w, r);
            try testing.expectEqual(indent + plate_w, tui.cell.width(w.buffered()));
        }
    }
}

test "a beside plate cuts its text when the column is short" {
    var c = testCredit();
    c.layout = .beside;
    const narrow = c.mark.cols() + beside_gap + 4;
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRow(&w, c, narrow, 0);
    try testing.expectEqual(narrow, tui.cell.width(w.buffered()));
}
