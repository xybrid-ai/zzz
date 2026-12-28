//! The hero block: a display-sized tok/s figure on the left, and charts of
//! the decode rate and the prime core's load on the right.
//!
//! The charts are two stacked lanes, each with its own axis and a caption
//! naming its unit, because a rate and a percentage cannot share a scale. Both
//! are sampled on the same telemetry tick, so column N of each is the same
//! instant.
//!
//! The geometry does not depend on whether a run is live, so a run that starts
//! or ends moves nothing on screen: `measure` is not told.

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const credit = @import("credit.zig");
const engine_mod = @import("../engine.zig");
const Series = @import("../series.zig").Series;
const stats = @import("stats.zig");
const theme = @import("theme.zig");
const UiState = @import("state.zig").UiState;
const tty = @import("../tty.zig");

/// Bounds of the left column, which takes a third of the width between them.
const left_w_min: usize = 36;
const left_w_max: usize = 72;

/// Least room for digits of double size, whose font pixels are 4×2 cells.
const big_font_left_w: usize = 64;
const big_font_chart_rows: usize = 12;
const big_font_term_rows: usize = 30;

/// Narrowest chart still worth drawing. The left column takes the width of a
/// narrower one.
const chart_w_min: usize = 24;

/// The widest figure `formatRate` produces. The left column is sized for it
/// and not for the figure on screen, so the chart keeps its width as the rate
/// changes.
const number_template = "00.00";

/// Cells the unit stack needs to the right of the digits: two of
/// padding plus `decode`, the longer of the two labels.
const unit_stack_w: usize = 2 + "decode".len;

/// Width the left column must have for `scale` digits plus their unit
/// stack. The leading cell is the space before the first glyph.
fn leftContentWidth(scale: usize) usize {
    return 1 + tui.bigtext.measure(number_template, scale) + unit_stack_w;
}

/// Everything the hero draws from.
pub const View = struct {
    frame: *const proto.TelemetryFrame,
    /// Top lane: decode rate in tok/s, one sample per telemetry tick, 0 when
    /// no run is producing one.
    tok_lane: *const Series,
    /// Bottom lane: prime-core utilisation, same clock.
    prime_lane: *const Series,
    /// What the bottom lane plots: the prime core, or on a Mac its
    /// performance cores' average.
    prime_label: []const u8 = "prime",
    telemetry_available: bool = true,
    engine: engine_mod.Engine,
    compare: ?engine_mod.Engine,
    running: bool,
    needs_model: bool = false,
    /// The credit plate, when `--logo` named one and the placement put
    /// it in the band. Null for the `top` and `off` placements.
    credit: ?credit.Credit = null,
};

/// Where one lane sits inside the band. A lane is a caption row, a
/// body, and a baseline axis.
const Lane = struct {
    caption_row: usize,
    body_top: usize,
    body_rows: usize,
    axis_row: usize,
};

/// Rows a lane spends on chrome: its caption and its axis.
const lane_chrome_rows: usize = 2;
/// Shortest body worth drawing. Below this the band has one lane, not two.
const lane_body_min: usize = 3;

/// Where the credit plate sits relative to the number and the chart. `above`
/// takes no width, and usually no height: it goes into the `left_top` rows
/// that a tall chart leaves empty over the number.
pub const PlateSide = enum { off, left, right, above };

/// Cells between the plate and whatever it sits against.
const plate_gap: usize = 2;

/// The block's geometry for one frame.
pub const Metrics = struct {
    /// Cells a row may take past the gutter.
    content_w: usize,
    left_w: usize,
    chart_w: usize,
    /// 0 when no plate is drawn in the band.
    plate_w: usize = 0,
    plate_side: PlateSide = .off,
    left_top: usize,
    digit_rows: usize,
    num_scale: usize,
    compare_rows: usize,
    /// 2 when the band can hold both lanes, 1 when only the decode
    /// lane fits, 0 when the terminal is too narrow for any chart.
    lane_count: usize,
    lanes: [2]Lane,
    rows: usize,

    /// Column of the terminal the number's block starts in.
    fn leftX(self: Metrics) usize {
        return theme.margin + if (self.plate_side == .left) self.plate_w + plate_gap else 0;
    }

    /// First row of an `above` plate, which stands on the number.
    fn plateTop(self: Metrics, plate_rows: usize) usize {
        return self.left_top -| plate_rows;
    }

    fn chartX(self: Metrics) usize {
        return self.leftX() + self.left_w + 2;
    }

    fn plateX(self: Metrics) usize {
        return switch (self.plate_side) {
            .above => self.leftX(),
            .left => theme.margin,
            // Beside the number when there is no chart.
            .right => if (self.chart_w > 0)
                self.chartX() + self.chart_w + plate_gap
            else
                self.leftX() + self.left_w + plate_gap,
            .off => 0,
        };
    }

    /// Row offsets within the left column, past the digits.
    fn statsRow(self: Metrics) usize {
        return left_caption_rows + self.digit_rows + 1;
    }
    fn actionRow(self: Metrics) usize {
        return left_caption_rows + self.digit_rows + 2;
    }
    fn compareRow(self: Metrics) usize {
        return left_caption_rows + self.digit_rows + 3;
    }
};

pub const Budget = struct {
    content_w: usize,
    /// The dashboard has set `chart_rows + 1` rows aside for the band, which is
    /// that tall whenever it has a chart and no plate stretches it.
    chart_rows: usize,
    term_rows: usize,
    show_compare: bool,
    /// Cells the credit plate wants on `plate_side`.
    plate_w: usize = 0,
    /// Rows the plate needs. The band stretches to hold it rather than
    /// clipping its credit lines.
    plate_rows: usize = 0,
    /// Rows of the plate that are art, which `maxPlateArtRows` limits.
    plate_art_rows: usize = 0,
    /// Cells of the plate that are art, which cannot be cut.
    plate_art_w: usize = 0,
    plate_side: PlateSide = .off,
    /// Tallest the band may become to seat an `above` plate.
    band_max: usize = std.math.maxInt(usize),
};

