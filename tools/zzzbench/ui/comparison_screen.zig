//! The screen a comparison runs behind, which takes minutes on a phone: the
//! engine and the round that are running, what the finished repetitions
//! measured, and the tokens of a streaming adapter as they arrive.
//!
//! It works out no figure of its own. Everything drawn is in the `View` it is
//! given, so the screen, the table and the receipt cannot differ.

const std = @import("std");
const tui = @import("tuiz");

const plan_mod = @import("../comparison/plan.zig");
const result_mod = @import("../comparison/result.zig");
const table = @import("../comparison/table.zig");
const test_viewport = @import("test_viewport.zig");
const theme = @import("theme.zig");
const title_bar = @import("title_bar.zig");
const tty = @import("../tty.zig");

const frame_buf_size: usize = 64 * 1024;

/// How wide the parts of an engine's row are, in cells: one set for the header
/// and every row under it, so that the columns line up.
const Columns = struct {
    label: usize = label_max,
    /// The rounds, or the two spreads that take their place.
    rounds: usize,
    /// One round: its glyph, and a space after it while there is room.
    round: usize = 2,
    /// A rate, its ratio, and what keeps the next rate off them.
    metric: usize = 15,

    const label_max = 18;
    const label_min = 4;
    const rounds_min = 14;
    /// `1234.56 1.06x`.
    const metric_shown = 13;

    /// Each row draws `rounds` rounds, none if it draws spreads, and has
    /// `note` cells left after its last rate.
    fn fit(rounds: usize, note: usize, content_w: usize) Columns {
        const open: Columns = .{ .rounds = @max(rounds_min, 2 * rounds) };
        if (open.label + open.rounds + open.metric + metric_shown + note <= content_w) return open;
        // Closed up, the label takes what is left: the figures are what the
        // screen is for.
        var closed: Columns = .{ .rounds = rounds_min, .metric = metric_shown + 1 };
        if (2 * rounds > rounds_min) {
            closed.round = 1;
            closed.rounds = @max(rounds_min, rounds + 1);
        }
        closed.label = std.math.clamp(content_w -| (closed.rounds + closed.metric + metric_shown + note), label_min, label_max);
        return closed;
    }

    /// The cells of `label` that text may fill. Closed up, one keeps it off
    /// the rounds.
    fn labelText(self: Columns) usize {
        return if (self.label < label_max) self.label - 1 else self.label;
    }
};

/// ` 17✗`: `writeFailures` at its shortest, after a run in which all failed.
const failures_cells = 4;

/// Repetition cells, in the order a reader scans them.
const Cell = enum {
    pending,
    running,
    done,
    failed,

    fn glyph(self: Cell) []const u8 {
        return switch (self) {
            .pending => "·",
            .running => "▸",
            .done => "✓",
            .failed => "✗",
        };
    }

    fn color(self: Cell) []const u8 {
        return switch (self) {
            .pending => theme.faint,
            .running => theme.accent,
            .done => theme.sub,
            .failed => theme.red,
        };
    }
};

pub const max_arms: usize = plan_mod.arms_max;
pub const max_cells: usize = plan_mod.reps_max + 1;

pub const Arm = struct {
    label: []const u8 = "",
    cells: [max_cells]Cell = @splat(.pending),
    cell_count: usize = 0,
    /// Aggregates, once the run is over and the arm earned them.
    metrics: result_mod.Metrics = .initFill(.{}),
    failures: usize = 0,
};

/// What the arm that is running reports. Only a streaming adapter reports
/// progress.
pub const Live = struct {
    arm: usize = 0,
    round: u8 = 0,
    phase: u8 = 255,
    token_index: u32 = 0,
    tokens_total: u32 = 0,
    prefill_tps: f64 = 0,
    decode_tps: f64 = 0,
};

pub const View = struct {
    device: []const u8 = "",
    model: []const u8 = "",
    reps: u8 = 3,
    stat: []const u8 = "mean",
    threads: u32 = 0,
    /// Null for a text prompt.
    n_prompt: ?u32 = 0,
    n_generate: u32 = 0,
    arms: [max_arms]Arm = @splat(.{}),
    arm_count: usize = 0,
    live: ?Live = null,
    /// Set when the operator asked to stop; the run ends after the
    /// repetition in flight rather than mid-measurement.
    stopping: bool = false,
    done: bool = false,
    /// The run is over before its last repetition, and nobody asked for that.
    probe_lost: bool = false,
    /// The receipt's path, empty if there is none.
    receipt: []const u8 = "",
    /// Some or all of the receipt could not be saved, which is worth stopping
    /// a long run for. Which part and why is said on stderr, once this screen
    /// is gone.
    receipt_incomplete: bool = false,
};

pub fn render(v: View) !void {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(v, viewport(), &out);
    try tty.write(out.buffered());
}

/// The rows a terminal too short for a whole frame does without, the first
/// first. Those that stay as long as any of these is left out: a row for each
/// engine and for what runs, the receipt and the keys.
const Spare = enum {
    gap_above,
    gap_below,
    rule,
    title,
    device,
    model,
    policy,
    heading,

    const count = std.enums.values(Spare).len;

    fn shown(self: Spare, missing: usize) bool {
        return @intFromEnum(self) >= missing;
    }
};

