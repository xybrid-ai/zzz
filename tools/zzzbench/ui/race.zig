//! The race layout: one equal column per device, and no hero.
//!
//! The fastest column is in the accent colour. Columns stay in the order the
//! devices were selected in, unless the operator sorts them by average speed
//! with `s`. Like the hero, a column shows tokens and seconds rather than a
//! peak (`hero.writeRunStats`).

const std = @import("std");
const tui = @import("tuiz");

const engine_mod = @import("../engine.zig");
const Series = @import("../series.zig").Series;
const run_policy = @import("../run_policy.zig");
const hero = @import("hero.zig");
const theme = @import("theme.zig");
const tty = @import("../tty.zig");

/// Cells between columns, half of it the divider rule.
const col_gap: usize = 3;

/// The widest figure `hero.formatRate` produces, for which a column has room
/// whatever its rate is.
const number_template = "00.00";
/// Cells for the ` avg` that sits on the number's baseline.
const unit_w: usize = 4;

/// Cells the number needs at a given scale.
fn numberWidth(scale: usize) usize {
    return tui.bigtext.measure(number_template, scale) + unit_w;
}

/// Narrowest column worth drawing: enough for the number at its smallest.
const col_w_min: usize = 35;

/// Rows above and below the digits: name, derivation, SoC, a blank,
/// then the two lanes.
const chrome_rows: usize = 6;

/// Rows one column occupies at `scale`. Fixed per frame so every
/// column lines up whatever state its device is in.
pub fn rowsFor(scale: usize) usize {
    return chrome_rows + tui.bigtext.rows * scale;
}

/// The digit scale of every column. `grid_rows` is what the terminal has left
/// after the caller's own chrome.
pub fn digitScale(entries: usize, content_w: usize, grid_rows: usize) usize {
    const n = columnCount(entries, content_w);
    if (n == 0) return 1;
    const fits_width = columnWidth(n, content_w) >= numberWidth(2);
    const fits_height = grid_rows >= rowsFor(2);
    return if (fits_width and fits_height) 2 else 1;
}

/// One device in the race, the primary or a peer. It borrows its text and
/// histories for the frame.
pub const Entry = struct {
    name: []const u8,
    /// `SOC001`, or empty when the probe has not said.
    soc: []const u8,
    /// Running average tok/s. NaN when the device has not produced one, and
    /// after a run that failed, whose partial average is no result.
    rate: f32,
    tokens: u32,
    tokens_total: u32,
    elapsed_ns: u64,
    state: engine_mod.State,
    activity: []const u8 = "decoding",
    connected: bool = true,
    /// Decode-rate history — the column's upper lane.
    series: *const Series,
    /// What this device was asked to run, or null when the policy does not
    /// reach it. Shown because devices can run with different thread counts.
    policy: ?run_policy.Shown = null,
    /// Prime-core load, the column's lower lane, or null when the probe sends
    /// synthetic telemetry. Its samples and those of `series` are not taken at
    /// the same instants.
    prime: ?*const Series,
};

/// Index of the fastest entry, the earlier one in a tie, or null when nothing
/// has a rate yet.
fn leader(entries: []const Entry) ?usize {
    var best: ?usize = null;
    for (entries, 0..) |e, i| {
        if (!engine_mod.validTokS(e.rate)) continue;
        if (best == null or e.rate > entries[best.?].rate) best = i;
    }
    return best;
}

/// For a stable sort: entries without a rate go last.
pub fn fasterFirst(_: void, a: Entry, b: Entry) bool {
    if (!engine_mod.validTokS(a.rate)) return false;
    return !engine_mod.validTokS(b.rate) or a.rate > b.rate;
}

test "race sorting ranks measured speeds and keeps ties and idle devices stable" {
    var entries = [_]Entry{
        entry("idle", std.math.nan(f32), .never_ran),
        entry("slow", 20, .complete),
        entry("fast", 40, .complete),
        entry("tie", 20, .complete),
    };
    std.sort.insertion(Entry, &entries, {}, fasterFirst);
    try std.testing.expectEqualStrings("fast", entries[0].name);
    try std.testing.expectEqualStrings("slow", entries[1].name);
    try std.testing.expectEqualStrings("tie", entries[2].name);
    try std.testing.expectEqualStrings("idle", entries[3].name);
}