/// Tallest art allowed, as a percentage of the digits' height: a mark much
/// taller than the number would look like the subject of the frame.
const plate_art_pct: usize = 110;

/// Rows of art allowed beside digits of `num_scale`.
pub fn maxPlateArtRows(num_scale: usize) usize {
    return tui.bigtext.rows * num_scale * plate_art_pct / 100;
}

/// The left column has a caption in every state of a run, so that it never
/// changes height.
const left_caption_rows: usize = 1;

/// Rows of the left column: the caption, the digits, a blank, the
/// tokens and seconds, the action, and the compare line if there is one.
fn leftRows(show_compare: bool, scale: usize) usize {
    const compare_rows: usize = if (show_compare) 1 else 0;
    return left_caption_rows + 3 + compare_rows + tui.bigtext.rows * scale;
}

/// Smallest height the left column can occupy, with digits of single size. In
/// a budget of at least this many rows and with no plate, `measure` stays
/// within it.
pub fn minimumRows(show_compare: bool) usize {
    return leftRows(show_compare, 1);
}

/// The digit scale this viewport picks with no plate in the way. It limits
/// how tall a logo may be, so the caller needs it to choose the cut of a mark
/// that goes into `Budget`.
pub fn digitScale(b: Budget) usize {
    var without = b;
    without.plate_side = .off;
    without.plate_w = 0;
    without.plate_rows = 0;
    without.plate_art_rows = 0;
    return measureWith(without).num_scale;
}

pub fn measure(b: Budget) Metrics {
    var without = b;
    without.plate_side = .off;
    without.plate_w = 0;
    without.plate_rows = 0;
    without.plate_art_rows = 0;
    const bare = measureWith(without);
    if (b.plate_side == .off) return bare;

    const with = measureWith(b);

    // A plate is dropped when it is too tall for the digits the number would
    // have on its own, or when its width would cost the number their size.
    const fits_height = b.plate_art_rows <= maxPlateArtRows(bare.num_scale);
    const keeps_digits = with.num_scale == bare.num_scale;
    return if (fits_height and keeps_digits and with.plate_side != .off) with else bare;
}

fn measureWith(b: Budget) Metrics {
    // A plate goes beside the number and a readable chart, or not at all.
    const beside = b.plate_side == .left or b.plate_side == .right;
    const plate_claim = if (beside) b.plate_w + plate_gap else 0;
    const plate_fits = plate_claim > 0 and
        b.content_w > plate_claim + left_w_min + 2 + chart_w_min;
    var plate_w: usize = if (plate_fits) b.plate_w else 0;
    var plate_side: PlateSide = if (plate_fits) b.plate_side else .off;
    const claimed = if (plate_fits) plate_claim else 0;
    const content_w = b.content_w;

    // A third of the whole width, plate included, so that showing a logo does
    // not change the size of the digits. The plate takes its width from the
    // chart.
    const base_left_w: usize = @max(left_w_min, @min(content_w / 3, left_w_max));

    const doubled_fits_height = leftRows(b.show_compare, 2) <= b.chart_rows + 1;
    var num_scale: usize = if (base_left_w >= big_font_left_w and
        b.chart_rows >= big_font_chart_rows and
        b.term_rows >= big_font_term_rows and
        doubled_fits_height) 2 else 1;
    var left_w = @max(base_left_w, leftContentWidth(num_scale));
    // A readable chart comes before digits of double size.
    if (num_scale == 2 and content_w < left_w + 2 + chart_w_min + claimed) {
        num_scale = 1;
        left_w = @max(base_left_w, leftContentWidth(num_scale));
    }
    left_w = @min(left_w, content_w -| claimed);

    const available_chart_w: usize =
        if (content_w > left_w + 2 + claimed) content_w - left_w - 2 - claimed else 0;
    const chart_w: usize = if (available_chart_w >= chart_w_min) available_chart_w else 0;
    if (chart_w == 0) left_w = content_w -| claimed;

    const digit_rows = tui.bigtext.rows * num_scale;
    const compare_rows: usize = if (b.show_compare) 1 else 0;
    const left_rows = leftRows(b.show_compare, num_scale);

    // With no chart the band is only as tall as the column.
    const chart_band = if (chart_w == 0) left_rows else @max(b.chart_rows + 1, left_rows);
    // A plate taller than the band stretches it: cut, it would lose its text.
    var band_rows = @max(chart_band, if (plate_fits) b.plate_rows else 0);

    // An `above` plate stacks on the left column, so it needs the height of
    // both and the width of the column.
    if (b.plate_side == .above) {
        const stacked = b.plate_rows + left_rows;
        // The text can be cut to fit the column. The art cannot.
        const floor = b.plate_art_w + credit.beside_text_min;
        if (left_w >= floor and stacked <= b.band_max) {
            band_rows = @max(chart_band, stacked);
            plate_w = @min(b.plate_w, left_w);
            plate_side = .above;
        } else {
            plate_w = 0;
            plate_side = .off;
        }
    }
    const lanes = splitLanes(band_rows, chart_w);

    return .{
        .content_w = content_w,
        .left_w = left_w,
        .chart_w = chart_w,
        .plate_w = plate_w,
        .plate_side = plate_side,
        // The left column ends on the last lane's axis.
        .left_top = band_rows - left_rows,
        .digit_rows = digit_rows,
        .num_scale = num_scale,
        .compare_rows = compare_rows,
        .lane_count = lanes.count,
        .lanes = lanes.lanes,
        .rows = band_rows,
    };
}

const LaneSplit = struct { count: usize, lanes: [2]Lane };

