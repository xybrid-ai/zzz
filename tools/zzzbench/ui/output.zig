//! The OUTPUT panel: the last lines of the text the model generated. That
//! text comes from a model by way of a probe, so nothing of it reaches the
//! terminal unsanitized, and every row is clipped to the panel.

const std = @import("std");
const tui = @import("tuiz");

const theme = @import("theme.zig");

/// Rows of generated text.
pub const text_rows: usize = 4;

/// Rows the panel occupies: a blank that sets it off from the rule above, the
/// section heading, the text, and a blank or a note beneath.
pub const rows: usize = text_rows + 3;

/// Longest line the wrapper emits; the dashboard is never wider than 200
/// columns.
const max_line_cells: usize = 240;

/// Bytes of the tail the panel looks at: every row at its widest, at the four
/// bytes the longest code point takes.
const considered_bytes: usize = text_rows * max_line_cells * 4;

pub const Panel = struct {
    /// The retained tail of the run's output, borrowed for the frame.
    text: []const u8,
    /// Older text was dropped to make room.
    truncated: bool,
    /// The engine has ended its output; no more will arrive.
    complete: bool,
    /// A chunk went missing on the way here. The panel says so, because the
    /// text around it can read as if nothing did.
    gap: bool,
    /// A run is in flight, so an empty panel means "not yet".
    running: bool,
};

pub fn render(canvas: *tui.Canvas, panel: Panel, content_w: usize) !void {
    try canvas.blank();
    try canvas.section("OUTPUT", content_w);

    if (panel.text.len == 0) {
        try writeNote(canvas, if (panel.running)
            "waiting for the first token..."
        else
            "no output captured — run with --prompt to ask for text", content_w);
        var blanks: usize = text_rows - 1;
        while (blanks > 0) : (blanks -= 1) try canvas.blank();
        try canvas.blank();
        return;
    }

    // Sanitized before it is wrapped: `cell.width` counts an escape as no
    // cells, and `sanitize` turns it into a `?` that takes one.
    var clean_buf: [considered_bytes]u8 = undefined;
    const clean = filterKeepingNewlines(&clean_buf, tail(panel.text));

    var lines: [text_rows][]const u8 = @splat("");
    const count = lastLines(clean, content_w, &lines);

    for (lines[0..count]) |line| try writeText(canvas, line, content_w);
    var pad = text_rows - count;
    while (pad > 0) : (pad -= 1) try canvas.blank();

    if (panel.truncated or panel.gap) {
        try writeNote(canvas, if (panel.gap)
            "chunks were dropped in transit — text is incomplete"
        else
            "showing the tail; earlier output was dropped", content_w);
    } else {
        try canvas.blank();
    }
}

/// `text` sanitized into `buf`, except for its newlines: `sanitize` replaces
/// them like any control byte, but here they are the model's own line breaks,
/// which `lastLines` turns into rows. What does not fit `buf` is dropped.
fn filterKeepingNewlines(buf: []u8, text: []const u8) []const u8 {
    var used: usize = 0;
    var rest = text;
    while (rest.len > 0 and used < buf.len) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const clean = tui.sanitize.into(buf[used..], rest[0..nl]);
        used += clean.len;
        if (nl == rest.len) break;
        if (used < buf.len) {
            buf[used] = '\n';
            used += 1;
        }
        rest = rest[nl + 1 ..];
    }
    return buf[0..used];
}