pub fn draw(v: View, port: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    const missing = frameRows(v) -| port.rowsOr(24);
    if (missing > Spare.count) {
        // The engines have no room either, so there is only the last row.
        try keyRow(&canvas, v, .alone, theme.rowWidth(port));
        return canvas.finish();
    }
    const details_fit = detailsFit(v, port);
    const compact_spread = v.done and !details_fit;
    const content_w = theme.rowWidth(port);
    var rounds: usize = 0;
    var any_failed = false;
    for (v.arms[0..v.arm_count]) |arm| {
        rounds = @max(rounds, arm.cell_count);
        any_failed = any_failed or arm.failures > 0;
    }
    // The rounds show which of them failed; the spreads in their place do not.
    const columns: Columns = if (compact_spread)
        .fit(0, if (any_failed) failures_cells else 0, content_w)
    else
        .fit(rounds, 0, content_w);

    if (Spare.title.shown(missing)) {
        var lw: std.Io.Writer = .fixed(&canvas.scratch);
        try lw.print("{s}{s}", .{ theme.margin_pad, theme.bold });
        try title_bar.writeWordmark(&lw);
        try lw.print("{s} {s}·{s} compare{s}", .{ theme.reset, theme.sep, theme.sub, theme.reset });
        try cutRow(&canvas, lw.buffered(), content_w);
    }
    var value_buf: [value_bytes]u8 = undefined;
    const value_w = content_w -| key_cells;
    if (Spare.device.shown(missing)) try metaRow(&canvas, "device", "", tty.fitted(&value_buf, v.device, value_w), content_w);
    if (Spare.model.shown(missing)) try metaRow(&canvas, "model", "", pathEnd(&value_buf, v.model, value_w), content_w);
    if (Spare.policy.shown(missing)) try policyRow(&canvas, v, content_w);
    if (Spare.gap_above.shown(missing)) try canvas.blank();

    if (Spare.heading.shown(missing)) {
        var head: std.Io.Writer = .fixed(&canvas.scratch);
        try head.print("{s}{s}{f}{f}{f}{f}{s}", .{
            theme.margin_pad,
            theme.label,
            tty.column(tui.cell.truncate("ENGINE", columns.labelText()), columns.label),
            tty.column(if (compact_spread) "SPREAD pp/tg" else "ROUNDS", columns.rounds),
            tty.column("PREFILL tok/s", columns.metric),
            tty.column("DECODE tok/s", columns.metric),
            theme.reset,
        });
        try cutRow(&canvas, head.buffered(), content_w);
    }
    if (Spare.rule.shown(missing)) try canvas.rule(content_w);

    for (v.arms[0..v.arm_count], 0..) |arm, index| {
        try armRow(&canvas, v, arm, index, columns, details_fit, content_w);
    }

    if (Spare.gap_below.shown(missing)) try canvas.blank();
    if (hasReceiptRow(v)) try receiptRow(&canvas, v, content_w);
    try keyRow(&canvas, v, if (compact_spread) .compact_spread else .whole, content_w);
    try canvas.finish();
}

/// The rows of a whole frame, but for the engines' spreads.
fn frameRows(v: View) usize {
    var rows: usize = Spare.count + v.arm_count + 1;
    if (hasReceiptRow(v)) rows += 1;
    if (runningArm(v) != null) rows += 1;
    return rows;
}

fn hasReceiptRow(v: View) bool {
    return v.receipt_incomplete or (v.done and v.receipt.len > 0);
}

/// The engine that is running, which has a row under its own.
fn runningArm(v: View) ?Arm {
    const live = v.live orelse return null;
    return if (v.done or live.arm >= v.arm_count) null else v.arms[live.arm];
}

/// Whether there is room for each engine's spreads as well.
fn detailsFit(v: View, port: tui.Viewport) bool {
    var rows = frameRows(v);
    for (v.arms[0..v.arm_count]) |arm| {
        for (arm.metrics.values) |metric| {
            if (metric.stats != null) rows += 1;
        }
    }
    return rows <= port.rowsOr(24);
}