/// Divide the band into stacked lanes, the last of which ends on the band's
/// last row: two when both bodies reach `lane_body_min`, otherwise the decode
/// lane alone. The CPU column also shows the prime core's load.
fn splitLanes(band_rows: usize, chart_w: usize) LaneSplit {
    const empty = Lane{ .caption_row = 0, .body_top = 0, .body_rows = 0, .axis_row = 0 };
    if (chart_w == 0) return .{ .count = 0, .lanes = .{ empty, empty } };

    const two_lane_min = 2 * (lane_chrome_rows + lane_body_min);
    if (band_rows < two_lane_min) {
        const body = band_rows -| lane_chrome_rows;
        return .{
            .count = 1,
            .lanes = .{ laneAt(band_rows - (lane_chrome_rows + body), body), empty },
        };
    }

    // An odd row goes to the top lane.
    const body_total = band_rows - 2 * lane_chrome_rows;
    const top_body = body_total - body_total / 2;
    const bottom_body = body_total / 2;
    const top = laneAt(0, top_body);
    const bottom = laneAt(top.axis_row + 1, bottom_body);
    return .{ .count = 2, .lanes = .{ top, bottom } };
}

fn laneAt(top: usize, body_rows: usize) Lane {
    return .{
        .caption_row = top,
        .body_top = top + 1,
        .body_rows = body_rows,
        .axis_row = top + 1 + body_rows,
    };
}

/// Headroom over the peak on screen, so no column touches the top row.
const tok_scale_headroom: f32 = 1.12;

/// Percent at the top of the prime-core lane. Fixed, so a column's height
/// keeps its meaning and an idle core does not fill the lane.
const prime_denom: f32 = 100;

pub fn render(canvas: *tui.Canvas, m: Metrics, view: View, ui: *UiState) !void {
    const num_color = if (view.running) theme.accent else theme.idle_number;

    // Scaled to the samples on screen, not to all the ring holds. The headroom
    // must not carry the largest rates past what an f32 holds.
    const tok_peak = @max(view.tok_lane.maxRecent(m.chart_w), 1);
    const tok_denom = @min(tok_peak * tok_scale_headroom, std.math.floatMax(f32));

    var num_buf: [16]u8 = undefined;
    // Blank after a run without a result: the 0 the wire reports for one would
    // read as a measurement.
    const has_figure = view.engine.progress.state() != .failed;
    const num = if (has_figure) formatRate(&num_buf, view.engine.tok_s) else "";

    var r: usize = 0;
    while (r < m.rows) : (r += 1) {
        var line_buf: [row_buf_len]u8 = undefined;
        var lw: std.Io.Writer = .fixed(&line_buf);
        try lw.writeAll(theme.margin_pad);

        if (m.plate_side == .left) try writePlateRow(&lw, m, view, r);
        if (m.plate_side == .above) try writePlateRow(&lw, m, view, r);

        if (r >= m.left_top) {
            try tui.cell.padTo(&lw, m.leftX());
            var left_buf: [tui.scratch_len]u8 = undefined;
            var left: std.Io.Writer = .fixed(&left_buf);
            try writeLeftRow(&left, m, view, ui, r - m.left_top, num, num_color);
            // A longer one would push the chart out of its column.
            const kept = tui.cell.truncate(left.buffered(), m.left_w);
            try lw.writeAll(kept);
            if (kept.len < left.buffered().len) try lw.writeAll(theme.reset);
        }

        var lane_idx: usize = 0;
        while (lane_idx < m.lane_count) : (lane_idx += 1) {
            const lane = m.lanes[lane_idx];
            if (r < lane.caption_row or r > lane.axis_row) continue;
            try tui.cell.padTo(&lw, m.chartX());
            if (lane_idx == 0) {
                try writeTokLane(&lw, m, lane, view, tok_denom, r);
            } else {
                try writePrimeLane(&lw, m, lane, view, r);
            }
        }

        if (m.plate_side == .right) try writePlateRow(&lw, m, view, r);
        // A lane's caption can be wider than the narrowest chart.
        try canvas.row(tui.cell.truncate(lw.buffered(), theme.margin + m.content_w));
    }
}

/// Bytes of the buffer for one row: a chart row's, and those of the widest
/// plate, whose art can change both colours in every cell.
const row_buf_len: usize = tui.scratch_len + tui.logo.maxRowBytes(credit.max_plate_w);

/// The plate's part of row `r`. The plate stands on the band's last row, or
/// on the digits when it is above them.
fn writePlateRow(lw: anytype, m: Metrics, view: View, r: usize) !void {
    const c = view.credit orelse return;
    const top = if (m.plate_side == .above)
        m.plateTop(c.rows())
    else
        m.rows -| c.rows();
    if (r < top or r >= top + c.rows()) return;
    try tui.cell.padTo(lw, m.plateX());
    try credit.writeRow(lw, c, m.plate_w, r - top);
}

/// Top lane: decode rate. The caption names the unit on the left and
/// `denom`, the rate at the top of the lane, on the right.
fn writeTokLane(
    lw: anytype,
    m: Metrics,
    lane: Lane,
    view: View,
    denom: f32,
    r: usize,
) !void {
    if (r == lane.caption_row) {
        var scale_buf: [24]u8 = undefined;
        const scale = std.fmt.bufPrint(&scale_buf, "{d:.1}", .{denom}) catch "";
        return writeLaneCaption(lw, m.chart_w, "tok/s", theme.accent_dark, scale);
    }
    if (r == lane.axis_row) return writeLaneAxis(lw, m.chart_w);
    try writeLaneBody(lw, lane, view.tok_lane, theme.chart_ramp, denom, r, m.chart_w);
}

/// Bottom lane: prime-core utilisation. The caption has the current reading
/// and the lane's fixed ceiling, as in `97% of 100`.
fn writePrimeLane(lw: anytype, m: Metrics, lane: Lane, view: View, r: usize) !void {
    if (r == lane.caption_row) {
        var scale_buf: [24]u8 = undefined;
        const scale = if (stats.displayPct(view.frame.cpu_util_pct[0])) |util|
            std.fmt.bufPrint(&scale_buf, "{d:.0}% of 100", .{util}) catch ""
        else
            "— of 100";
        return writeLaneCaption(lw, m.chart_w, if (view.telemetry_available) view.prime_label else "device telemetry unavailable", theme.label, if (view.telemetry_available) scale else "");
    }
    if (r == lane.axis_row) return writeLaneAxis(lw, m.chart_w);
    if (view.telemetry_available) try writeLaneBody(lw, lane, view.prime_lane, theme.idle_ramp, prime_denom, r, m.chart_w);
}