test "fast device numbers stay inside their split-view column" {
    for ([_]f32{ 2.41, 99.999, 306.49, 999.96, 9999, 1e10 }) |rate| {
        const value = entry("Mac", rate, .complete);
        for ([_]usize{ 1, 2 }) |scale| {
            for (0..tui.bigtext.rows * scale) |row| {
                var buf: [2048]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                try writeNumber(&out, value, row, true, scale);
                try std.testing.expect(tui.cell.width(out.buffered()) <= numberWidth(scale));
            }
        }
    }
}

/// Columns that fit `content_w`, capped at the number of devices.
pub fn columnCount(entries: usize, content_w: usize) usize {
    if (entries == 0) return 0;
    var n = entries;
    while (n > 1) : (n -= 1) {
        if (columnWidth(n, content_w) >= col_w_min) break;
    }
    return n;
}

fn columnWidth(n: usize, content_w: usize) usize {
    const gaps = (n - 1) * col_gap;
    return (content_w -| gaps) / n;
}

/// Draw the whole grid. `content_w` is the layout's content width, the
/// same one every other band is given.
pub fn render(canvas: *tui.Canvas, entries: []const Entry, content_w: usize, scale: usize) !void {
    if (entries.len == 0) return;
    const n = columnCount(entries.len, content_w);
    const col_w = columnWidth(n, content_w);
    // The fastest of the columns drawn: a narrow terminal may have dropped a
    // faster one, which the header's `(N shown)` tells.
    const lead = leader(entries[0..n]);
    const total = rowsFor(scale);

    var row: usize = 0;
    while (row < total) : (row += 1) {
        var line_buf: [tui.scratch_len]u8 = undefined;
        var lw: std.Io.Writer = .fixed(&line_buf);
        try tui.padWidth(&lw, theme.margin);

        for (entries[0..n], 0..) |e, i| {
            const start = theme.margin + i * (col_w + col_gap);
            try tui.cell.padTo(&lw, start);
            if (i > 0) {
                try lw.print("{s}│{s} ", .{ theme.rule, theme.reset });
            }
            const inner = col_w -| (if (i > 0) @as(usize, 2) else 0);
            try writeCell(&lw, e, row, inner, lead == i, scale);
        }
        try canvas.row(tui.cell.truncate(lw.buffered(), theme.margin + content_w));
    }
}

/// One row of one column. Each is built to fit `w`, though the caller clips it
/// too.
fn writeCell(lw: anytype, e: Entry, row: usize, w: usize, is_leader: bool, scale: usize) !void {
    const digit_rows = tui.bigtext.rows * scale;
    var text_buf: [256]u8 = undefined;
    // `PHONE01 ✓ done`
    if (row == 0) {
        try lw.writeAll(theme.text);
        try lw.writeAll(tty.fitted(&text_buf, e.name, w -| 11));
        try lw.writeAll(" ");
        return writeStatus(lw, e);
    }
    if (row <= digit_rows) return writeNumber(lw, e, row - 1, is_leader, scale);

    return switch (row - digit_rows) {
        // `320 tok · 5.58 s` — what the rate divides out of.
        1 => {
            try lw.writeAll(theme.label);
            try writeDerivation(lw, e, w);
            try lw.writeAll(theme.reset);
        },
        // `SOC001 · t8 · 198/320`
        2 => {
            try lw.writeAll(theme.label);
            var wrote = false;
            if (e.soc.len > 0) {
                try lw.writeAll(tty.fitted(&text_buf, e.soc, w -| 16));
                wrote = true;
            }
            if (e.policy) |policy| {
                if (wrote) try lw.writeAll(" · ");
                try lw.print("t{d}", .{policy.policy.threads});
                wrote = true;
            }
            if (e.tokens_total > 0) {
                if (wrote) try lw.writeAll(" · ");
                try lw.print("{d}/{d}", .{ @min(e.tokens, e.tokens_total), e.tokens_total });
            }
            try lw.writeAll(theme.reset);
        },
        3 => {}, // blank
        // Decode above load, as in the hero, and in other colours.
        4 => {
            try lw.writeAll(if (is_leader) theme.spark_lead else theme.spark_rest);
            // Scaled to the device's own peak: with a floor under the scale, as
            // a peer band has, a phone at 2.5 tok/s draws nothing.
            try e.series.chartRow(lw, 0, 1, w, e.series.maxRecent(w));
            try lw.writeAll(theme.reset);
        },
        else => {
            if (e.prime) |prime| {
                try lw.writeAll(theme.spark_prime);
                try prime.sparkline(lw, w);
                try lw.writeAll(theme.reset);
            }
        },
    };
}