fn armRow(
    canvas: *tui.Canvas,
    v: View,
    arm: Arm,
    index: usize,
    columns: Columns,
    details_fit: bool,
    content_w: usize,
) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    const is_baseline = index == 0;
    // The label is a manifest's, which may come from anywhere.
    try lw.print("{s}{s}", .{
        theme.margin_pad,
        if (is_baseline) theme.accent else theme.reset,
    });
    var label_buf: [4 * Columns.label_max]u8 = undefined;
    try lw.print("{f}{s}", .{
        tty.column(tty.fitted(&label_buf, arm.label, columns.labelText()), columns.label),
        theme.reset,
    });

    if (v.done and !details_fit) {
        // Finished round glyphs give way to spread percentages on short
        // terminals; every engine still gets both metrics in one row.
        for (result_mod.phases) |phase| try writeSpreadPercent(&lw, arm.metrics.get(phase).stats);
    } else {
        try writeRounds(&lw, arm, columns.round);
    }

    const limit = theme.margin + content_w;
    var column = theme.margin + columns.label + columns.rounds;
    try tui.cell.padTo(&lw, column);
    for (result_mod.phases) |phase| {
        try writeMetric(&lw, arm.metrics.get(phase), is_baseline, limit);
        column += columns.metric;
        try lw.writeByte(' ');
        try tui.cell.padTo(&lw, column);
    }
    if (arm.failures > 0) try writeFailures(&lw, arm.failures, limit);
    try cutRow(canvas, lw.buffered(), content_w);

    if (v.live) |live| {
        if (live.arm == index and !v.done) try liveRow(canvas, live, content_w);
    }
    if (details_fit) {
        for (result_mod.phases) |phase| {
            if (arm.metrics.get(phase).stats) |stats| try spreadRow(canvas, phase, stats, content_w);
        }
    }
}

/// Each round in `cells`, one of them its glyph's.
fn writeRounds(out: *std.Io.Writer, arm: Arm, cells: usize) !void {
    for (arm.cells[0..arm.cell_count]) |cell| {
        try out.print("{s}{s}{s}", .{ cell.color(), cell.glyph(), theme.reset });
        try tui.padWidth(out, cells - 1);
    }
}

fn writeSpreadPercent(out: *std.Io.Writer, stats: ?result_mod.Stats) !void {
    if (stats) |s| {
        if (s.spread_pct) |spread| {
            try out.print("{d: >5.1}% ", .{spread});
        } else try out.writeAll("     ? ");
    } else try out.writeAll("     — ");
}

fn spreadRow(canvas: *tui.Canvas, phase: result_mod.Phase, stats: result_mod.Stats, content_w: usize) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.writeAll(theme.margin_pad);
    try table.writeSpread(&lw, phase, stats);
    const line = std.mem.trimEnd(u8, lw.buffered(), "\n");
    try canvas.row(wholeWords(line, theme.margin + content_w));
}

fn liveRow(canvas: *tui.Canvas, live: Live, content_w: usize) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}  {s}", .{ theme.margin_pad, theme.faint });
    try writeRound(&lw, live.round);
    try lw.writeAll(" · ");
    switch (live.phase) {
        0 => try lw.print("prefill {d:.1} tok/s", .{live.prefill_tps}),
        1 => try lw.print(
            "decoding {d}/{d} · {d:.1} tok/s",
            .{ live.token_index, live.tokens_total, live.decode_tps },
        ),
        2 => try lw.print("done · {d:.1} tok/s", .{live.decode_tps}),
        // A summary adapter reports nothing until it exits.
        else => if (!try addWhole(&lw, theme.margin + content_w, "running (no live signal from this adapter)", .{})) {
            try lw.writeAll("running (no live signal)");
        },
    }
    try lw.writeAll(theme.reset);
    try cutRow(canvas, lw.buffered(), content_w);
}

fn writeRound(lw: *std.Io.Writer, round: u8) !void {
    if (round == 0) try lw.writeAll("warm-up") else try lw.print("round {d}", .{round});
}

/// The rate, and its ratio unless it is the baseline's own, as far as a row of
/// `limit` cells has room for each.
fn writeMetric(lw: *std.Io.Writer, metric: result_mod.Metric, is_baseline: bool, limit: usize) !void {
    const number = metric.tps orelse {
        // The dash the table also uses for an arm without a number.
        return lw.print("{s}      —{s}", .{ theme.faint, theme.reset });
    };
    if (!try addWhole(lw, limit, "{s}{d: >7.2}{s}", .{ theme.text, number, theme.reset })) return;
    if (is_baseline) return;
    const ratio = metric.ratio orelse return;
    _ = try addWhole(lw, limit, " {s}{d:.2}x{s}", .{ theme.sub, ratio, theme.reset });
}

fn writeFailures(lw: *std.Io.Writer, failures: usize, limit: usize) !void {
    if (try addWhole(lw, limit, "{s}{d} failed{s}", .{ theme.red, failures, theme.reset })) return;
    // Short, and straight after the last rate.
    lw.end = std.mem.trimEnd(u8, lw.buffered(), " ").len;
    _ = try addWhole(lw, limit, " {s}{d}{s}{s}", .{ theme.red, failures, Cell.failed.glyph(), theme.reset });
}

/// Adds a piece to a row of `limit` cells if there is room for all of it:
/// a number that lost its end is another number.
fn addWhole(lw: *std.Io.Writer, limit: usize, comptime fmt: []const u8, args: anytype) !bool {
    const end = lw.end;
    try lw.print(fmt, args);
    if (tui.cell.width(lw.buffered()) <= limit) return true;
    lw.end = end;
    return false;
}

/// As many of the words of `text` as `cells` hold, for the reason `addWhole`
/// gives.
fn wholeWords(text: []const u8, cells: usize) []const u8 {
    const cut = tui.cell.truncate(text, cells);
    if (cut.len == text.len or text[cut.len] == ' ') return cut;
    return cut[0 .. std.mem.lastIndexOfScalar(u8, cut, ' ') orelse 0];
}