/// `label ······································ readout`, the
/// readout flush against the lane's right edge.
fn writeLaneCaption(
    lw: anytype,
    chart_w: usize,
    label: []const u8,
    label_color: []const u8,
    readout: []const u8,
) !void {
    const start = tui.cell.width(lw.buffered());
    try lw.print("{s}{s}{s}", .{ label_color, label, theme.reset });
    const readout_w = tui.cell.width(readout);
    if (tui.cell.width(label) + readout_w + 2 <= chart_w) {
        try tui.cell.padTo(lw, start + chart_w - readout_w);
        try lw.print("{s}{s}{s}", .{ theme.faint, readout, theme.reset });
    }
}

fn writeLaneAxis(lw: anytype, chart_w: usize) !void {
    try lw.writeAll(theme.axis);
    var i: usize = 0;
    while (i < chart_w) : (i += 1) try lw.writeAll("─");
    try lw.writeAll(theme.reset);
}

fn writeLaneBody(
    lw: anytype,
    lane: Lane,
    series: *const Series,
    ramp: tui.Ramp,
    denom: f32,
    r: usize,
    chart_w: usize,
) !void {
    // The ramp's first stop is at the baseline.
    const cr = r - lane.body_top;
    const row_span: f32 = @floatFromInt(@max(lane.body_rows - 1, 1));
    const t = 1.0 - @as(f32, @floatFromInt(cr)) / row_span;
    try tui.color.writeFg(lw, ramp.at(t));
    try series.chartRow(lw, cr, lane.body_rows, chart_w, denom);
    try lw.writeAll(theme.reset);
}

/// Largest rate the headline displays, in tok/s. Only a corrupt report has
/// more.
const max_display_rate: f32 = 9999;

/// `tok_s` with fewer decimals the larger it is, so that it is never wider
/// than `number_template`. In `buf`.
pub fn formatRate(buf: []u8, tok_s: f32) []const u8 {
    const v = @min(engine_mod.rateOrZero(tok_s), max_display_rate);

    // The text is measured, and not the value, because rounding can add a
    // digit: 99.999 is below 100 and formats as `100.00`.
    if (v < 100) {
        const s = std.fmt.bufPrint(buf, "{d:.2}", .{v}) catch "0";
        if (fitsReservation(s)) return s;
    }
    if (v < 1000) {
        const s = std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch "0";
        if (fitsReservation(s)) return s;
    }
    // Clamped to four digits above, so this form always fits.
    return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "0";
}

/// `bigtext.measure` is linear in scale, so checking at scale 1
/// settles it for every scale.
fn fitsReservation(s: []const u8) bool {
    return tui.bigtext.measure(s, 1) <= tui.bigtext.measure(number_template, 1);
}

/// One row of the left column, into a buffer of its own. `render` cuts it to
/// `left_w`, so what may not fit is left out here: a number cut short reads as
/// another number.
fn writeLeftRow(
    lw: anytype,
    m: Metrics,
    view: View,
    ui: *UiState,
    lr: usize,
    num: []const u8,
    num_color: []const u8,
) !void {
    if (lr == 0) return writeHeadlineCaption(lw, view, ui);

    if (lr >= left_caption_rows and lr - left_caption_rows < m.digit_rows) {
        const dr = lr - left_caption_rows;
        try lw.print(" {s}", .{num_color});
        try tui.bigtext.writeRow(lw, num, dr, m.num_scale);
        try lw.writeAll(theme.reset);
        if (dr == m.digit_rows - 1 and num.len > 0) {
            try lw.print("  {s}tok/s{s}", .{ if (view.running) theme.accent_dark else theme.sep, theme.reset });
        }
        return;
    }

    if (lr == m.statsRow()) return writeRunStats(lw, view, m.left_w);
    if (lr == m.actionRow()) {
        if (view.running) return writeProgress(lw, view.engine, m.left_w);
        return writeIdleHint(lw, view.frame, view.needs_model);
    }
    if (lr == m.compareRow() and m.compare_rows == 1) {
        return writeCompare(lw, view.engine, view.compare.?, m.left_w);
    }
}

/// Names what the headline figure is: after a run its average, since the
/// engine reports tokens ÷ elapsed over the whole run.
fn writeHeadlineCaption(lw: anytype, view: View, ui: *UiState) !void {
    switch (view.engine.progress.state()) {
        .running => try lw.print(" {s}{s}{s}", .{
            theme.label,
            if (!view.engine.progress.have_report) @as([]const u8, "STARTING") else if (view.engine.progress.phase == engine_mod.phase_prefill) "PREFILL" else "DECODE",
            theme.reset,
        }),
        .failed => try lw.print(" {s}NO RESULT{s}", .{ theme.red, theme.reset }),
        .complete => {
            try lw.print(" {s}RUN AVERAGE", .{theme.faint});
            if (ui.lastRunAgeSecs()) |age| {
                if (age < 90) {
                    try lw.print(" · {d}s ago", .{age});
                } else {
                    try lw.print(" · {d}m ago", .{@divTrunc(age, 60)});
                }
            }
            try lw.writeAll(theme.reset);
        },
        .never_ran => try lw.print(" {s}{s}{s}", .{
            theme.faint,
            if (view.needs_model) @as([]const u8, "NO MODEL SELECTED") else "NO RUN YET",
            theme.reset,
        }),
    }
}

