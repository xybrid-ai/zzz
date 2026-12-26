//! The screen a comparison runs behind.
//!
//! `zzzbench compare` prints a table when it is over. A comparison on a
//! phone takes minutes — one model load per repetition, per engine — and
//! a frozen terminal for that long is indistinguishable from a hang. So
//! `--vs` draws the run as it happens: which engine is executing, which
//! round, what the finished repetitions measured, and for a streaming
//! adapter the tokens as they land.
//!
//! It draws through the same canvas, gutter and palette as the
//! dashboard, for the reason the pickers do: a comparison must not drop
//! the operator out of the bench's visual language.
//!
//! The screen owns no measurement logic. Everything it renders is a
//! snapshot the coordinator handed it — which is what keeps "what the
//! table says" and "what the receipt says" the same thing by
//! construction.

const std = @import("std");
const tui = @import("tuiz");

const plan_mod = @import("../comparison/plan.zig");
const result_mod = @import("../comparison/result.zig");
const table = @import("../comparison/table.zig");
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
        // screen is for, and the table printed at the end has the label whole.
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
pub const Cell = enum {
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
    id: []const u8 = "",
    label: []const u8 = "",
    fidelity: []const u8 = "summary",
    cells: [max_cells]Cell = @splat(.pending),
    cell_count: usize = 0,
    /// Aggregates, once the run is over and the arm earned them.
    metrics: result_mod.Metrics = .initFill(.{}),
    failures: usize = 0,
};

/// What the streaming arm is doing right now. Summary adapters have no
/// live signal, which is the distinction the screen labels rather than
/// papering over with a synthesized one.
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
    n_prompt: u32 = 0,
    n_generate: u32 = 0,
    arms: [max_arms]Arm = @splat(.{}),
    arm_count: usize = 0,
    live: ?Live = null,
    /// Set when the operator asked to stop; the run ends after the
    /// repetition in flight rather than mid-measurement.
    stopping: bool = false,
    done: bool = false,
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

pub fn draw(v: View, port: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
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

    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}", .{ theme.margin_pad, theme.bold });
    try title_bar.writeWordmark(&lw);
    try lw.print("{s} {s}·{s} compare{s}", .{ theme.reset, theme.sep, theme.sub, theme.reset });
    try cutRow(&canvas, lw.buffered(), content_w);

    try metaRow(&canvas, "device", v.device, content_w);
    try metaRow(&canvas, "model", v.model, content_w);
    try policyRow(&canvas, v, content_w);
    try canvas.blank();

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
    try canvas.rule(content_w);

    for (v.arms[0..v.arm_count], 0..) |arm, index| {
        try armRow(&canvas, v, arm, index, columns, details_fit, content_w);
    }

    try canvas.blank();
    if (v.done) {
        try footerDone(&canvas, v, compact_spread, content_w);
    } else {
        try footerRunning(&canvas, v, content_w);
    }
    try canvas.finish();
}

fn detailsFit(v: View, port: tui.Viewport) bool {
    // Seven header rows, a separator and the final key row. Receipt and
    // live progress rows must fit before spending any rows on detail.
    var rows: usize = 9 + v.arm_count;
    if (v.receipt_incomplete or (v.done and v.receipt.len > 0)) rows += 1;
    if (v.live) |live| {
        if (!v.done and live.arm < v.arm_count) rows += 1;
    }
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
    // The label comes from a manifest — a file the operator may have
    // copied from anywhere — so it is untrusted text like every other
    // string this screen did not write itself.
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

    // The live line belongs under the arm producing it, and only a
    // streaming adapter has one.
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
    const round_label: []const u8 = if (live.round == 0) "warm-up" else "round";
    if (live.round == 0) {
        try lw.print("{s} · ", .{round_label});
    } else {
        try lw.print("{s} {d} · ", .{ round_label, live.round });
    }
    switch (live.phase) {
        0 => try lw.print("prefill {d:.1} tok/s", .{live.prefill_tps}),
        1 => try lw.print(
            "decoding {d}/{d} · {d:.1} tok/s",
            .{ live.token_index, live.tokens_total, live.decode_tps },
        ),
        2 => try lw.print("done · {d:.1} tok/s", .{live.decode_tps}),
        // A summary adapter reports nothing until it exits; saying so
        // beats an empty line that reads as a stall.
        else => if (!try addWhole(&lw, theme.margin + content_w, "running (no live signal from this adapter)", .{})) {
            try lw.writeAll("running (no live signal)");
        },
    }
    try lw.writeAll(theme.reset);
    try cutRow(canvas, lw.buffered(), content_w);
}

/// The rate, and its ratio unless it is the baseline's own, as far as a row of
/// `limit` cells has room for each.
fn writeMetric(lw: *std.Io.Writer, metric: result_mod.Metric, is_baseline: bool, limit: usize) !void {
    const number = metric.tps orelse {
        // Nothing yet, or nothing at all — the same dash the table and
        // the JSON use for "this arm published no number".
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
    const shown = tui.cell.truncate(line, theme.margin + content_w);
    try canvas.writeRaw(shown);
    // Its colour ends with it, also when the escape for that was cut off.
    if (shown.len < line.len) try canvas.writeRaw(theme.reset);
    try canvas.row("");
}

fn footerRunning(canvas: *tui.Canvas, v: View, content_w: usize) !void {
    if (v.receipt_incomplete) try receiptRow(canvas, v, content_w);
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}", .{ theme.margin_pad, theme.faint });
    if (v.stopping) {
        try lw.writeAll("stopping after this repetition…");
    } else {
        try writeKey(&lw, "q", "stop after this repetition");
    }
    try lw.writeAll(theme.reset);
    try canvas.writeRaw(lw.buffered());
}