/// The last `considered_bytes` of `text`, advanced to a code-point
/// boundary so the cut never lands mid-glyph.
fn tail(text: []const u8) []const u8 {
    if (text.len <= considered_bytes) return text;
    var start = text.len - considered_bytes;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

fn writeText(canvas: *tui.Canvas, line: []const u8, content_w: usize) !void {
    // Holds the whole tail, not a row's width of it: combining code points
    // take bytes and no cells, so a line of them can be as long as the tail.
    var buf: [considered_bytes + 64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try tui.padWidth(&w, theme.margin);
    try w.writeAll(theme.text);
    try w.writeAll(tui.cell.truncate(line, content_w));
    try w.writeAll(tui.color.reset);
    try canvas.row(w.buffered());
}

/// Clipped like every other row: the longest note is 52 cells, and the
/// narrowest panel has 51.
fn writeNote(canvas: *tui.Canvas, note: []const u8, content_w: usize) !void {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try tui.padWidth(&w, theme.margin);
    try w.writeAll(theme.faint);
    try w.writeAll(tui.cell.truncate(note, content_w));
    try w.writeAll(tui.color.reset);
    try canvas.row(w.buffered());
}

/// Wraps `text` to `width` and keeps the last `out.len` lines, in order, as
/// slices of `text`. Returns how many were filled.
///
/// A line breaks at a newline, else at the last space that fits, else inside
/// the word: a URL or CJK text can have no space at all.
fn lastLines(text: []const u8, width: usize, out: [][]const u8) usize {
    const w = @max(1, @min(width, max_line_cells));
    var ring_len: usize = 0;
    var next: usize = 0;

    var rest = text;
    while (rest.len > 0) {
        const line = takeLine(rest, w);
        out[next] = trimTrailingSpaces(rest[0..line.len]);
        next = (next + 1) % out.len;
        if (ring_len < out.len) ring_len += 1;
        rest = rest[line.advance..];
    }

    if (ring_len < out.len) return ring_len;

    // `out` was used as a ring, whose oldest line is at `next`.
    var ordered: [64][]const u8 = undefined;
    std.debug.assert(out.len <= ordered.len);
    for (0..ring_len) |i| ordered[i] = out[(next + i) % out.len];
    for (0..ring_len) |i| out[i] = ordered[i];
    return ring_len;
}

/// Some terminals show coloured trailing spaces.
fn trimTrailingSpaces(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and s[end - 1] == ' ') end -= 1;
    return s[0..end];
}

const Take = struct {
    /// Bytes of `text` that belong to this line.
    len: usize,
    /// Bytes to skip to reach the next line, including a consumed
    /// newline or the space that was broken on.
    advance: usize,
};

fn takeLine(text: []const u8, width: usize) Take {
    var cells: usize = 0;
    var i: usize = 0;
    var last_space: ?usize = null;

    while (i < text.len) {
        if (text[i] == '\n') return .{ .len = i, .advance = i + 1 };
        if (text[i] == ' ') last_space = i;

        // The unit `truncate` measures by, which keeps an emoji and its
        // presentation selector together.
        const unit = tui.cell.step(text[i..]);
        const end = @min(text.len, i + @max(unit.bytes, 1));
        cells += unit.cells;
        if (cells > width) {
            if (last_space) |s| return .{ .len = s, .advance = s + 1 };
            // A double-width glyph overflows a one-cell line on its own, and
            // breaking before it would never advance.
            if (i == 0) return .{ .len = end, .advance = end };
            return .{ .len = i, .advance = i };
        }
        i = end;
    }
    return .{ .len = text.len, .advance = text.len };
}

test "wrapping breaks on spaces and keeps whole words" {
    var lines: [4][]const u8 = @splat("");
    const n = lastLines("the bonsai is a full tree", 12, &lines);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("the bonsai", lines[0]);
    try std.testing.expectEqualStrings("is a full", lines[1]);
    try std.testing.expectEqualStrings("tree", lines[2]);
}

test "a word longer than the width hard-breaks rather than vanishing" {
    var lines: [4][]const u8 = @splat("");
    const n = lastLines("aaaaaaaaaa", 4, &lines);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("aaaa", lines[0]);
    try std.testing.expectEqualStrings("aaaa", lines[1]);
    try std.testing.expectEqualStrings("aa", lines[2]);
}

test "the model's own newlines are honoured" {
    var lines: [4][]const u8 = @splat("");
    const n = lastLines("one\ntwo", 40, &lines);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("one", lines[0]);
    try std.testing.expectEqualStrings("two", lines[1]);
}

test "only the last lines survive, in order" {
    var lines: [4][]const u8 = @splat("");
    const n = lastLines("l1\nl2\nl3\nl4\nl5\nl6", 40, &lines);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("l3", lines[0]);
    try std.testing.expectEqualStrings("l4", lines[1]);
    try std.testing.expectEqualStrings("l5", lines[2]);
    try std.testing.expectEqualStrings("l6", lines[3]);
}

test "an escape in model output is neutralised, not rendered" {
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    // OSC 52 would write the user's clipboard from a model's output.
    try render(&canvas, .{
        .text = "safe\x1b]52;c;cGF5bG9hZA==\x07tail",
        .truncated = false,
        .complete = true,
        .gap = false,
        .running = false,
    }, 60);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b]") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "safe") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "tail") != null);
}

test "a newline the model wrote breaks a row; an escape does not survive" {
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, .{
        .text = "first\x1b[2Jline\nsecond line",
        .truncated = false,
        .complete = true,
        .gap = false,
        .running = false,
    }, 60);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "second line") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "line?second") == null);
    // A `?` stands where the ESC was; the rest is text like any other.
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "first?[2Jline") != null);
}

test "the panel spends exactly the rows it advertises" {
    for ([_]Panel{
        .{ .text = "", .truncated = false, .complete = false, .gap = false, .running = true },
        .{ .text = "short", .truncated = false, .complete = true, .gap = false, .running = false },
        .{ .text = "l1\nl2\nl3\nl4\nl5\nl6", .truncated = true, .complete = true, .gap = false, .running = false },
        .{ .text = "dropped", .truncated = false, .complete = true, .gap = true, .running = false },
    }) |panel| {
        var buf: [16384]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        try render(&canvas, panel, 60);
        try std.testing.expectEqual(rows, std.mem.count(u8, out.buffered(), "\n"));
    }
}

test "an emoji presentation pair never splits at a wrap" {
    const pair = "\u{2764}\u{FE0F}"; // ❤ + VS16: one two-cell glyph
    var text_buf: [128]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&text_buf);
    // Words sized so the pair lands exactly at the width limit.
    try tw.writeAll("abcd " ++ pair ++ pair ++ " tail");

    var lines: [4][]const u8 = @splat("");
    const n = lastLines(tw.buffered(), 6, &lines);
    for (lines[0..n]) |line| {
        if (std.mem.endsWith(u8, line, "\u{2764}")) return error.SplitPresentation;
        try std.testing.expect(tui.cell.width(line) <= 6);
    }
}

test "model output stuffed with zero-width marks renders instead of failing" {
    var text_buf: [3000]u8 = undefined;
    text_buf[0] = 'a';
    var i: usize = 1;
    while (i + 2 <= text_buf.len) : (i += 2) {
        text_buf[i] = 0xCC; // U+0300 combining grave accent
        text_buf[i + 1] = 0x80;
    }

    var buf: [32768]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, .{
        .text = text_buf[0..i],
        .truncated = false,
        .complete = true,
        .gap = false,
        .running = false,
    }, 60);
    try std.testing.expectEqual(rows, std.mem.count(u8, out.buffered(), "\n"));
}

test "notes clip to the panel width like every other row" {
    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, .{
        .text = "",
        .truncated = false,
        .complete = false,
        .gap = false,
        .running = false,
    }, 51);

    var it = std.mem.splitScalar(u8, out.buffered(), '\n');
    while (it.next()) |line| {
        try std.testing.expect(tui.cell.width(line) <= theme.margin + 51);
    }
}