/// One row of the rate in block glyphs, with ` avg` on the last.
fn writeNumber(lw: anytype, e: Entry, digit_row: usize, is_leader: bool, scale: usize) !void {
    const colour = if (is_leader) theme.accent else theme.sub;
    var buf: [16]u8 = undefined;
    const text = if (engine_mod.validTokS(e.rate))
        hero.formatRate(&buf, e.rate)
    else
        "";

    try lw.writeAll(colour);
    try tui.bigtext.writeRow(lw, text, digit_row, scale);
    try lw.writeAll(theme.reset);

    if (digit_row + 1 == tui.bigtext.rows * scale and text.len > 0) {
        try lw.print("{s}avg{s}", .{ theme.label, theme.reset });
    }
}

/// Written only if it fits whole: a token count can be of any length.
fn writeDerivation(lw: anytype, e: Entry, w: usize) !void {
    if (e.tokens == 0 and e.elapsed_ns == 0) return;
    var buf: [48]u8 = undefined;
    var dw: std.Io.Writer = .fixed(&buf);
    dw.print("{d} tok", .{e.tokens}) catch return;
    if (e.elapsed_ns > 0) {
        const secs = @as(f64, @floatFromInt(e.elapsed_ns)) / std.time.ns_per_s;
        dw.print(" · {d:.2} s", .{secs}) catch return;
    }
    const text = dw.buffered();
    if (tui.cell.width(text) > w) return;
    try lw.writeAll(text);
}

fn writeStatus(lw: anytype, e: Entry) !void {
    if (!e.connected) return lw.print("{s}○ offline{s}", .{ theme.red, theme.reset });
    switch (e.state) {
        .running => try lw.print("{s}● {s}{s}", .{ theme.accent, e.activity, theme.reset }),
        .complete => try lw.print("{s}✓ done{s}", .{ theme.green, theme.reset }),
        .failed => try lw.print("{s}✗ failed{s}", .{ theme.red, theme.reset }),
        .never_ran => try lw.print("{s}○ idle{s}", .{ theme.faint, theme.reset }),
    }
}

const testing = std.testing;

/// Shared by the tests, which leave it empty.
var test_series = Series{};

fn entry(name: []const u8, rate: f32, state: engine_mod.State) Entry {
    return .{
        .name = name,
        .soc = "SOC001",
        .rate = rate,
        .tokens = 320,
        .tokens_total = 320,
        .elapsed_ns = 5_584_642_233,
        .state = state,
        .series = &test_series,
        .prime = &test_series,
    };
}

fn widestRow(frame: []const u8) usize {
    var w: usize = 0;
    var it = std.mem.splitScalar(u8, frame, '\n');
    while (it.next()) |line| {
        const body = if (std.mem.endsWith(u8, line, "\x1b[K")) line[0 .. line.len - 3] else line;
        w = @max(w, tui.cell.width(body));
    }
    return w;
}