fn footerDone(canvas: *tui.Canvas, v: View, compact_spread: bool, content_w: usize) !void {
    if (v.receipt_incomplete or v.receipt.len > 0) try receiptRow(canvas, v, content_w);
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}", .{ theme.margin_pad, theme.faint });
    try writeKey(&lw, "any key", "exit");
    if (compact_spread) try lw.writeAll(" · ? = one repetition");
    try lw.writeAll(theme.reset);
    try canvas.writeRaw(lw.buffered());
}

fn receiptRow(canvas: *tui.Canvas, v: View, content_w: usize) !void {
    const note = if (!v.receipt_incomplete) "" else if (v.receipt.len > 0) "incomplete, at " else "not saved";
    try notedRow(canvas, "receipt", note, v.receipt, content_w);
}

/// `value` is never ours: a device name arrives off the wire, a model
/// path off the command line, a receipt path from the filesystem. One
/// `\x1b` in any of them would let its source move the cursor, repaint
/// rows, or write the clipboard through OSC 52 — and even without
/// malice it breaks the layout, because an escape measures as zero
/// cells. See `tui/sanitize.zig`. A path has no bound worth relying on
/// either: one wider than the row is cut, and the table printed at the end
/// has it whole.
fn metaRow(canvas: *tui.Canvas, key: []const u8, value: []const u8, content_w: usize) !void {
    try notedRow(canvas, key, "", value, content_w);
}

/// What each engine was asked for. Where there is no room for all of it, the
/// printed table tells that the warm-up is left out of the numbers.
fn policyRow(canvas: *tui.Canvas, v: View, content_w: usize) !void {
    const cells = content_w -| key_cells;
    var buf: [128]u8 = undefined;
    var policy: []const u8 = "";
    for ([_][]const u8{ "warm-up excluded, ", "" }) |warm_up| {
        policy = try std.fmt.bufPrint(
            &buf,
            "{d} reps ({s}), {s}{d} threads, pp{d}/tg{d}",
            .{ v.reps, v.stat, warm_up, v.threads, v.n_prompt, v.n_generate },
        );
        if (policy.len <= cells) break;
    }
    try metaRow(canvas, "policy", wholeWords(policy, cells), content_w);
}

/// The column a row's key stands in.
const key_cells = 9;

/// `metaRow` with `note`, which is ours, ahead of the value.
fn notedRow(canvas: *tui.Canvas, key: []const u8, note: []const u8, value: []const u8, content_w: usize) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}{f}{s}{s}", .{
        theme.margin_pad,
        theme.label,
        tty.column(key, key_cells),
        theme.sub,
        note,
    });
    var value_buf: [512]u8 = undefined;
    try lw.writeAll(tty.fitted(&value_buf, value, content_w));
    try lw.writeAll(theme.reset);
    try cutRow(canvas, lw.buffered(), content_w);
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
    v.arms[0] = .{ .id = "zzz", .label = "zzz", .fidelity = "streaming", .cell_count = 4 };
    v.arms[1] = .{ .id = "llamacpp", .label = "llama.cpp", .fidelity = "summary", .cell_count = 4 };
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
    // The live line names the round and the tokens, so a long run is
    // visibly progressing rather than merely open.
    try testing.expect(std.mem.indexOf(u8, frame, "decoding 12/32") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "87.4 tok/s") != null);
    // No numbers before the run earns them.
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
    // The baseline carries no ratio against itself in the live view's
    // ratio column — 1.00x is noise there, the row is the reference.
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
    // Both of that arm's metrics render as the same dash the table and
    // the JSON use, never as a zero that would read as a measurement.
    var dashes: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, frame, cursor, "—")) |at| : (cursor = at + 3) dashes += 1;
    try testing.expectEqual(@as(usize, 2), dashes);
}

test "text this screen did not write cannot drive the terminal" {
    var v = testView();
    // A device name arrives off the wire and a model path off the
    // command line; a manifest label can say anything at all. An escape
    // in any of them would repaint the screen, and OSC 52 would reach
    // the clipboard.
    v.device = "Pixel\x1b[2J\x1b]52;c;cGFzcw==\x07";
    v.model = "/tmp/\x1b[31mmodel.gguf";
    v.arms[1].label = "llama\x1b[1;1Hcpp";
    v.receipt = "zzzbench-runs/\x1b[2Jx";
    v.done = true;

    var buf: [16 * 1024]u8 = undefined;
    const frame = try drawToBuf(v, &buf);

    // The visible text survives; the commands do not.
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
    v.model = "/models/\x1b[31m" ++ "m" ** 3000 ++ ".gguf";
    v.receipt = "/receipts/" ++ "r" ** 3000;
    v.device = "d" ** 100;
    for ([_]bool{ false, true }) |incomplete| {
        v.receipt_incomplete = incomplete;
        var buf: [16 * 1024]u8 = undefined;
        const frame = try drawToBuf(v, &buf);
        var lines = std.mem.splitScalar(u8, frame, '\n');
        while (lines.next()) |line| try testing.expect(tui.cell.width(line) <= theme.margin + 92);
        try testing.expect(std.mem.indexOf(u8, frame, "/models/?[31mmmm") != null);
        try testing.expect(std.mem.indexOf(u8, frame, "/receipts/rrr") != null);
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
            // A shorter frame must retain both spreads, not merely hide
            // the overflowing rows; a tall frame retains the full ranges.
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