/// One row, cut to the terminal: a wider one would wrap, and push the rows
/// below it off the screen.
fn cutRow(canvas: *tui.Canvas, line: []const u8, content_w: usize) !void {
    try writeCut(canvas, line, content_w);
    try canvas.row("");
}

/// `cutRow` for the last row of a frame, which does not end: a new line below
/// it would scroll the terminal.
fn writeCut(canvas: *tui.Canvas, line: []const u8, content_w: usize) !void {
    const shown = tui.cell.truncate(line, theme.margin + content_w);
    try canvas.writeRaw(shown);
    // Its colour ends with it, also when the escape for that was cut off.
    if (shown.len < line.len) try canvas.writeRaw(theme.reset);
}

/// The key comes first, so that a narrow terminal cuts what is said after it.
/// `alone`, it also tells what is running.
fn keyRow(canvas: *tui.Canvas, v: View, frame: enum { whole, compact_spread, alone }, content_w: usize) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}", .{ theme.margin_pad, theme.faint });
    if (v.done) {
        try writeKey(&lw, "any key", "exit");
        if (v.probe_lost) try lw.writeAll(" · ended early: the probe was lost");
        if (frame == .compact_spread) try lw.writeAll(" · ? = one repetition");
    } else if (v.stopping) {
        try lw.writeAll("stopping after this repetition…");
    } else {
        try writeKey(&lw, "q", "stop after this repetition");
    }
    if (frame == .alone) if (runningArm(v)) |arm| {
        var label_buf: [4 * Columns.label_max]u8 = undefined;
        try lw.print(" · {s}, ", .{tty.fitted(&label_buf, arm.label, Columns.label_max)});
        try writeRound(&lw, v.live.?.round);
    };
    try lw.writeAll(theme.reset);
    try writeCut(canvas, lw.buffered(), content_w);
}

fn receiptRow(canvas: *tui.Canvas, v: View, content_w: usize) !void {
    const note = if (!v.receipt_incomplete) "" else if (v.receipt.len > 0) "incomplete, at " else "not saved";
    var value_buf: [value_bytes]u8 = undefined;
    try metaRow(canvas, "receipt", note, pathEnd(&value_buf, v.receipt, content_w -| (key_cells + note.len)), content_w);
}

/// What each engine was asked for. Where there is no room for all of it, the
/// printed table tells that the warm-up is left out of the numbers.
fn policyRow(canvas: *tui.Canvas, v: View, content_w: usize) !void {
    const cells = content_w -| key_cells;
    var buf: [128]u8 = undefined;
    var policy: std.Io.Writer = .fixed(&buf);
    for ([_][]const u8{ "warm-up excluded, ", "" }) |warm_up| {
        policy.end = 0;
        try policy.print("{d} reps ({s}), {s}{d} threads, ", .{ v.reps, v.stat, warm_up, v.threads });
        try table.writeWorkload(&policy, v.n_prompt, v.n_generate);
        if (policy.end <= cells) break;
    }
    // Without the comma of what was cut off.
    const shown = std.mem.trimEnd(u8, wholeWords(policy.buffered(), cells), ",");
    try metaRow(canvas, "policy", "", shown, content_w);
}

/// The column a row's key stands in.
const key_cells = 9;

/// The most of a value that is shown, whatever the width of the terminal. With
/// the escapes of its row it fits the canvas's scratch, and it is more than two
/// bytes for each cell of the widest row.
const value_bytes = 512;

/// `value` has been filtered and cut to its room by `tty.fitted` or `pathEnd`.
/// `note`, which is ours, stands ahead of it.
fn metaRow(canvas: *tui.Canvas, key: []const u8, note: []const u8, value: []const u8, content_w: usize) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}{f}{s}{s}", .{
        theme.margin_pad,
        theme.label,
        tty.column(key, key_cells),
        theme.sub,
        note,
    });
    try lw.print("{s}{s}", .{ value, theme.reset });
    try cutRow(canvas, lw.buffered(), content_w);
}

/// `path` as `tty.fitted` gives it, but when it has no room it is the beginning
/// that goes, for a `…`: a file is known by its name. The table printed at the
/// end has the whole path.
fn pathEnd(buf: *[value_bytes]u8, path: []const u8, cells: usize) []const u8 {
    const mark = "…";
    // As much of the end as the buffer holds beside the mark. It may begin
    // inside a character, whose other bytes are left out.
    var start = path.len -| (buf.len - mark.len);
    for (0..3) |_| {
        if (start > 0 and start < path.len and path[start] & 0xc0 == 0x80) start += 1;
    }
    var end = tui.sanitize.into(buf[mark.len..], path[start..]);
    var width = tui.cell.width(end);
    if (start == 0 and width <= cells) return end;
    if (cells == 0) return "";
    while (end.len > 0) {
        const first = tui.cell.step(end);
        // A mark that combines with what is gone goes with it.
        if (width < cells and first.cells > 0) break;
        end = end[first.bytes..];
        width -= first.cells;
    }
    const at = @intFromPtr(end.ptr) - @intFromPtr(buf) - mark.len;
    @memcpy(buf[at..][0..mark.len], mark);
    return buf[at..][0 .. mark.len + end.len];
}