test "the fastest device is the one picked out" {
    const entries = [_]Entry{
        entry("PHONE01", 41.91, .running),
        entry("Pixel 8", 24.76, .complete),
        entry("Mac mini", 57.30, .complete),
    };
    try testing.expectEqual(@as(?usize, 2), leader(&entries));
}

test "a tie keeps the order it was given" {
    const entries = [_]Entry{
        entry("first", 42.0, .complete),
        entry("second", 42.0, .complete),
    };
    try testing.expectEqual(@as(?usize, 0), leader(&entries));
}

test "nothing leads until something has a rate" {
    const entries = [_]Entry{
        entry("a", std.math.nan(f32), .never_ran),
        entry("b", 0, .never_ran),
    };
    try testing.expect(leader(&entries) == null);
}

test "comparison charts remain visible for a slow device and blank without samples" {
    var history: Series = .{ .floor = 20 };
    var phone = entry("phone", 2.5, .complete);
    phone.series = &history;
    const chart_row = tui.bigtext.rows + 4;
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try writeCell(&out, phone, chart_row, 35, false, 1);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "▇") == null);
    history.push(2.5);
    out = .fixed(&buf);
    try writeCell(&out, phone, chart_row, 35, false, 1);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "▇") != null);
    try testing.expectEqual(@as(usize, 35), tui.cell.width(out.buffered()));
}

test "columns drop rather than shrink past legibility" {
    try testing.expectEqual(@as(usize, 3), columnCount(3, 160));
    try testing.expectEqual(@as(usize, 1), columnCount(3, 52));
    try testing.expectEqual(@as(usize, 0), columnCount(0, 120));
    for ([_]usize{ 52, 60, 80, 132, 196 }) |cw| {
        for (1..5) |devices| {
            const n = columnCount(devices, cw);
            try testing.expect(n >= 1 and n <= devices);
            if (n > 1) try testing.expect(columnWidth(n, cw) >= col_w_min);
        }
    }
}

test "no race row overruns its width, at any accepted terminal size" {
    const long = Entry{
        .name = "a-device-with-a-really-long-name",
        .soc = "A-Very-Long-System-On-Chip-Name",
        .rate = 1234.56,
        .tokens = 4_000_000,
        .tokens_total = 4_000_000,
        .elapsed_ns = 999_999_999_999,
        .state = .running,
        .series = &test_series,
        .prime = &test_series,
    };
    const entries = [_]Entry{ long, long, long, long };

    for ([_]usize{ 52, 56, 64, 80, 132, 196 }) |content_w| {
        for (1..entries.len + 1) |n| {
            var buf: [32768]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
            try render(&canvas, entries[0..n], content_w, 1);
            const w = widestRow(out.buffered());
            if (w > theme.margin + content_w) {
                std.debug.print(
                    "race overran: content_w={d} devices={d} widest={d}\n",
                    .{ content_w, n, w },
                );
                return error.RaceOverflowsWidth;
            }
            try testing.expectEqual(rowsFor(1), std.mem.count(u8, out.buffered(), "\n"));
        }
    }
}

test "a device name cannot inject terminal commands" {
    var evil = entry("pixel\x1b[2J", 12.0, .running);
    evil.soc = "\x1b]0;pwned\x07";
    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, &.{evil}, 120, 1);
    const text = out.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b]") == null);
}

test "an escape in one device's name does not move the column beside it" {
    var frames: [2][16384]u8 = undefined;
    var dividers: [2]usize = undefined;
    for ([_][]const u8{ "pixel", "\x1b[31m\x1b[1m\x1b[4mpixel in a long, long name" }, &frames, &dividers) |name, *frame, *divider| {
        var out: std.Io.Writer = .fixed(frame);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        var first = entry(name, 12.0, .running);
        first.soc = name;
        try render(&canvas, &.{ first, entry("pi", 10.0, .running) }, 96, 1);
        // The names' row, and the row with the SoC.
        var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
        const names = rows.next().?;
        divider.* = tui.cell.width(names[0..std.mem.indexOf(u8, names, "│").?]);
        while (rows.next()) |row| {
            const at = std.mem.indexOf(u8, row, "│") orelse continue;
            try testing.expectEqual(divider.*, tui.cell.width(row[0..at]));
        }
    }
    try testing.expectEqual(dividers[0], dividers[1]);
}