/// The two measurements the headline rate is derived from, so a reader can
/// divide one by the other and get it back, and the prefill rate where `cells`
/// leave room for it.
///
/// There is no peak rate to show: the engine reports a running average, whose
/// maximum is only what it reached while the run was still short.
fn writeRunStats(lw: anytype, view: View, cells: usize) !void {
    const progress = view.engine.progress;
    if (progress.state() == .never_ran) return;
    if (progress.state() == .failed) {
        if (progress.producedTokens() > 0) {
            try lw.print(" {s}stopped after {d} tok", .{ theme.faint, progress.producedTokens() });
            try writeWhole(lw, cells, " · {d:.2} s", .{progress.elapsedSeconds()});
            try lw.writeAll(theme.reset);
        } else {
            try lw.print(" {s}the engine produced no tokens{s}", .{ theme.faint, theme.reset });
        }
        return;
    }

    const tokens = progress.producedTokens();
    if (tokens == 0 and progress.elapsed_ns == 0) return;

    try lw.print(" {s}{d} tok{s} · {s}{d:.2} s{s}", .{
        theme.sub, tokens,                    theme.label,
        theme.sub, progress.elapsedSeconds(), theme.label,
    });
    if (engine_mod.validTokS(progress.prefill_tok_s)) {
        try writeWhole(lw, cells, " · prefill {s}{d:.1}{s}", .{ theme.sub, progress.prefill_tok_s, theme.label });
    }
    try lw.writeAll(theme.reset);
}

/// Adds to the row in `lw`, or nothing when that would make it wider than
/// `cells`.
fn writeWhole(lw: anytype, cells: usize, comptime fmt: []const u8, args: anytype) !void {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, fmt, args);
    if (tui.cell.width(lw.buffered()) + tui.cell.width(text) <= cells) try lw.writeAll(text);
}

/// Token progress bar, and the count behind it, in `cells`. The bar has the
/// same length from the first token to the last, and gives up some of it only
/// for a count of more than ten cells.
fn writeProgress(lw: anytype, engine: engine_mod.Engine, cells: usize) !void {
    const progress = engine.progress;
    if (progress.tokens_total > 0) {
        const done = @min(progress.token_index, progress.tokens_total);
        const count_w: usize = 2 * std.fmt.count("{d}", .{progress.tokens_total}) + 1;
        const bar_w = cells -| (2 + @max(count_w, 10));
        const filled = @as(usize, done) * bar_w / @as(usize, progress.tokens_total);
        try lw.print(" {s}", .{theme.accent});
        var i: usize = 0;
        while (i < bar_w) : (i += 1) try lw.writeAll(if (i < filled) "█" else "░");
        try lw.print("{s} {s}{d}{s}/{d}{s}", .{ theme.reset, theme.mid, done, theme.faint, progress.tokens_total, theme.reset });
        return;
    }
    if (progress.have_report) {
        try lw.print(" {s}{d} tok{s}", .{ theme.mid, progress.token_index, theme.reset });
        return;
    }
    try lw.print(" {s}press [r] to run{s}", .{ theme.faint, theme.reset });
}

/// The key to press next, where the progress bar is during a run. The cursor
/// blinks with the seconds of the probe's clock, since a frame is drawn only
/// when something arrives.
fn writeIdleHint(lw: anytype, frame: *const proto.TelemetryFrame, needs_model: bool) !void {
    if (needs_model) {
        try lw.print(" {s}[m]{s} choose a model", .{ theme.accent, theme.sub });
    } else {
        try lw.print(" {s}[r]{s} run benchmark", .{ theme.accent, theme.sub });
    }
    const secs = frame.ts_ns / std.time.ns_per_s;
    if (secs % 2 == 0) try lw.print(" {s}▊", .{theme.accent});
    try lw.writeAll(theme.reset);
}

/// `vs NAME N tok/s · R×`, for the engine `--compare` names, whose name gets
/// the `cells` the figures leave. A failed run has no rate to give a ratio of.
fn writeCompare(lw: anytype, engine: engine_mod.Engine, c: engine_mod.Engine, cells: usize) !void {
    var figures_buf: [160]u8 = undefined;
    var figures: std.Io.Writer = .fixed(&figures_buf);
    try figures.print(" {d:.2} tok/s", .{c.tok_s});
    if (engine.progress.state() != .failed and engine_mod.validTokS(c.tok_s) and engine_mod.validTokS(engine.tok_s)) {
        // Two rates can still be too far apart for their ratio to be finite.
        const ratio = engine.tok_s / c.tok_s;
        if (std.math.isFinite(ratio)) try figures.print("{s} · {d:.2}×", .{ theme.sub, ratio });
    }
    var name_buf: [4 * left_w_max]u8 = undefined;
    const name_w = cells -| (" vs ".len + tui.cell.width(figures.buffered()));
    try lw.print(" {s}vs {s}{s}{s}", .{ theme.faint, tty.fitted(&name_buf, c.name, name_w), figures.buffered(), theme.reset });
}

test "measure bottom-aligns the left column against the last baseline" {
    const m = measure(.{ .content_w = 120, .chart_rows = 10, .term_rows = 40, .show_compare = false });
    try std.testing.expectEqual(@as(usize, 11), m.rows);
    try std.testing.expectEqual(m.rows - (left_caption_rows + m.digit_rows + 3), m.left_top);
    try std.testing.expectEqual(@as(usize, 0), m.lanes[0].caption_row);
}

test "two lanes stack without overlapping and end on the band's last row" {
    for ([_]usize{ 10, 11, 13, 18, 24 }) |chart_rows| {
        const m = measure(.{
            .content_w = 160,
            .chart_rows = chart_rows,
            .term_rows = 47,
            .show_compare = false,
        });
        try std.testing.expectEqual(@as(usize, 2), m.lane_count);
        const top = m.lanes[0];
        const bottom = m.lanes[1];
        // Each lane is caption, body, axis — contiguous and ordered.
        try std.testing.expectEqual(top.caption_row + 1, top.body_top);
        try std.testing.expectEqual(top.body_top + top.body_rows, top.axis_row);
        try std.testing.expectEqual(top.axis_row + 1, bottom.caption_row);
        try std.testing.expectEqual(bottom.body_top + bottom.body_rows, bottom.axis_row);
        try std.testing.expectEqual(m.rows - 1, bottom.axis_row);
        try std.testing.expect(top.body_rows >= lane_body_min);
        try std.testing.expect(bottom.body_rows >= lane_body_min);
        try std.testing.expect(top.body_rows >= bottom.body_rows);
        try std.testing.expect(top.body_rows - bottom.body_rows <= 1);
    }
}