fn writeKey(lw: *std.Io.Writer, key: []const u8, action: []const u8) !void {
    try lw.print("{s}[{s}{s}{s}]{s} {s}", .{
        theme.faint,
        theme.accent,
        key,
        theme.faint,
        theme.faint,
        action,
    });
}

fn viewport() tui.Viewport {
    return tui.Viewport.fromWinsize(
        tui.terminal.size() orelse .{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
}

const testing = std.testing;

fn testView() View {
    var v: View = .{
        .device = "PHONE01",
        .model = "/data/local/tmp/model.gguf",
        .reps = 3,
        .stat = "mean",
        .threads = 8,
        .n_prompt = 128,
        .n_generate = 32,
        .arm_count = 2,
    };
    v.arms[0] = .{ .label = "zzz", .cell_count = 4 };
    v.arms[1] = .{ .label = "llama.cpp", .cell_count = 4 };
    return v;
}

fn drawToBuf(v: View, buf: []u8) ![]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    try draw(v, .{ .cols = 100, .rows = 30, .content_w = 92 }, &out);
    return out.buffered();
}

test "a run in flight shows which engine is where, and what it is doing" {
    var v = testView();
    v.arms[0].cells[0] = .done;
    v.arms[0].cells[1] = .running;
    v.arms[1].cells[0] = .failed;
    v.arms[1].failures = 1;
    v.live = .{
        .arm = 0,
        .round = 1,
        .phase = 1,
        .token_index = 12,
        .tokens_total = 32,
        .decode_tps = 87.4,
    };

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);

    try testing.expect(std.mem.indexOf(u8, frame, "compare") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "PHONE01") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "3 reps (mean)") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "pp128/tg32") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "decoding 12/32") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "87.4 tok/s") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "—") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "1 failed") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "stop after this repetition") != null);
}

test "a summary adapter says it has no live signal rather than showing none" {
    var v = testView();
    v.live = .{ .arm = 1, .round = 2, .phase = 255 };

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);
    try testing.expect(std.mem.indexOf(u8, frame, "no live signal") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "round 2") != null);
}

test "the finished screen carries the ratios and the receipt path" {
    var v = testView();
    v.done = true;
    v.receipt = "zzzbench-runs/20260828-120631-abc";
    v.arms[0].metrics.getPtr(.prefill).tps = 347.52;
    v.arms[0].metrics.getPtr(.decode).tps = 87.08;
    v.arms[0].metrics.getPtr(.prefill).ratio = 1;
    v.arms[0].metrics.getPtr(.decode).ratio = 1;
    v.arms[1].metrics.getPtr(.prefill).tps = 515.36;
    v.arms[1].metrics.getPtr(.decode).tps = 98.99;
    v.arms[1].metrics.getPtr(.prefill).ratio = 1.4829;
    v.arms[1].metrics.getPtr(.decode).ratio = 1.1368;

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);
    try testing.expect(std.mem.indexOf(u8, frame, "347.52") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "1.48x") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "1.14x") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "20260828-120631-abc") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "stop after") == null);
}

test "an arm that published nothing renders a dash, not a zero" {
    var v = testView();
    v.done = true;
    v.arms[0].metrics.getPtr(.prefill).tps = 300;
    v.arms[0].metrics.getPtr(.decode).tps = 80;
    v.arms[1].metrics.getPtr(.decode).tps = null;
    v.arms[1].metrics.getPtr(.prefill).tps = null;
    v.arms[1].failures = 2;

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);
    try testing.expect(std.mem.indexOf(u8, frame, "2 failed") != null);
    // Both of that arm's metrics are dashes: a 0 would read as a measurement.
    var dashes: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, frame, cursor, "—")) |at| : (cursor = at + 3) dashes += 1;
    try testing.expectEqual(@as(usize, 2), dashes);
}

test "text this screen did not write cannot drive the terminal" {
    var v = testView();
    v.device = "Pixel\x1b[2J\x1b]52;c;cGFzcw==\x07";
    v.model = "/tmp/\x1b[31mmodel.gguf";
    v.arms[1].label = "llama\x1b[1;1Hcpp";
    v.receipt = "zzzbench-runs/\x1b[2Jx";
    v.done = true;

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);

    try testing.expect(std.mem.indexOf(u8, frame, "Pixel") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "model.gguf") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b]52") == null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[1;1H") == null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[31m") == null);
}

test "an engine's label takes the same column with an escape in it as without" {
    var v = testView();
    const plain = "llama.cpp";
    v.arms[1].label = "llama\x1b[1;1Hcpp";
    var buf: [16 * 1024]u8 = undefined;
    var other: [16 * 1024]u8 = undefined;
    const hostile = try drawToBuf(v, &buf);
    v.arms[1].label = plain;
    const expected = try drawToBuf(v, &other);
    try testing.expectEqual(cellOf(expected, plain, "·"), cellOf(hostile, "llama?[1;1Hcpp", "·"));
}