test "the rate is set in block glyphs, not text" {
    const entries = [_]Entry{entry("PHONE01", 41.91, .running)};
    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, &entries, 120, 1);
    const text = out.buffered();

    try testing.expect(std.mem.count(u8, text, "█") > 20);
    try testing.expect(std.mem.indexOf(u8, text, "41.91") == null);
    try testing.expect(std.mem.indexOf(u8, text, "avg") != null);
}

test "the leader is the only column in the accent" {
    const entries = [_]Entry{
        entry("slow", 24.76, .complete),
        entry("fast", 57.30, .complete),
    };
    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, &entries, 160, 1);
    const text = out.buffered();

    try testing.expect(std.mem.indexOf(u8, text, theme.spark_lead) != null);
    try testing.expect(std.mem.indexOf(u8, text, theme.spark_rest) != null);
    // The axis colour is too dim for a sparkline.
    try testing.expect(std.mem.indexOf(u8, text, theme.axis) == null);
}

test "every scale keeps its promised height" {
    // `dashboard.drawRace` reserves what `rowsFor` says.
    const entries = [_]Entry{ entry("a", 12.0, .running), entry("b", 34.0, .complete) };
    for ([_]usize{ 1, 2 }) |scale| {
        var buf: [32768]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        try render(&canvas, &entries, 160, scale);
        try testing.expectEqual(rowsFor(scale), std.mem.count(u8, out.buffered(), "\n"));
    }
}

test "the digit scale never outgrows the rows it was given" {
    for ([_]usize{ 52, 80, 132, 196 }) |content_w| {
        for (1..4) |devices| {
            for ([_]usize{ 8, 13, 15, 20, 40 }) |grid_rows| {
                const scale = digitScale(devices, content_w, grid_rows);
                if (scale == 2) try testing.expect(rowsFor(2) <= grid_rows);
            }
        }
    }
}

test "each column stacks a decode lane over a prime lane" {
    var decode = Series{};
    var load = Series{};
    for (0..40) |i| {
        decode.push(40.0 + @as(f32, @floatFromInt(i % 7)));
        load.push(@as(f32, @floatFromInt((i * 13) % 100)));
    }
    const entries = [_]Entry{.{
        .name = "PHONE01",
        .soc = "SOC001",
        .rate = 41.91,
        .tokens = 198,
        .tokens_total = 320,
        .elapsed_ns = 4_724_000_000,
        .state = .running,
        .series = &decode,
        .prime = &load,
    }};

    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, &entries, 120, 1);
    const text = out.buffered();

    // A single device leads, so its decode lane takes the accent.
    try testing.expect(std.mem.indexOf(u8, text, theme.spark_lead) != null);
    try testing.expect(std.mem.indexOf(u8, text, theme.spark_prime) != null);

    // On separate rows, decode above load.
    var decode_row: ?usize = null;
    var prime_row: ?usize = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (std.mem.indexOf(u8, line, theme.spark_lead) != null) decode_row = i;
        if (std.mem.indexOf(u8, line, theme.spark_prime) != null) prime_row = i;
    }
    try testing.expect(decode_row != null and prime_row != null);
    try testing.expect(decode_row.? < prime_row.?);
}

test "the accent goes to a column that is actually on screen" {
    const entries = [_]Entry{
        entry("first", 10.0, .complete),
        entry("second", 20.0, .complete),
        // Fastest, and the one a narrow viewport drops.
        entry("third", 99.0, .complete),
    };

    var buf: [16384]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    // Room for one column only.
    try render(&canvas, &entries, 52, 1);
    const text = out.buffered();

    try testing.expectEqual(@as(usize, 1), columnCount(entries.len, 52));
    try testing.expect(std.mem.indexOf(u8, text, theme.spark_lead) != null);
}