test "a band too short for two lanes keeps the decode lane" {
    const m = measure(.{ .content_w = 160, .chart_rows = 8, .term_rows = 24, .show_compare = false });
    try std.testing.expectEqual(@as(usize, 1), m.lane_count);
    try std.testing.expectEqual(m.rows - 1, m.lanes[0].axis_row);
    try std.testing.expect(m.lanes[0].body_rows >= lane_body_min);
}

test "geometry does not depend on whether a run is live" {
    try std.testing.expect(!@hasField(Budget, "idle"));
    try std.testing.expect(!@hasField(Budget, "running"));
}

test "render emits exactly the measured number of rows" {
    const frame = proto.sentinelFrame(0);
    const series = Series{};
    var ui = UiState{};
    const view = View{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = .{ .name = "zzz", .tok_s = 12.34 },
        .compare = null,
        .running = false,
    };
    const m = measure(.{ .content_w = 120, .chart_rows = 10, .term_rows = 40, .show_compare = false });

    var buf: [65536]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
    try render(&canvas, m, view, &ui);
    try std.testing.expectEqual(m.rows, std.mem.count(u8, out.buffered(), "\n"));
}

test "the block never outgrows the height the dashboard budgeted" {
    for ([_]usize{ 60, 80, 132, 194, 199, 240 }) |content_w| {
        for (7..31) |chart_rows| {
            for ([_]u16{ 20, 24, 30, 36, 47, 120 }) |term_rows| {
                for ([_]bool{ true, false }) |show_compare| {
                    if (minimumRows(show_compare) > chart_rows + 1) continue;
                    const m = measure(.{
                        .content_w = content_w,
                        .chart_rows = chart_rows,
                        .term_rows = term_rows,
                        .show_compare = show_compare,
                    });
                    try std.testing.expect(m.rows <= chart_rows + 1);
                    if (m.chart_w > 0) try std.testing.expectEqual(chart_rows + 1, m.rows);
                    var i: usize = 0;
                    while (i < m.lane_count) : (i += 1) {
                        try std.testing.expect(m.lanes[i].axis_row < m.rows);
                        try std.testing.expect(m.lanes[i].body_rows >= lane_body_min);
                    }
                }
            }
        }
    }
}

test "a chart is either readable or absent, never a sliver" {
    for (40..260) |content_w| {
        const m = measure(.{
            .content_w = content_w,
            .chart_rows = 13,
            .term_rows = 47,
            .show_compare = false,
        });
        try std.testing.expect(m.chart_w == 0 or m.chart_w >= chart_w_min);
        try std.testing.expect(m.left_w <= content_w);
        if (m.chart_w > 0) try std.testing.expect(m.left_w + 2 + m.chart_w <= content_w);
        if (m.chart_w == 0) try std.testing.expectEqual(@as(usize, 0), m.lane_count);
    }
}

test "the left column reserves room for the digits and their unit stack" {
    // A terminal of 200 columns, where digits of double size are widest.
    const m = measure(.{ .content_w = 195, .chart_rows = 13, .term_rows = 47, .show_compare = false });
    try std.testing.expectEqual(@as(usize, 2), m.num_scale);
    try std.testing.expect(m.left_w >= leftContentWidth(2));
    try std.testing.expectEqual(@as(usize, 195), m.left_w + 2 + m.chart_w);
}

test "every formatRate output fits the width the column reserved" {
    const rates = [_]f32{
        0,      0.01,    9.87,    99.99,             100,    123.4,  999.9,   1000,
        1234,   9999,    999_999, std.math.nan(f32),
        // Values that rounding takes past a threshold.
        99.999, 99.995, 99.9999, 999.96,
        999.95, 999.999, 9999.4,
    };
    for ([_]usize{ 1, 2 }) |scale| {
        const reserved = tui.bigtext.measure(number_template, scale);
        for (rates) |rate| {
            var buf: [16]u8 = undefined;
            const text = formatRate(&buf, rate);
            try std.testing.expect(tui.bigtext.measure(text, scale) <= reserved);
        }
    }
}

test "a rate that rounds up sheds a decimal instead of a column" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("100.0", formatRate(&buf, 99.999));
    try std.testing.expectEqualStrings("1000", formatRate(&buf, 999.96));
}

test "formatRate stays within the reservation across a full sweep" {
    const reserved = tui.bigtext.measure(number_template, 1);
    var v: f32 = 0;
    while (v < max_display_rate) : (v += 0.37) {
        var buf: [16]u8 = undefined;
        try std.testing.expect(tui.bigtext.measure(formatRate(&buf, v), 1) <= reserved);
    }
    // And the boundaries themselves, approached from below.
    for ([_]f32{ 100, 1000, max_display_rate }) |edge| {
        for ([_]f32{ 0.0001, 0.001, 0.01 }) |delta| {
            var buf: [16]u8 = undefined;
            try std.testing.expect(tui.bigtext.measure(formatRate(&buf, edge - delta), 1) <= reserved);
        }
    }
}

test "formatRate sheds decimals as the number grows" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("12.34", formatRate(&buf, 12.34));
    try std.testing.expectEqualStrings("123.4", formatRate(&buf, 123.44));
    try std.testing.expectEqualStrings("1234", formatRate(&buf, 1234.4));
    // No rate at all reads as zero; a huge one stops at the display limit.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -7.5 }) |none| {
        try std.testing.expectEqualStrings("0.00", formatRate(&buf, none));
    }
    try std.testing.expectEqualStrings("9999", formatRate(&buf, std.math.floatMax(f32)));
}