test "a name or a path of any length is cut to its row, not lost with the frame" {
    var v = testView();
    v.done = true;
    v.model = "/models/" ++ "m" ** 3000 ++ "/\x1b[31mlast.gguf";
    v.receipt = "/receipts/" ++ "r" ** 3000 ++ "/last";
    v.device = "d" ** 100;
    for ([_]bool{ false, true }) |incomplete| {
        v.receipt_incomplete = incomplete;
        var buf: [16 * 1024]u8 = undefined;
        const frame = try drawToBuf(v, &buf);
        var lines = std.mem.splitScalar(u8, frame, '\n');
        while (lines.next()) |line| try testing.expect(tui.cell.width(line) <= theme.margin + 92);
        try testing.expect(std.mem.indexOf(u8, frame, "mmm/?[31mlast.gguf") != null);
        try testing.expect(std.mem.indexOf(u8, frame, "rrr/last") != null);
    }
}

/// Four engines at one of the stages a screen can catch them in, with `reps`
/// repetitions each and the warm-up.
fn stagedView(stage: enum { running, done, failed }, reps: u8) View {
    var v = testView();
    v.reps = reps;
    v.arm_count = 4;
    v.done = stage != .running;
    v.receipt = "zzzbench-runs/example";
    for (v.arms[0..v.arm_count], [_][]const u8{ "zzz", "llama.cpp", "example-engine-one", "engine-4" }, 0..) |*arm, label, index| {
        arm.* = .{ .label = label, .cell_count = @as(usize, reps) + 1 };
        for (arm.cells[0..arm.cell_count]) |*cell| cell.* = if (stage == .failed) .failed else .done;
        if (stage == .failed) arm.failures = arm.cell_count;
        // A failed warm-up leaves the rates standing.
        if (stage == .running or (stage == .failed and index % 2 == 0)) continue;
        const stats: result_mod.Stats = .{ .count = reps, .min = 1234.56, .max = 1234.56, .mean = 1234.56, .spread_pct = 20 };
        arm.metrics = .initFill(.{ .tps = 1234.56, .ratio = 12.34, .stats = stats });
    }
    if (stage == .running) v.live = .{ .arm = 1, .round = reps };
    return v;
}

test "no row is wider than the terminal, and none shows half a number" {
    // The narrowest the layout is drawn for, both sides of where the columns
    // close up, the usual two, and two it is too small for.
    for ([_][2]u16{ .{ 56, 20 }, .{ 56, 60 }, .{ 64, 24 }, .{ 65, 24 }, .{ 80, 24 }, .{ 86, 60 }, .{ 80, 19 }, .{ 52, 24 } }) |size| {
        const port = tui.Viewport.fromWinsize(.{ .col = size[0], .row = size[1], .xpixel = 0, .ypixel = 0 }, theme.limits);
        inline for (.{ .running, .done, .failed }) |stage| for ([_]u8{ 1, 3, 6, 7, 9, 16 }) |reps| {
            var buf: [frame_buf_size]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            try draw(stagedView(stage, reps), port, &out);
            errdefer std.debug.print("{d}x{d} {t} {d} reps\n{s}\n", .{ size[0], size[1], stage, reps, out.buffered() });
            var lines = std.mem.splitScalar(u8, out.buffered(), '\n');
            while (lines.next()) |line| try testing.expect(tui.cell.width(line) < size[0]);
            for ([_][]const u8{ "PHONE01", "/data/local/tmp/", "pp128/tg32", "ENG", "zzz " }) |text| {
                try testing.expect(std.mem.indexOf(u8, out.buffered(), text) != null);
            }
            try expectWhole(out.buffered(), "1234.56");
            try expectWhole(out.buffered(), "12.34x");
            try testing.expectEqual(std.mem.count(u8, out.buffered(), "spread 2"), std.mem.count(u8, out.buffered(), "spread 20.00%"));
        };
    }
}