test "the compare line shows a ratio only when two rates give a finite one" {
    const largest = std.math.floatMax(f32);
    const Case = struct { engine: f32, compare: f32, ratio: ?[]const u8 };
    for ([_]Case{
        .{ .engine = 30, .compare = 20, .ratio = "1.50×" },
        .{ .engine = 0, .compare = 20, .ratio = null },
        .{ .engine = largest, .compare = 0.5, .ratio = null },
    }) |case| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeCompare(&w, .{ .name = "zzz", .tok_s = case.engine }, .{ .name = "other", .tok_s = case.compare }, left_w_max);
        const line = w.buffered();
        if (case.ratio) |ratio| {
            try std.testing.expect(std.mem.indexOf(u8, line, ratio) != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, line, "×") == null);
        }
    }
}

test "a compare engine's name of any length leaves its row to be drawn" {
    var buf: [row_buf_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeCompare(&w, .{ .name = "zzz", .tok_s = 30 }, .{ .name = "\x1b[31m" ++ "x" ** row_buf_len, .tok_s = 20 }, left_w_max);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "vs ?[31mxxx") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "x 20.00 tok/s") != null);
}

test "the chart starts in its own column whatever the row to its left holds" {
    const frame = proto.sentinelFrame(0);
    const series: Series = .{};
    var ui: UiState = .{};
    var engine: engine_mod.Engine = .{ .name = "zzz", .tok_s = 30 };
    engine.progress = .{ .have_report = true, .phase = engine_mod.phase_done, .token_index = 60, .decode_tok_s = 30, .elapsed_ns = 2_000_000_000 };
    const names = [_][]const u8{
        "",
        "llama.cpp",
        "x" ** 18,
        "x" ** 19,
        "x" ** 40,
        "x" ** 200,
        "模" ** 20,
        "模" ** 200,
        "e\u{301}" ** 400,
        "\x1b[31m" ** 40,
    };
    // Terminals of 80, 132 and 200 columns.
    for ([_]usize{ 75, 127, 195 }) |content_w| {
        const m = measure(.{ .content_w = content_w, .chart_rows = 13, .term_rows = 47, .show_compare = true });
        try std.testing.expect(m.chart_w > 0);
        for (names) |name| {
            var buf: [64 * 1024]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
            try render(&canvas, m, .{
                .frame = &frame,
                .tok_lane = &series,
                .prime_lane = &series,
                .engine = engine,
                .compare = .{ .name = name, .tok_s = 25 },
                .running = false,
            }, &ui);
            // The line stands beside the axis of the last lane.
            const line_end = std.mem.trimEnd(u8, out.buffered(), "\n");
            const line = line_end[std.mem.lastIndexOfScalar(u8, line_end, '\n').? + 1 ..];
            errdefer std.debug.print("{d} cells: {s}\n", .{ content_w, line });
            try std.testing.expect(std.mem.indexOf(u8, line, " 25.00 tok/s") != null);
            try std.testing.expect(std.mem.indexOf(u8, line, " · 1.20×") != null);
            try std.testing.expectEqual(m.chartX(), tui.cell.width(line[0..std.mem.indexOf(u8, line, "─").?]));
            try std.testing.expectEqual(theme.margin + content_w, tui.cell.width(line));
        }
    }
}

test "a long run leaves out words and bar before part of a number" {
    const frame = proto.sentinelFrame(0);
    const series: Series = .{};
    var ui: UiState = .{};
    const m = measure(.{ .content_w = 75, .chart_rows = 13, .term_rows = 47, .show_compare = false });
    try std.testing.expectEqual(@as(usize, 40), m.left_w);
    const Case = struct { tokens: u32, total: u32, elapsed_ns: u64 = 123_450_000_000, prefill: f32, stats: []const u8, stopped: []const u8, count: []const u8 };
    for ([_]Case{
        .{ .tokens = 30, .total = 60, .prefill = 96.4, .stats = " 30 tok · 123.45 s · prefill 96.4", .stopped = " stopped after 30 tok · 123.45 s", .count = " 30/60" },
        // The first is as wide as the column, the second a cell wider.
        .{ .tokens = 1024, .total = 2048, .prefill = 1_234_567.5, .stats = " 1024 tok · 123.45 s · prefill 1234567.5", .stopped = " stopped after 1024 tok · 123.45 s", .count = " 1024/2048" },
        .{ .tokens = 1024, .total = 2048, .prefill = 12_345_678, .stats = " 1024 tok · 123.45 s", .stopped = " stopped after 1024 tok · 123.45 s", .count = " 1024/2048" },
        .{ .tokens = 12_345, .total = 20_000, .prefill = 96.4, .stats = " 12345 tok · 123.45 s · prefill 96.4", .stopped = " stopped after 12345 tok · 123.45 s", .count = " 12345/20000" },
        .{
            .tokens = std.math.maxInt(u32),
            .total = std.math.maxInt(u32),
            .elapsed_ns = std.math.maxInt(u64),
            .prefill = std.math.floatMax(f32),
            .stats = " 4294967295 tok · 18446744073.71 s",
            .stopped = " stopped after 4294967295 tok",
            .count = " 4294967295/4294967295",
        },
    }) |case| {
        var view: View = .{
            .frame = &frame,
            .tok_lane = &series,
            .prime_lane = &series,
            .engine = .{ .name = "zzz", .tok_s = 30, .progress = .{
                .have_report = true,
                .phase = engine_mod.phase_decode,
                .token_index = case.tokens,
                .tokens_total = case.total,
                .decode_tok_s = 30,
                .prefill_tok_s = case.prefill,
                .elapsed_ns = case.elapsed_ns,
            } },
            .compare = null,
            .running = true,
        };
        var rows: [3][tui.scratch_len]u8 = undefined;
        const stats_row = try leftRowText(&rows[0], m, view, &ui, m.statsRow());
        try std.testing.expectEqualStrings(case.stats, stats_row);
        const progress_row = try leftRowText(&rows[1], m, view, &ui, m.actionRow());
        try std.testing.expect(std.mem.endsWith(u8, progress_row, case.count));
        view.engine.progress.markFailed();
        const stopped_row = try leftRowText(&rows[2], m, view, &ui, m.statsRow());
        try std.testing.expectEqualStrings(case.stopped, stopped_row);
        for ([_][]const u8{ stats_row, progress_row, stopped_row }) |row| try std.testing.expect(tui.cell.width(row) <= m.left_w);
    }
}