test "a frame fits a terminal of any size, and says which key ends what it shows" {
    var buf: [frame_buf_size]u8 = undefined;
    for ([_]u16{ 3, 8, 14, 30, 38, 52, 56, 120 }) |cols| for (1..25) |rows| {
        const port = tui.Viewport.fromWinsize(.{ .col = cols, .row = @intCast(rows), .xpixel = 0, .ypixel = 0 }, theme.limits);
        inline for (.{ .running, .done, .failed }) |stage| for ([_]usize{ 1, 2, 5 }) |arm_count| for ([_]bool{ false, true }) |incomplete| {
            var v = stagedView(stage, 3);
            v.arms[4] = v.arms[1];
            v.arm_count = arm_count;
            v.live = if (v.live) |live| .{ .arm = arm_count - 1, .round = live.round } else null;
            v.receipt_incomplete = incomplete;
            var out: std.Io.Writer = .fixed(&buf);
            try draw(v, port, &out);
            const frame = out.buffered();
            errdefer std.debug.print("{d}x{d} {t}, {d} engines\n{s}\n", .{ cols, rows, stage, arm_count, frame });
            try testing.expect(std.mem.count(u8, frame, "\n") + 1 <= rows);
            var lines = std.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| try testing.expect(tui.cell.width(line) < cols);
            if (cols >= 14) try testing.expect(std.mem.indexOf(u8, frame, if (v.done) "any key" else "q" ++ theme.faint ++ "]") != null);
            // One row for each engine, what is running, the receipt and the key.
            const needed = arm_count + 1 + @intFromBool(!v.done) + @intFromBool(v.done or incomplete);
            // No row is left out that has room.
            const drawn = std.mem.count(u8, frame, "\n") + 1;
            if (rows < needed) {
                try testing.expectEqual(1, drawn);
                continue;
            }
            try testing.expect(drawn >= @min(rows, needed + 8));
            if (cols < 56) continue;
            for ([_][]const u8{ "zzz ", "llama", "examp", "engin", "llama" }, 0..) |label, index| {
                if (index < arm_count) try testing.expect(std.mem.indexOf(u8, frame, label) != null);
            }
            // The heading of the numbers is the last of the others to go.
            try testing.expectEqual(rows >= needed + 1, std.mem.indexOf(u8, frame, "PREFILL") != null);
        };
    };
}

test "a frame fits at both sides of every width and height at which a screen changes" {
    var buf: [frame_buf_size]u8 = undefined;
    // Two columns are the margin alone.
    for (test_viewport.widths[1..]) |cols| for (test_viewport.heights) |rows| {
        inline for (.{ .running, .done, .failed }) |stage| {
            var out: std.Io.Writer = .fixed(&buf);
            const port = test_viewport.viewport(cols, rows);
            try draw(stagedView(stage, 5), port, &out);
            try test_viewport.expectFits(out.buffered(), port, "comparison " ++ @tagName(stage));
        }
    };
}

test "a path wider than its row shows its end, where the file's name is" {
    var v = testView();
    v.done = true;
    v.model = "/home/user/.cache/huggingface/hub/models--example--Demo-1B-GGUF/snapshots/0123456789abcdef0123456789abcdef01234567/Demo-1B-Q4_0.gguf";
    v.receipt = "/home/user/.local/state/zzzbench/runs/20260828-120631-6b3265ad1762a";
    for ([_]u16{ 56, 80, 200 }) |cols| {
        var buf: [16 * 1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try draw(v, tui.Viewport.fromWinsize(.{ .col = cols, .row = 24, .xpixel = 0, .ypixel = 0 }, theme.limits), &out);
        errdefer std.debug.print("{d} columns\n{s}\n", .{ cols, out.buffered() });
        try testing.expect(std.mem.indexOf(u8, out.buffered(), "/Demo-1B-Q4_0.gguf" ++ theme.reset) != null);
        try testing.expect(std.mem.indexOf(u8, out.buffered(), "/20260828-120631-6b3265ad1762a" ++ theme.reset) != null);
        // Each says that it is not whole, where it is not.
        try testing.expectEqual(cols < 200, std.mem.indexOf(u8, out.buffered(), theme.sub ++ "…") != null);
        try testing.expectEqual(cols == 200, std.mem.indexOf(u8, out.buffered(), v.model) != null);
    }
}

test "the end of a path fills its room, whatever the path is made of" {
    const Case = struct { path: []const u8, cells: usize, shown: []const u8 };
    for ([_]Case{
        .{ .path = "", .cells = 4, .shown = "" },
        .{ .path = "", .cells = 0, .shown = "" },
        .{ .path = "/m/a.gguf", .cells = 9, .shown = "/m/a.gguf" },
        .{ .path = "/m/a.gguf", .cells = 8, .shown = "…/a.gguf" },
        .{ .path = "/m/a.gguf", .cells = 1, .shown = "…" },
        .{ .path = "/m/a.gguf", .cells = 0, .shown = "" },
        // A wide character that does not fit is left out whole.
        .{ .path = "/模型/a", .cells = 6, .shown = "…型/a" },
        .{ .path = "/模型/a", .cells = 4, .shown = "…/a" },
        // An accent goes with its letter.
        .{ .path = "/ae\u{301}/b", .cells = 3, .shown = "…/b" },
        // What the terminal would act on is measured as it is shown.
        .{ .path = "/m\x1b[2J/\xe9.gguf", .cells = 11, .shown = "…[2J/?.gguf" },
    }) |case| {
        var buf: [value_bytes]u8 = undefined;
        errdefer std.debug.print("{f} in {d} cells\n", .{ tty.safe(case.path), case.cells });
        try testing.expectEqualStrings(case.shown, pathEnd(&buf, case.path, case.cells));
    }
}

test "the end of a path longer than its buffer begins with a whole character" {
    // At each distance from the end, so that the buffer begins at every byte
    // of a character.
    inline for (.{ "", "a", "ab", "abc" }) |name| {
        var buf: [value_bytes]u8 = undefined;
        const shown = pathEnd(&buf, "\u{1f4c1}" ** 1000 ++ name, 196);
        try testing.expectStringStartsWith(shown, "…\u{1f4c1}");
        try testing.expectStringEndsWith(shown, "\u{1f4c1}" ++ name);
        try testing.expectEqual(null, std.mem.indexOfScalar(u8, shown, '?'));
        try testing.expect(tui.cell.width(shown) <= 196 and tui.cell.width(shown) >= 194);
    }
}

/// Wherever `number` starts in `frame` it is all there.
fn expectWhole(frame: []const u8, number: []const u8) !void {
    const start = number[0..3];
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, frame, cursor, start)) |at| : (cursor = at + 1) {
        if (at > 0 and std.ascii.isDigit(frame[at - 1])) continue;
        try testing.expect(std.mem.startsWith(u8, frame[at..], number));
    }
}