/// Row `lr` of the left column without its colours, in `buf`.
fn leftRowText(buf: []u8, m: Metrics, view: View, ui: *UiState, lr: usize) ![]const u8 {
    var coloured: [tui.scratch_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&coloured);
    try writeLeftRow(&w, m, view, ui, lr, "", "");
    var plain: std.Io.Writer = .fixed(buf);
    var rest: []const u8 = w.buffered();
    while (rest.len > 0) {
        const unit = tui.cell.step(rest);
        if (rest[0] != 0x1b) try plain.writeAll(rest[0..unit.bytes]);
        rest = rest[unit.bytes..];
    }
    return plain.buffered();
}

test "the tokens and seconds on screen divide back into the headline" {
    // During a run it is the tokens produced so far, not the run's target.
    var ui = UiState{};
    const frame = proto.sentinelFrame(0);
    const lane = Series{};
    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 12.34 };
    engine.progress = .{
        .have_report = true,
        .phase = engine_mod.phase_decode,
        .token_index = 30,
        .tokens_total = 60,
        .decode_tok_s = 12.34,
        .elapsed_ns = 2_431_118_314,
    };

    var buf: [tui.scratch_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRunStats(&w, .{
        .frame = &frame,
        .tok_lane = &lane,
        .prime_lane = &lane,
        .engine = engine,
        .compare = null,
        .running = true,
    }, left_w_min);
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "30 tok") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "2.43 s") != null);
    // 30 / 2.43 = 12.35, which is the headline. 60 / 2.43 is not.
    try std.testing.expect(std.mem.indexOf(u8, text, "60 tok") == null);
    _ = &ui;
}

test "nothing is claimed before a run has happened" {
    var ui = UiState{};
    const frame = proto.sentinelFrame(0);
    const lane = Series{};
    const engine = engine_mod.Engine{ .name = "zzz", .tok_s = 20.41 };

    var buf: [tui.scratch_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const view = View{
        .frame = &frame,
        .tok_lane = &lane,
        .prime_lane = &lane,
        .engine = engine,
        .compare = null,
        .running = false,
    };
    try writeRunStats(&w, view, left_w_min);
    // The rate of `--engine zzz:20.41` is not a measurement.
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);

    var cap_buf: [tui.scratch_len]u8 = undefined;
    var cw: std.Io.Writer = .fixed(&cap_buf);
    try writeHeadlineCaption(&cw, view, &ui);
    try std.testing.expect(std.mem.indexOf(u8, cw.buffered(), "NO RUN YET") != null);
}

test "a finished run is captioned as the average it is" {
    var ui = UiState{};
    const frame = proto.sentinelFrame(0);
    const lane = Series{};
    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 59.44 };
    engine.progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .token_index = 32,
        .tokens_total = 32,
        .decode_tok_s = 59.44,
        .elapsed_ns = 538_400_000,
    };

    var buf: [tui.scratch_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHeadlineCaption(&w, .{
        .frame = &frame,
        .tok_lane = &lane,
        .prime_lane = &lane,
        .engine = engine,
        .compare = null,
        .running = false,
    }, &ui);
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "RUN AVERAGE") != null);
    // That would read as the latest sample.
    try std.testing.expect(std.mem.indexOf(u8, text, "LAST RUN") == null);
}

test "a logo taller than 110% of the digits is dropped, not drawn" {
    const wide = Budget{
        .content_w = 240,
        .chart_rows = 24,
        .term_rows = 60,
        .show_compare = false,
    };

    // The cap follows the digits the number has with no plate.
    const bare = measure(wide);
    const cap = maxPlateArtRows(bare.num_scale);
    try std.testing.expect(cap > 0);

    var at_cap = wide;
    at_cap.plate_side = .right;
    at_cap.plate_w = 20;
    at_cap.plate_art_rows = cap;
    at_cap.plate_rows = cap + 3;
    const seated = measure(at_cap);
    try std.testing.expect(seated.plate_side == .right);
    try std.testing.expectEqual(bare.num_scale, seated.num_scale);

    var over = at_cap;
    over.plate_art_rows = cap + 1;
    over.plate_rows = cap + 4;
    const dropped = measure(over);
    try std.testing.expect(dropped.plate_side == .off);
    try std.testing.expectEqual(@as(usize, 0), dropped.plate_w);

    try std.testing.expectEqual(bare.chart_w, dropped.chart_w);
}

test "the proportion cap tracks the digit scale" {
    try std.testing.expectEqual(@as(usize, 5), maxPlateArtRows(1));
    try std.testing.expectEqual(@as(usize, 11), maxPlateArtRows(2));
}

test "the widest catalogued plate fits the hero row buffer" {
    const wide_art = tui.logo.Bitmap{
        .w = credit.max_plate_w,
        .h = 2,
        .px = &(.{tui.Rgb.hex("#f5c518")} ** (credit.max_plate_w * 2)),
    };
    var line_buf: [row_buf_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    // A full chart row, then the plate.
    try tui.padWidth(&lw, theme.margin);
    var i: usize = 0;
    while (i < 200) : (i += 1) try lw.writeAll("\x1b[38;2;20;52;58m\u{2587}");
    try tui.logo.writeBitmapRow(&lw, wide_art, 0);
    try std.testing.expect(lw.buffered().len <= row_buf_len);
}