test "the header stands over its columns, however many rounds there are" {
    for ([_]u16{ 56, 80, 120 }) |cols| for ([_]u8{ 1, 7, 16 }) |reps| {
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const port = tui.Viewport.fromWinsize(.{ .col = cols, .row = 60, .xpixel = 0, .ypixel = 0 }, theme.limits);
        try draw(stagedView(.done, reps), port, &out);
        errdefer std.debug.print("{d} columns, {d} reps\n{s}\n", .{ cols, reps, out.buffered() });
        try testing.expectEqual(cellOf(out.buffered(), "ENGIN", "ROUNDS"), cellOf(out.buffered(), "zzz ", "✓"));
        try testing.expectEqual(cellOf(out.buffered(), "ENGIN", "PREFILL"), cellOf(out.buffered(), "zzz ", "1234.56"));
    };
}

/// The cell `text` starts at in the row that shows `row`.
fn cellOf(frame: []const u8, row: []const u8, text: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, frame, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, row) == null) continue;
        return tui.cell.width(line[0 .. std.mem.indexOf(u8, line, text) orelse return null]);
    }
    return null;
}

test "completed comparisons keep all engines and the footer within the viewport" {
    const labels = [_][]const u8{
        "engine-1", "engine-2", "engine-3", "engine-4",
        "engine-5", "engine-6", "engine-7", "engine-8",
    };
    var v = testView();
    v.done = true;
    v.receipt = "zzzbench-runs/example";
    for (&v.arms, labels) |*arm, label| {
        arm.* = .{
            .label = label,
            .cell_count = 4,
            .metrics = .init(.{
                .prefill = .{ .tps = 100, .ratio = 1, .stats = .{ .count = 2, .min = 90, .max = 110, .mean = 100, .spread_pct = 20 } },
                .decode = .{ .tps = 50, .ratio = 1, .stats = .{ .count = 2, .min = 40, .max = 60, .mean = 50, .spread_pct = 40 } },
            }),
        };
    }
    for ([_]usize{ 2, 6, 8 }) |count| {
        v.arm_count = count;
        for ([_]u16{ 20, 24, 27, 28, 33, 34, 40 }) |rows| {
            var buf: [frame_buf_size]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            const port = tui.Viewport.fromWinsize(.{
                .col = 86,
                .row = rows,
                .xpixel = 0,
                .ypixel = 0,
            }, theme.limits);
            try draw(v, port, &out);
            const frame = out.buffered();
            try testing.expect(std.mem.count(u8, frame, "\n") + 1 <= rows);
            var lines = std.mem.splitScalar(u8, frame, '\n');
            while (lines.next()) |line| {
                try testing.expect(tui.cell.width(line) <= theme.margin + port.content_w);
            }
            for (labels[0..count]) |label| try testing.expect(std.mem.indexOf(u8, frame, label) != null);
            try testing.expect(std.mem.indexOf(u8, frame, "compare") != null);
            try testing.expect(std.mem.indexOf(u8, frame, v.receipt) != null);
            try testing.expect(std.mem.indexOf(u8, frame, "any key") != null);
            // Both spreads of every arm, in either form.
            try testing.expectEqual(count, std.mem.count(u8, frame, "20.0%") + std.mem.count(u8, frame, "20.00%"));
            try testing.expectEqual(count, std.mem.count(u8, frame, "40.0%") + std.mem.count(u8, frame, "40.00%"));
            if (rows == 40) try testing.expect(std.mem.indexOf(u8, frame, "range 90.00–110.00") != null);
        }
    }
}

test "compact comparisons keep unknown and missing spreads distinct" {
    var v = testView();
    v.done = true;
    v.arm_count = max_arms;
    for (&v.arms) |*arm| {
        arm.metrics.getPtr(.prefill).stats = .{ .count = 1, .min = 100, .max = 100, .mean = 100, .spread_pct = null };
        arm.metrics.getPtr(.decode).stats = .{ .count = 2, .min = 40, .max = 60, .mean = 50, .spread_pct = 40 };
    }
    v.arms[0].metrics.getPtr(.decode).stats = null;
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(v, .{ .cols = 86, .rows = 24, .content_w = 81 }, &out);
    const frame = out.buffered();
    try testing.expect(std.mem.indexOf(u8, frame, "SPREAD pp/tg") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "? = one repetition") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "     ?      — ") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "  0.0%") == null);
}
