//! Composes one frame of the bench dashboard. This file decides how many rows
//! each band gets at the terminal's size; each band draws itself.
//!
//! Layout, top to bottom:
//!   top margin · title bar · rule
//!   hero (big number + chart backdrop) · rule
//!   stats grid · peer bands
//!   rule · footer keybinds

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const cli = @import("../cli.zig");
const credit_mod = @import("credit.zig");
const engine_mod = @import("../engine.zig");
const test_marks = @import("test_marks.zig");
const peer_mod = @import("../peer.zig");
const Peer = peer_mod.Peer;
const Series = @import("../series.zig").Series;
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");

const hero = @import("hero.zig");
const output_panel = @import("output.zig");
const peer_band = @import("peer_band.zig");
const run_policy = @import("../run_policy.zig");
const race = @import("race.zig");
const stats = @import("stats.zig");
const state = @import("state.zig");
const theme = @import("theme.zig");
const title_bar = @import("title_bar.zig");

const UiState = state.UiState;

/// Bytes one frame may take. Most are the hero chart's: about 600 of block
/// glyphs a row at the 200-column cap.
const frame_buf_size: usize = 32768 + logo_frame_slack;

/// Least terminal height with a blank row on either side of the hero.
const rhythm_min_rows: usize = 28;

/// Fixed chrome around the hero: top margin, title, three rules, and
/// the footer.
const chrome_rows: usize = 6;

/// Bytes for the colours of a logo, which can change in every cell.
const logo_frame_slack: usize = 64 * 1024;

/// Bounds of the chart's height. The last keeps a frame of the greatest width,
/// with every peer, within `frame_buf_size`.
const chart_rows_min: usize = 7;
const chart_rows_floor_cap: usize = 13;
const chart_rows_max: usize = 24;

/// Everything one frame is drawn from, borrowed for that frame.
const Snapshot = struct {
    frame: *const proto.TelemetryFrame,
    tok_lane: *const Series,
    prime_lane: *const Series,
    engine: engine_mod.Engine,
    compare: ?engine_mod.Engine,
    hello: *const proto.Hello,
    hardware_info: ?*const proto.HardwareInfo,
    peers: []const Peer,
    /// The credit plate and where it goes, or null when no `--logo`
    /// was named.
    credit: ?credit_mod.Credit = null,
    credit_at: cli.LogoAt = .right,
    /// Which multi-device layout to draw.
    multi: cli.Multi = .bands,
    /// The primary device's generated text. Drawn only while
    /// `UiState.show_output` is on.
    output: ?output_panel.Panel = null,
    /// What each device is set to run, the primary's first. Null for a device
    /// the policy does not reach (`Session.policyManaged`), for which none is
    /// drawn.
    policies: []const ?run_policy.Shown = &.{},
    /// No configured engine has a selected model for the next run.
    needs_model: bool = false,
    /// The primary's run comes from an engine this process started, so the
    /// probe's socket does not tell whether the column is live.
    local_run_live: bool = false,

    /// The policy for device `index`, or the default when the caller
    /// supplied none — the golden fixture and the tests do.
    pub fn policyFor(self: Snapshot, index: usize) ?run_policy.Shown {
        if (index < self.policies.len) return self.policies[index];
        return .{ .policy = .{} };
    }
};

/// Draw a frame, push it to the terminal, then let a pending `e`
/// snapshot consume the exact bytes that were displayed.
pub fn render(snap: Snapshot, ui: *UiState, view: tui.Viewport) !void {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(snap, ui, view, &out);
    const rendered = out.buffered();
    try tty.write(rendered);
    state.consumeExport(ui, rendered);
}

/// Compose one frame into `out`.
fn draw(snap: Snapshot, ui: *UiState, view: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);

    // Never `\x1b[2J`: iTerm2 and a few other terminals push what it clears
    // into the scrollback, even on the alternate screen. Every row ends with
    // `[K` instead, and the frame with `[J`.
    try canvas.home();

    if (view.too_small) return renderTooSmall(&canvas, view, theme.limits.min_rows);

    if (snap.multi == .race) return drawRace(snap, ui, view, &canvas);

    const running = snap.engine.progress.isRunning();
    const show_compare = snap.compare != null;
    const content_w = view.content_w;
    const term_rows = view.rowsOr(24);

    const stats_rows = stats.rowCount(content_w);
    const hero_rows_min = hero.minimumRows(show_compare);

    // `top` sets the text beside the mark, since above the number it is rows
    // that are scarce.
    const laid_out: ?credit_mod.Credit = if (snap.credit) |c| blk: {
        var placed = c;
        placed.layout = if (snap.credit_at == .top) .beside else .stacked;
        break :blk placed;
    } else null;

    const credit: ?credit_mod.Credit = if (laid_out) |c| c.forDigits(
        hero.maxPlateArtRows(hero.digitScale(.{
            .content_w = content_w,
            .chart_rows = chart_rows_floor_cap,
            .term_rows = term_rows,
            .show_compare = show_compare,
        })),
    ) else null;
    // The OUTPUT panel is dropped when the hero needs its rows.
    const base_essential = chrome_rows + stats_rows +
        peer_band.rowCount(snap.peers.len) + hero_rows_min;
    const panel_rows: usize = if (ui.show_output and snap.output != null and
        term_rows >= base_essential + output_panel.rows) output_panel.rows else 0;

    const essential_rows = base_essential + panel_rows;
    if (term_rows < essential_rows) return renderTooSmall(&canvas, view, essential_rows);

    // The blank rows must not cost the smallest chart a row.
    const rhythm_rows: usize = if (term_rows >= rhythm_min_rows and
        term_rows >= essential_rows + 2) 1 else 0;
    const fixed_rows = chrome_rows + 2 * rhythm_rows + stats_rows +
        peer_band.rowCount(snap.peers.len) + panel_rows;
    const chart_budget = term_rows - fixed_rows - 1;
    const chart_cap = @min(chart_rows_max, @max(chart_rows_floor_cap, term_rows * 2 / 5));
    const chart_rows = @min(chart_budget, chart_cap);
    std.debug.assert(chart_rows >= chart_rows_min);

    const plate_rows: usize = if (credit) |c| c.rows() else 0;

    // A plate beside the chart stretches the band to its own height, so one
    // that does not fit is dropped. For one above the number, `hero.measure`
    // checks `band_max`.
    const band_max = chart_budget + 1;
    const side: hero.PlateSide = if (credit == null) .off else switch (snap.credit_at) {
        .left => .left,
        .right => .right,
        .top => .above,
    };
    const in_band = side == .above or (side != .off and plate_rows <= band_max);

    const metrics = hero.measure(.{
        .content_w = content_w,
        .chart_rows = chart_rows,
        .term_rows = term_rows,
        .show_compare = show_compare,
        .band_max = band_max,
        .plate_w = if (in_band) credit.?.width() else 0,
        .plate_rows = if (in_band) plate_rows else 0,
        .plate_art_rows = if (in_band) credit.?.mark.rows() else 0,
        .plate_art_w = if (in_band) credit.?.mark.cols() else 0,
        .plate_side = if (in_band) side else .off,
    });

    try canvas.blank();
    try title_bar.render(&canvas, snap.hello, snap.engine, snap.policyFor(0), ui, content_w);
    try canvas.rule(content_w);

    try hero.render(&canvas, metrics, .{
        .frame = snap.frame,
        .tok_lane = snap.tok_lane,
        .prime_lane = snap.prime_lane,
        .prime_label = if (wire.isSampledMac(snap.hello)) "P-cores" else "prime",
        .telemetry_available = !isSynthetic(snap.hello),
        .engine = snap.engine,
        .compare = snap.compare,
        .running = running,
        .needs_model = snap.needs_model,
        .credit = if (metrics.plate_side != .off) credit else null,
    }, ui);

    try canvas.rule(content_w);
    if (panel_rows > 0) try output_panel.render(&canvas, snap.output.?, content_w);
    if (rhythm_rows > 0) try canvas.blank();

    if (isSynthetic(snap.hello)) {
        const notice = "Device telemetry unavailable; speed is measured.";
        try canvas.rowPrint("{s}{s}", .{ theme.margin_pad, tui.cell.truncate(notice, content_w) });
        for (1..stats_rows) |_| try canvas.blank();
    } else try stats.render(&canvas, .{
        .frame = snap.frame,
        .hello = snap.hello,
        .hardware_info = snap.hardware_info,
        .ios_probe = wire.isIosProbe(snap.hello),
        .mac_probe = wire.isSampledMac(snap.hello),
        .idle = !running,
    }, content_w);

    if (snap.peers.len > 0) {
        try peer_band.renderHeading(&canvas);
        // The primary device is 1, so peers are numbered from 2.
        for (snap.peers, 0..) |*p, i| try peer_band.render(&canvas, p, i + 2, snap.policyFor(i + 1), content_w);
    }

    if (rhythm_rows > 0) try canvas.blank();
    try canvas.rule(content_w);
    try renderFooter(&canvas, ui, content_w, snap.needs_model);

    try canvas.finish();
}

/// Rows the race layout spends outside the grid: a top margin, the
/// title, a rule, a blank, then a blank, a rule and the footer.
const race_chrome_rows: usize = 7;

/// The race layout: chrome, then one column per device. Like `draw` it fits
/// the terminal.
fn drawRace(snap: Snapshot, ui: *UiState, view: tui.Viewport, canvas: *tui.Canvas) !void {
    const content_w = view.content_w;
    const term_rows = view.rowsOr(24);

    var buf: [1 + cli.max_peers]race.Entry = undefined;
    const entries = raceEntries(snap, &buf);
    entries[0].connected = snap.local_run_live or !ui.isDisconnected();
    if (ui.sort_race) std.sort.insertion(race.Entry, entries, {}, race.fasterFirst);

    // The digit scale decides the grid's height, so it comes before the check
    // that the grid fits.
    const scale = race.digitScale(entries.len, content_w, term_rows -| race_chrome_rows);
    const needed = race_chrome_rows + race.rowsFor(scale);
    if (term_rows < needed) return renderTooSmall(canvas, view, needed);

    const shown = race.columnCount(entries.len, content_w);
    try canvas.blank();
    try title_bar.renderRace(canvas, entries.len, shown, modelName(snap), modelAgreement(snap), content_w);
    try canvas.rule(content_w);
    try canvas.blank();
    try race.render(canvas, entries, content_w, scale);
    try canvas.blank();
    try canvas.rule(content_w);
    var busy = false;
    for (entries) |entry| busy = busy or entry.state == .running;
    try renderRaceFooter(canvas, ui, content_w, snap.needs_model, busy);
    try canvas.finish();
}

/// Whether every device in the window reports the same model. A device that
/// has not sent its `Hello`, or that names no model, is passed over.
fn modelAgreement(snap: Snapshot) title_bar.ModelAgreement {
    var reference: []const u8 = modelName(snap);
    var seen: usize = if (reference.len > 0) 1 else 0;

    for (snap.peers) |*peer| {
        if (!peer.have_hello) continue;
        const name = proto.Hello.nameSlice(&peer.helloPtr().model_name);
        if (name.len == 0) continue;
        if (reference.len == 0) {
            reference = name;
            seen = 1;
            continue;
        }
        if (!std.mem.eql(u8, reference, name)) return .differ;
        seen += 1;
    }
    return if (seen > 1) .same else .unknown;
}

/// Every device in the window, the primary first and then the peers in the
/// order they were given. In `buf`, whose length is the most there can be.
fn raceEntries(snap: Snapshot, buf: []race.Entry) []race.Entry {
    const p = snap.engine.progress;
    buf[0] = .{
        .name = primaryName(snap),
        .soc = proto.Hello.nameSlice(&snap.hello.soc_name),
        .rate = if (p.state() == .failed)
            std.math.nan(f32)
        else if (engine_mod.validTokS(p.decode_tok_s))
            p.decode_tok_s
        else
            snap.engine.tok_s,
        .tokens = p.token_index,
        .tokens_total = p.tokens_total,
        .elapsed_ns = p.elapsed_ns,
        .state = p.state(),
        .activity = p.activityLabel(),
        .policy = snap.policyFor(0),
        .series = snap.tok_lane,
        .prime = if (isSynthetic(snap.hello)) null else snap.prime_lane,
    };

    var n: usize = 1;
    for (snap.peers) |*peer| {
        if (n >= buf.len) break;
        const pp = peer.engine_progress;
        buf[n] = .{
            .name = peerName(peer),
            .soc = if (peer.have_hello) proto.Hello.nameSlice(&peer.helloPtr().soc_name) else "",
            .rate = if (!peer.have_engine_report or pp.state() == .failed)
                std.math.nan(f32)
            else if (engine_mod.validTokS(pp.decode_tok_s))
                pp.decode_tok_s
            else
                peer.last_tok_s,
            .tokens = pp.token_index,
            .tokens_total = pp.tokens_total,
            .elapsed_ns = pp.elapsed_ns,
            .state = pp.state(),
            .activity = pp.activityLabel(),
            .connected = peer.sock_opt != null,
            .policy = snap.policyFor(n),
            .series = &peer.tok_series,
            .prime = if (peer.have_hello and isSynthetic(peer.helloPtr())) null else &peer.prime_series,
        };
        n += 1;
    }
    return buf[0..n];
}

fn isSynthetic(hello: *const proto.Hello) bool {
    return std.mem.eql(u8, proto.Hello.sourceSlice(&hello.source), "synthetic");
}

test "single-device synthetic telemetry is explicitly unavailable" {
    var hello: proto.Hello = .{};
    fillName(&hello.source, "synthetic");
    var frame = proto.sentinelFrame(0);
    var series: Series = .{};
    var ui: UiState = .{};
    var buf: [64 * 1024]u8 = undefined;
    for ([_]u16{ 56, 57, 60, 64, 67, 68, 80, 150 }) |cols| {
        for ([_]u16{ 27, 45 }) |rows| {
            var out: std.Io.Writer = .fixed(&buf);
            const view = tui.Viewport.fromWinsize(.{
                .col = cols,
                .row = rows,
                .xpixel = 0,
                .ypixel = 0,
            }, theme.limits);
            try draw(.{
                .hello = &hello,
                .frame = &frame,
                .engine = .{ .name = "zzz", .tok_s = 0 },
                .compare = null,
                .hardware_info = null,
                .tok_lane = &series,
                .prime_lane = &series,
                .peers = &.{},
            }, &ui, view, &out);
            try expectFits(out.buffered(), cols, rows, view.content_w, "synthetic telemetry");
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Device telemetry unavailable") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "T H E R M A L") == null);
        }
    }
}

test "a sampled Mac shows its telemetry instead of the unavailable notice" {
    var hello: proto.Hello = .{ .platform = proto.platform_darwin };
    fillName(&hello.source, proto.source_darwin);
    var frame = proto.sentinelFrame(0);
    frame.cpu_util_pct[0] = 47;
    frame.cpu_util_pct[1] = 9;
    frame.sys_used_mb = 48 * 1024;
    frame.sys_total_mb = 128 * 1024;
    frame.ios_thermal_state = @intFromEnum(proto.IosThermalState.nominal);
    var series: Series = .{};
    var ui: UiState = .{};
    var buf: [64 * 1024]u8 = undefined;
    for ([_]u16{ 56, 57, 60, 64, 67, 68, 80, 150 }) |cols| {
        for ([_]u16{ 27, 45 }) |rows| {
            var out: std.Io.Writer = .fixed(&buf);
            const view = tui.Viewport.fromWinsize(.{
                .col = cols,
                .row = rows,
                .xpixel = 0,
                .ypixel = 0,
            }, theme.limits);
            try draw(.{
                .hello = &hello,
                .frame = &frame,
                .engine = .{ .name = "zzz", .tok_s = 0 },
                .compare = null,
                .hardware_info = null,
                .tok_lane = &series,
                .prime_lane = &series,
                .peers = &.{},
            }, &ui, view, &out);
            try expectFits(out.buffered(), cols, rows, view.content_w, "sampled Mac telemetry");
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Device telemetry unavailable") == null);
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "P-core") != null);
        }
    }
}

test "comparison shows a loading peer and omits synthetic load measurements" {
    var hello = proto.Hello{};
    fillName(&hello.device_name, "Mac");
    fillName(&hello.source, "synthetic");
    var phone = Peer{ .label = "phone", .endpoint = "tcp:8001", .sock_opt = 0 };
    phone.engine_progress.markStarted(64);
    const frame = proto.sentinelFrame(0);
    const series = Series{};
    const snap: Snapshot = .{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = .{ .name = "zzz", .tok_s = 0 },
        .compare = null,
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{phone},
        .multi = .race,
    };
    var entries: [2]race.Entry = undefined;
    _ = raceEntries(snap, &entries);
    try std.testing.expect(entries[0].prime == null);
    try std.testing.expect(entries[1].prime != null);
    try std.testing.expectEqual(engine_mod.State.running, entries[1].state);
    try std.testing.expectEqualStrings("starting", entries[1].activity);
    for ([_]u16{ 80, 132, 200 }) |cols| {
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var ui: UiState = .{};
        try draw(snap, &ui, tui.Viewport.fromWinsize(.{ .col = cols, .row = 36, .xpixel = 0, .ypixel = 0 }, theme.limits), &out);
        const text = out.buffered();
        try std.testing.expect(std.mem.indexOf(u8, text, "● starting") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, theme.disabled ++ "[r]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, theme.disabled ++ "[c]") != null);
    }
}

test "a run that failed has no rate to lead, sort or show" {
    const frame = proto.sentinelFrame(0);
    const series: Series = .{};
    var hello: proto.Hello = .{};
    fillName(&hello.device_name, "example-phone");
    var report: proto.EngineReport = .{ .phase = engine_mod.phase_decode, .ts_ns = 1_000_000_000, .token_index = 30, .tokens_total = 64, .decode_tok_s = 30, .prefill_tok_s = 0 };
    var decoding: engine_mod.Progress = .{};
    decoding.update(report);
    var done = decoding;
    done.phase = engine_mod.phase_done;
    done.decode_tok_s = 24.5;

    var ends: [3]Peer = @splat(.{ .label = "example-pi", .endpoint = "tcp:7780", .sock_opt = 0 });
    for (&ends) |*peer| _ = peer.applyFrame(.{ .telemetry = frame });
    // A run given up, one that broke off, and a rate with no tokens behind it.
    for (ends[0..2]) |*peer| _ = peer.applyFrame(.{ .engine_report = report });
    const still_running = ends[0];
    ends[0].engine_progress.markAbandoned();
    ends[1].engine_progress.markFailed();
    report.phase = engine_mod.phase_done;
    report.token_index = 0;
    report.decode_tok_s = 250_000;
    _ = ends[2].applyFrame(.{ .engine_report = report });

    var snap: Snapshot = .{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = .{ .name = "zzz", .tok_s = 24.5, .progress = done },
        .compare = .{ .name = "llama.cpp", .tok_s = 20 },
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{},
    };
    const view = tui.Viewport.fromWinsize(.{ .col = 110, .row = 40, .xpixel = 0, .ypixel = 0 }, theme.limits);
    const figure = theme.label ++ "avg" ++ theme.reset;
    var ui: UiState = .{ .sort_race = true };
    var buf: [frame_buf_size]u8 = undefined;
    var entry_buf: [2]race.Entry = undefined;
    for (ends) |peer| {
        snap.peers = &.{peer};
        const entries = raceEntries(snap, &entry_buf);
        try std.testing.expectEqual(engine_mod.State.failed, entries[1].state);
        try std.testing.expect(!engine_mod.validTokS(entries[1].rate));
        std.sort.insertion(race.Entry, entries, {}, race.fasterFirst);
        try std.testing.expectEqualStrings("example-phone", entries[0].name);
        // One figure among the columns, the primary's, and none in the bands.
        for ([_]cli.Multi{ .race, .bands }, [_]usize{ 1, 0 }) |multi, figures| {
            snap.multi = multi;
            var out: std.Io.Writer = .fixed(&buf);
            try draw(snap, &ui, view, &out);
            try std.testing.expectEqual(figures, std.mem.count(u8, out.buffered(), figure));
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "✗ failed") != null);
        }
    }

    // A run still going leads on the average it has so far.
    snap.peers = &.{still_running};
    try std.testing.expectEqual(@as(f32, 30), raceEntries(snap, &entry_buf)[1].rate);
    snap.multi = .bands;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(snap, &ui, view, &out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), figure));

    // The same of the primary, and of its ratio to the engine compared with.
    snap.peers = &.{};
    for ([_]bool{ false, true }) |failed| {
        var progress = decoding;
        if (failed) progress.markFailed();
        snap.engine = .{ .name = "zzz", .tok_s = 30, .progress = progress };
        try std.testing.expectEqual(!failed, engine_mod.validTokS(raceEntries(snap, &entry_buf)[0].rate));
        out = .fixed(&buf);
        try draw(snap, &ui, view, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "20.00 tok/s") != null);
        try std.testing.expectEqual(!failed, std.mem.indexOf(u8, out.buffered(), "1.50×") != null);
    }
}

fn primaryName(snap: Snapshot) []const u8 {
    const dev = proto.Hello.nameSlice(&snap.hello.device_name);
    return if (dev.len > 0) dev else "this device";
}

fn peerName(peer: *const Peer) []const u8 {
    if (peer.label.len > 0) return peer.label;
    if (peer.have_hello) {
        const dev = proto.Hello.nameSlice(&peer.helloPtr().device_name);
        if (dev.len > 0) return dev;
    }
    return peer.endpoint;
}

/// The primary's model, or "" when nothing names one.
fn modelName(snap: Snapshot) []const u8 {
    if (snap.engine.model.len > 0) return snap.engine.model;
    return proto.Hello.nameSlice(&snap.hello.model_name);
}

fn renderRaceFooter(canvas: *tui.Canvas, ui: *UiState, content_w: usize, needs_model: bool, busy: bool) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    try lw.print("{s} ", .{theme.margin_pad});
    if (needs_model) try lw.print("{s}[m]{s}{s}  ", .{ theme.accent, theme.sub, if (content_w >= 85) @as([]const u8, " choose model") else "odel" });
    // Dimmed means the key is refused right now, which only a run in progress
    // does. Without a model `[m]` goes first, and `r` opens the same picker.
    const action_color = if (busy) theme.disabled else theme.accent;
    const action_label = if (busy) theme.disabled else theme.label;
    try lw.print("{s}[r]{s}un all  ", .{ action_color, action_label });
    if (!needs_model) try lw.print("{s}[m]{s}odel  ", .{ action_color, action_label });
    if (content_w >= 95) try lw.print("{s}[p]{s}arams  ", .{ action_color, action_label });
    try lw.print("{s}[c]{s}ompare  ", .{ action_color, action_label });
    if (content_w >= 70) try lw.print("{s}[s]{s}ort  ", .{ theme.accent, theme.label });
    if (content_w >= 70) try lw.print("{s}[e]{s}xport  ", .{ theme.accent, theme.label });
    try lw.print("{s}[q]{s}uit{s}", .{ theme.accent, theme.label, theme.reset });
    try finishFooter(canvas, ui, &lw, content_w);
}

/// The message for a viewport too small for the dashboard, in the longest of
/// three forms that fits, cut when even the shortest does not.
fn renderTooSmall(canvas: *tui.Canvas, view: tui.Viewport, min_rows: usize) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    try lw.print("zzzbench: terminal too small ({d}×{d}, need ≥{d}×{d})", .{
        view.cols,
        view.rows,
        theme.limits.min_cols,
        min_rows,
    });

    const cols: usize = view.cols;
    if (tui.cell.width(lw.buffered()) > cols) {
        var short_buf: [tui.scratch_len]u8 = undefined;
        var sw: std.Io.Writer = .fixed(&short_buf);
        try sw.print("need ≥{d}×{d}", .{ theme.limits.min_cols, min_rows });
        try canvas.writeRaw(tui.cell.truncate(sw.buffered(), cols));
        try canvas.finish();
        return;
    }

    try canvas.writeRaw(lw.buffered());
    try canvas.finish();
}

/// Cells the flash decoration costs around the message itself:
/// four of separation, `« `, and ` »`.
const flash_decoration_w: usize = 4 + 2 + 2;

fn renderFooter(canvas: *tui.Canvas, ui: *UiState, content_w: usize, needs_model: bool) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    try lw.print("{s} ", .{theme.margin_pad});
    // Without a model `[m]` goes first, and `r` opens the same picker.
    if (needs_model) {
        try lw.print("{s}[m]{s}odel  {s}[r]{s}un  ", .{ theme.accent, theme.label, theme.accent, theme.label });
    } else {
        try lw.print("{s}[r]{s}un  {s}[m]{s}odel  ", .{ theme.accent, theme.label, theme.accent, theme.label });
    }
    try lw.print("{s}[p]{s}arams  {s}[c]{s}ompare  {s}[o]{s}utput  {s}[e]{s}xport  {s}[q]{s}uit{s}", .{
        theme.accent, theme.label,  theme.accent, theme.label,  theme.accent,
        theme.label,  theme.accent, theme.label,  theme.accent, theme.label,
        theme.reset,
    });
    try finishFooter(canvas, ui, &lw, content_w);
}

/// Draws every footer's row: its `keys`, and the message beside them, which
/// can be any text, such as a line an engine wrote to stderr. One that does
/// not fit there whole has the row to itself for the seconds it is shown. A
/// status is cut beside the keys instead, since it lasts as long as an outage.
///
/// The row is the frame's last, so it is written without a line break —
/// `canvas.finish()` supplies the erase codes.
fn finishFooter(canvas: *tui.Canvas, ui: *UiState, keys: *std.Io.Writer, content_w: usize) !void {
    const right_edge = theme.margin + content_w;
    if (ui.currentFlash()) |msg| {
        // Filtered before it is measured: an escape counts as no cells.
        var safe_buf: [512]u8 = undefined;
        const safe = tui.sanitize.into(&safe_buf, msg);
        const room = right_edge -| (tui.cell.width(keys.buffered()) + flash_decoration_w);
        if (!ui.isDisconnected() and (ui.export_notice or tui.cell.width(safe) > room)) {
            try canvas.writeRaw(theme.margin_pad ++ theme.sub);
            try canvas.writeRaw(tui.cell.truncate(safe, content_w));
            return canvas.writeRaw(theme.reset);
        }
        if (room > 0) try keys.print("    {s}« {s} »{s}", .{ theme.sub, tui.cell.truncate(safe, room), theme.reset });
    }
    // With `[o]utput` the keys alone are wider than the narrowest layouts.
    try canvas.writeRaw(tui.cell.truncate(keys.buffered(), right_edge));
}

test "export confirmation keeps its saved path visible in both narrow footers" {
    for ([_]bool{ false, true }) |race_view| {
        var buf: [2048]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
        var ui: UiState = .{};
        const notice = "Saved exports/bench-20260920-143835.html";
        ui.flash(notice);
        ui.export_notice = true;
        if (race_view) try renderRaceFooter(&canvas, &ui, 52, false, false) else try renderFooter(&canvas, &ui, 52, false);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), notice) != null);
        try std.testing.expect(tui.cell.width(out.buffered()) <= 54);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "[r]") == null);
    }
}

// --- golden test ---------------------------------------------------
//
// `dashboard.golden` pins the exact bytes of a fixed snapshot across five
// terminal sizes and six states. Regenerate it only for a change you meant,
// and read the diff:
//
//     zig build update-golden
//     git diff tools/zzzbench/ui/testdata/dashboard.golden
//
// The step runs `update_golden.zig`, which writes `goldenFrames`.

const golden = @embedFile("testdata/dashboard.golden");

/// Bytes that hold every golden frame at once.
pub const golden_buf_size = 8 * frame_buf_size;

/// Writes every golden frame to `out`, the same bytes each time: nothing here
/// reads a clock.
pub fn goldenFrames(out: *std.Io.Writer) !void {
    var hello = proto.Hello{};
    fillName(&hello.device_name, "PHONE01");
    fillName(&hello.soc_name, "SOC001");
    // For the race header, which says whether the devices agree on a model.
    fillName(&hello.model_name, "Sample-8B-Q4_0");
    hello.has_engine = 1;

    var tok = Series{ .floor = peer_mod.tok_floor };
    for (0..47) |i| tok.push(6.0 + @as(f32, @floatFromInt(i % 13)) * 0.9);
    // Load throughout and decode only for the second half, for a filled lane
    // and one whose run has not reached the left edge yet.
    var tok_lane = Series{};
    var prime_lane = Series{};
    for (0..62) |i| {
        tok_lane.push(if (i < 31) 0 else 6.0 + @as(f32, @floatFromInt(i % 13)) * 0.9);
        prime_lane.push(@as(f32, @floatFromInt((i * 17) % 100)));
    }

    const frame = proto.sentinelFrame(12 * std.time.ns_per_s);

    var running_engine = engine_mod.Engine{ .name = "zzz", .tok_s = 12.34, .model = "Sample-8B-Q4_0" };
    running_engine.progress = .{
        .have_report = true,
        .phase = engine_mod.phase_decode,
        .token_index = 30,
        .tokens_total = 60,
        .decode_tok_s = 12.34,
        .prefill_tok_s = 96.4,
        // 30 tokens at 12.34 tok/s.
        .elapsed_ns = 2_431_118_314,
    };
    var idle_engine = running_engine;
    idle_engine.progress.phase = engine_mod.phase_done;
    idle_engine.progress.token_index = 60;
    idle_engine.progress.elapsed_ns = 4_862_236_629;
    const fresh_engine = engine_mod.Engine{ .name = "zzz", .tok_s = 0, .model = "Sample-8B-Q4_0" };
    // What a probe sends when its engine exits without a report: the last
    // phase, with every measurement 0.
    var crashed_engine = engine_mod.Engine{ .name = "zzz", .tok_s = 0, .model = "Sample-8B-Q4_0" };
    crashed_engine.progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .elapsed_ns = 1_204_000_000,
    };
    // An engine killed while decoding, whose partial average is no result.
    var killed_engine = running_engine;
    killed_engine.progress.markFailed();
    const compare = engine_mod.Engine{ .name = "llama.cpp", .tok_s = 25.0 };

    const sizes = [_]std.posix.winsize{
        .{ .col = 200, .row = 47, .xpixel = 0, .ypixel = 0 }, // three-up, double-size digits
        .{ .col = 132, .row = 36, .xpixel = 0, .ypixel = 0 }, // three-up
        .{ .col = 80, .row = 24, .xpixel = 0, .ypixel = 0 }, // paired columns, exact fit
        .{ .col = 60, .row = 22, .xpixel = 0, .ypixel = 0 }, // stacked columns
        .{ .col = 40, .row = 10, .xpixel = 0, .ypixel = 0 }, // too small
    };

    for (sizes) |ws| {
        const view = tui.Viewport.fromWinsize(ws, theme.limits);
        for ([_]struct { engine: engine_mod.Engine, compare: ?engine_mod.Engine }{
            .{ .engine = running_engine, .compare = compare },
            .{ .engine = idle_engine, .compare = compare },
            .{ .engine = idle_engine, .compare = null },
            .{ .engine = fresh_engine, .compare = null },
            .{ .engine = crashed_engine, .compare = null },
            .{ .engine = killed_engine, .compare = null },
        }) |case| {
            var ui = UiState{};
            try draw(.{
                .frame = &frame,
                .tok_lane = &tok_lane,
                .prime_lane = &prime_lane,
                .engine = case.engine,
                .compare = case.compare,
                .hello = &hello,
                .hardware_info = null,
                .peers = &.{},
            }, &ui, view, out);
        }

        // With one peer that has finished a run and one with telemetry only.
        var ui = UiState{};
        try draw(.{
            .frame = &frame,
            .tok_lane = &tok_lane,
            .prime_lane = &prime_lane,
            .engine = running_engine,
            .compare = compare,
            .hello = &hello,
            .hardware_info = null,
            .peers = &golden_peers,
        }, &ui, view, out);

        // With the OUTPUT panel open: over text long enough to wrap and be cut
        // to its tail, and over a run that has produced nothing yet.
        for ([_]output_panel.Panel{
            .{
                .text = "A bonsai is not a small tree; it is a full tree held at a scale " ++
                    "where every decision about a branch becomes visible.\nThe wire carries " ++
                    "this as chunks, and the panel shows the tail.",
                .truncated = true,
                .complete = true,
                .gap = false,
                .running = false,
            },
            .{ .text = "", .truncated = false, .complete = false, .gap = false, .running = true },
        }) |panel| {
            var out_ui = UiState{ .show_output = true };
            try draw(.{
                .frame = &frame,
                .tok_lane = &tok_lane,
                .prime_lane = &prime_lane,
                .engine = running_engine,
                .compare = compare,
                .hello = &hello,
                .hardware_info = null,
                .peers = &golden_peers,
                .output = panel,
            }, &out_ui, view, out);
        }

        // The same devices as a race.
        var race_ui = UiState{};
        try draw(.{
            .frame = &frame,
            .tok_lane = &tok_lane,
            .prime_lane = &prime_lane,
            .engine = running_engine,
            .compare = compare,
            .hello = &hello,
            .hardware_info = null,
            .peers = &golden_peers,
            .multi = .race,
        }, &race_ui, view, out);
    }
}

/// Two peers with fixed contents, for the golden.
const golden_peers = blk: {
    @setEvalBranchQuota(20_000);
    var engine_peer = Peer{ .label = "Mac mini", .endpoint = "tcp:7780" };
    engine_peer.sock_opt = 0;
    engine_peer.have_frame = true;
    engine_peer.have_hello = true;
    var engine_hello = proto.Hello{};
    fillName(&engine_hello.soc_name, "M4");
    fillName(&engine_hello.model_name, "Sample-8B-Q4_0");
    @memcpy(&engine_peer.hello_buf, std.mem.asBytes(&engine_hello));
    engine_peer.current = proto.sentinelFrame(12 * std.time.ns_per_s);
    engine_peer.have_engine_report = true;
    engine_peer.engine_progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .token_index = 320,
        .tokens_total = 320,
        .decode_tok_s = 57.30,
        .elapsed_ns = 5_584_642_233,
    };
    for (0..40) |i| engine_peer.tok_series.push(50.0 + @as(f32, @floatFromInt(i % 9)));
    // For the race column's lower lane.
    for (0..40) |i| engine_peer.prime_series.push(@as(f32, @floatFromInt((i * 11) % 100)));

    var telemetry_peer = Peer{ .label = "pi-5", .endpoint = "tcp:7781" };
    telemetry_peer.sock_opt = 0;
    telemetry_peer.have_frame = true;
    telemetry_peer.have_hello = true;
    var telemetry_hello = proto.Hello{};
    fillName(&telemetry_hello.soc_name, "BCM2712");
    @memcpy(&telemetry_peer.hello_buf, std.mem.asBytes(&telemetry_hello));
    telemetry_peer.current = proto.sentinelFrame(12 * std.time.ns_per_s);
    telemetry_peer.current.cpu_util_pct[0] = 37;
    telemetry_peer.current.sys_used_mb = 2048;
    telemetry_peer.current.sys_total_mb = 8192;
    for (0..40) |i| telemetry_peer.prime_series.push(@as(f32, @floatFromInt((i * 7) % 100)));

    break :blk [_]Peer{ engine_peer, telemetry_peer };
};

fn fillName(dst: []u8, s: []const u8) void {
    @memset(dst, 0);
    @memcpy(dst[0..s.len], s);
}

test "probe-supplied text cannot inject terminal commands" {
    // A probe chooses every string in its Hello, and an engine the line of its
    // stderr that is flashed. None may reach the terminal as a command.
    var hello = proto.Hello{};
    fillName(&hello.device_name, "Pixel\x1b[2J");
    fillName(&hello.soc_name, "\x1b]0;pwned\x07");

    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 9.5, .model = "M\x1b[31mQ4" };
    engine.progress = .{ .have_report = true, .phase = 1, .decode_tok_s = 9.5 };

    const frame = proto.sentinelFrame(1);
    const series = Series{};
    var ui = UiState{};
    ui.flash("engine: \x1b[2Jboom");

    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(.{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = engine,
        .compare = .{ .name = "llama\x1b[7m", .tok_s = 20 },
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{},
    }, &ui, tui.Viewport.fromWinsize(
        .{ .col = 132, .row = 36, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    ), &out);
    const text = out.buffered();

    // The dashboard writes neither of these itself.
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b]") == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Pixel?[2J") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "M?[31mQ4") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "engine: ?[2Jboom") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "llama?[7m") != null);
}

test "short accepted viewports never draw past the terminal" {
    var hello = proto.Hello{};
    fillName(&hello.device_name, "Pixel");

    const frame = proto.sentinelFrame(1);
    const series = Series{};
    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 12.34 };
    engine.progress = .{ .have_report = true, .phase = 1 };
    const compare = engine_mod.Engine{ .name = "llama.cpp", .tok_s = 25 };

    const cases = [_]struct {
        cols: u16,
        rows: u16,
        peers: []const Peer,
        min_required_rows: usize,
    }{
        // The least height is the same with a run in progress and without.
        .{ .cols = 60, .rows = 22, .peers = &.{}, .min_required_rows = 27 },
        // A peer's band and the section's heading take three rows each.
        .{
            .cols = 80,
            .rows = 24,
            .peers = &.{Peer{ .label = "pixel", .endpoint = "tcp:7779" }},
            .min_required_rows = 30,
        },
    };

    for (cases) |case| {
        var ui = UiState{};
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try draw(.{
            .frame = &frame,
            .tok_lane = &series,
            .prime_lane = &series,
            .engine = engine,
            .compare = compare,
            .hello = &hello,
            .hardware_info = null,
            .peers = case.peers,
        }, &ui, tui.Viewport.fromWinsize(
            .{ .col = case.cols, .row = case.rows, .xpixel = 0, .ypixel = 0 },
            theme.limits,
        ), &out);

        const rendered = out.buffered();
        try std.testing.expect(renderedRowCount(rendered) <= case.rows);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "terminal too small") != null);

        var need_buf: [16]u8 = undefined;
        const need = try std.fmt.bufPrint(&need_buf, "×{d})", .{case.min_required_rows});
        try std.testing.expect(std.mem.indexOf(u8, rendered, need) != null);
    }
}

test "tall viewport stays within the fixed frame buffer" {
    var hello = proto.Hello{};
    fillName(&hello.device_name, "Pixel");

    const frame = proto.sentinelFrame(1);
    var tok = Series{ .floor = peer_mod.tok_floor };
    var tok_lane = Series{};
    var prime_lane = Series{};
    for (0..120) |i| {
        tok.push(5 + @as(f32, @floatFromInt(i % 30)));
        tok_lane.push(5 + @as(f32, @floatFromInt(i % 30)));
        prime_lane.push(@as(f32, @floatFromInt(i % 100)));
    }

    var peers = [_]Peer{
        .{ .label = "pixel-1", .endpoint = "tcp:7771", .sock_opt = 0, .have_frame = true, .current = frame },
        .{ .label = "pixel-2", .endpoint = "tcp:7772", .sock_opt = 0, .have_frame = true, .current = frame },
        .{ .label = "pixel-3", .endpoint = "tcp:7773", .sock_opt = 0, .have_frame = true, .current = frame },
        .{ .label = "pixel-4", .endpoint = "tcp:7774", .sock_opt = 0, .have_frame = true, .current = frame },
    };
    for (&peers) |*peer| {
        for (0..120) |i| peer.prime_series.push(@as(f32, @floatFromInt(i % 100)));
    }

    var engine = engine_mod.Engine{ .name = "zzz", .tok_s = 12.34 };
    engine.progress = .{ .have_report = true, .phase = 1 };
    const compare = engine_mod.Engine{ .name = "llama.cpp", .tok_s = 25 };
    var ui = UiState{};
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(.{
        .frame = &frame,
        .tok_lane = &tok_lane,
        .prime_lane = &prime_lane,
        .engine = engine,
        .compare = compare,
        .hello = &hello,
        .hardware_info = null,
        .peers = &peers,
    }, &ui, tui.Viewport.fromWinsize(
        .{ .col = 200, .row = 250, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    ), &out);

    try std.testing.expect(out.buffered().len < frame_buf_size);
    try std.testing.expect(renderedRowCount(out.buffered()) <= 250);
}

test "telemetry and rates at the edges of their types draw a frame that fits" {
    // A probe's frames are read as they arrive, so any bit pattern of any
    // field can get here. None may stop the dashboard or widen a row.
    var hello: proto.Hello = .{};
    fillName(&hello.device_name, "phone");
    var mac: proto.Hello = .{ .platform = proto.platform_darwin };
    fillName(&mac.source, proto.source_darwin);
    var ios: proto.Hello = .{};
    fillName(&ios.source, "ios network");

    const max_u32 = std.math.maxInt(u32);
    const largest = std.math.floatMax(f32);
    const utils = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -1, 5e9, largest, -largest };
    for (utils, 0..) |util, i| {
        var frame = proto.sentinelFrame(std.math.maxInt(u64));
        frame.cpu_util_pct = @splat(util);
        frame.cpu_freq_mhz = @splat(max_u32);
        frame.proc_rss_mb = max_u32;
        frame.sys_used_mb = max_u32;
        frame.sys_total_mb = if (i % 2 == 0) 1 else max_u32;
        frame.skin_temp_mc = std.math.maxInt(i32);
        frame.soc_temp_mc = std.math.minInt(i32) + 1;
        frame.power_mw = max_u32 - 1;

        // The figures an engine report may carry; `Progress.update` has
        // already dropped a rate that is not one.
        var engine: engine_mod.Engine = .{ .name = "zzz", .tok_s = largest };
        engine.progress.update(.{
            .phase = engine_mod.phase_done,
            .ts_ns = std.math.maxInt(u64),
            .token_index = max_u32,
            .tokens_total = max_u32,
            .decode_tok_s = largest,
            .prefill_tok_s = largest,
        });
        var idle: Peer = .{ .label = "a", .endpoint = "tcp:7780", .sock_opt = 0 };
        _ = idle.applyFrame(.{ .telemetry = frame });
        var done = idle;
        _ = done.applyFrame(.{ .engine_report = .{
            .phase = engine_mod.phase_done,
            .ts_ns = std.math.maxInt(u64),
            .token_index = max_u32,
            .tokens_total = max_u32,
            .decode_tok_s = largest,
            .prefill_tok_s = largest,
        } });
        const peers = [_]Peer{ idle, done };
        var lane: Series = .{};
        lane.push(util);
        lane.push(largest);

        for ([_]*const proto.Hello{ &hello, &mac, &ios }) |from| {
            for ([_]cli.Multi{ .bands, .race }) |multi| {
                for ([_]u16{ 60, 80, 132, 200 }) |cols| {
                    var ui: UiState = .{};
                    var buf: [frame_buf_size]u8 = undefined;
                    var out: std.Io.Writer = .fixed(&buf);
                    const view = tui.Viewport.fromWinsize(.{ .col = cols, .row = 60, .xpixel = 0, .ypixel = 0 }, theme.limits);
                    try draw(.{
                        .frame = &frame,
                        .tok_lane = &lane,
                        .prime_lane = &lane,
                        .engine = engine,
                        .compare = .{ .name = "b", .tok_s = std.math.floatTrueMin(f32) },
                        .hello = from,
                        .hardware_info = null,
                        .peers = &peers,
                        .multi = multi,
                    }, &ui, view, &out);
                    try expectFits(out.buffered(), cols, 60, view.content_w, "extreme telemetry");
                    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "inf") == null);
                }
            }
        }
    }
}

fn renderedRowCount(rendered: []const u8) usize {
    return std.mem.count(u8, rendered, "\n") + 1;
}

/// Whether a frame only says that its terminal is too small.
fn isTooSmall(rendered: []const u8) bool {
    return std.mem.indexOf(u8, rendered, "too small") != null or std.mem.indexOf(u8, rendered, "need ≥") != null;
}

/// Assert a frame stays inside the viewport it was drawn for. A row wider than
/// the terminal wraps, and a frame taller than it scrolls the header away,
/// which a redraw from `[H` never brings back.
fn expectFits(rendered: []const u8, cols: u16, rows: u16, content_w: usize, label: []const u8) !void {
    // Rows end at the content's edge, which leaves the gutter free. Only the
    // too-small message may use the whole width of the terminal.
    const budget: usize = if (isTooSmall(rendered)) cols else @min(cols, theme.margin + content_w);

    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, rendered, '\n');
    while (it.next()) |line| {
        line_count += 1;
        const w = tui.cell.width(line);
        if (w > budget) {
            std.debug.print(
                "{s}: row {d} is {d} cells wide against a budget of {d} ({d}-column terminal)\n",
                .{ label, line_count, w, budget, cols },
            );
            return error.RowOverflowsViewport;
        }
    }
    if (line_count > rows) {
        std.debug.print(
            "{s}: frame is {d} rows tall in a {d}-row terminal\n",
            .{ label, line_count, rows },
        );
        return error.FrameOverflowsViewport;
    }
}

// Widths and heights straddle every threshold the layout switches
// on: the too-small floors, the stats column tiers (64, 100), the
// vertical rhythm cutoff (28), and the double-size digit gates
// (192 wide, 30 tall).
const sweep_widths = [_]u16{ 20, 40, 55, 56, 57, 63, 64, 65, 79, 80, 99, 100, 101, 131, 132, 160, 191, 192, 199, 200, 201, 240 };
const sweep_heights = [_]u16{ 6, 10, 19, 20, 21, 22, 23, 24, 25, 27, 28, 29, 30, 31, 36, 47, 60, 120 };
const sweep_viewports = sweep_widths.len * sweep_heights.len;
/// Content cases per viewport, all drawn by an exhaustive sweep.
const sweep_cases = 1920;
/// A sampled sweep draws every `sweep_stride`-th of them.
const sweep_stride = 32;

test "no viewport renders a frame that overflows it" {
    // By default every viewport is visited but draws only every
    // `sweep_stride`-th content case, rotated per viewport so each case
    // still meets many viewports. `zig build ci` and `-Dexhaustive` draw
    // all of them, ~760k frames. Frames are independent, so viewports are
    // shared out over threads; the cases drawn do not depend on how many.
    const exhaustive = @import("test_options").exhaustive;
    var sweep: ViewportSweep = .{ .exhaustive = exhaustive };
    var threads: [8]std.Thread = undefined;
    const wanted = @min(threads.len, std.Thread.getCpuCount() catch 1);
    var started: usize = 0;
    // This thread sweeps too, so a failed spawn costs time, not coverage.
    while (started + 1 < wanted) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, ViewportSweep.run, .{&sweep}) catch break;
    }
    sweep.run();
    for (threads[0..started]) |thread| thread.join();

    if (sweep.failed.load(.acquire)) return error.FrameOverflowsViewport;
    const per_viewport: usize = if (exhaustive) sweep_cases else sweep_cases / sweep_stride;
    try std.testing.expectEqual(sweep_viewports * per_viewport, sweep.drawn.load(.acquire));
}

const ViewportSweep = struct {
    exhaustive: bool,
    next: std.atomic.Value(usize) = .init(0),
    drawn: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ViewportSweep) void {
        while (!self.failed.load(.acquire)) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= sweep_viewports) return;
            const drawn = sweepViewport(index, self.exhaustive) catch |err| {
                std.debug.print("viewport sweep: {s}\n", .{@errorName(err)});
                self.failed.store(true, .release);
                return;
            };
            _ = self.drawn.fetchAdd(drawn, .acq_rel);
        }
    }
};

/// Draw one viewport's content cases and check that each fits. Returns how
/// many were drawn.
fn sweepViewport(viewport: usize, exhaustive: bool) !usize {
    const cols = sweep_widths[viewport / sweep_heights.len];
    const rows = sweep_heights[viewport % sweep_heights.len];

    // Wide glyphs in the title bar: a phone can be named in Chinese.
    var hello = proto.Hello{};
    fillName(&hello.device_name, "小米手机");
    fillName(&hello.soc_name, "SOC001");

    const frame = proto.sentinelFrame(12 * std.time.ns_per_s);
    var tok = Series{ .floor = peer_mod.tok_floor };
    var tok_lane = Series{};
    var prime_lane = Series{};
    for (0..120) |i| {
        tok.push(6.0 + @as(f32, @floatFromInt(i % 13)) * 0.9);
        // Half the decode lane empty, as while it is still filling.
        tok_lane.push(if (i < 60) 0 else 6.0 + @as(f32, @floatFromInt(i % 13)) * 0.9);
        prime_lane.push(@as(f32, @floatFromInt((i * 17) % 100)));
    }

    // One peer with an engine's report and one with real telemetry, which make
    // the widest bands.
    var busy_frame = frame;
    busy_frame.cpu_util_pct[0] = 37;
    busy_frame.sys_used_mb = 2048;
    busy_frame.sys_total_mb = 8192;

    var all_peers = [_]Peer{
        .{
            .label = "pixel-1",
            .endpoint = "tcp:7771",
            .sock_opt = 0,
            .have_frame = true,
            .current = busy_frame,
            .have_engine_report = true,
            .engine_progress = .{
                .have_report = true,
                .phase = engine_mod.phase_done,
                .token_index = 320,
                .tokens_total = 320,
                .decode_tok_s = 24.76,
                .elapsed_ns = 12_923_020_000,
            },
        },
        .{ .label = "pixel-2", .endpoint = "tcp:7772", .sock_opt = 0, .have_frame = true, .current = busy_frame },
    };

    // One for every branch of `formatRate`, the clamp included.
    const rates = [_]f32{ 0, 9.87, 12.34, 123.4, 1234, 999_999 };
    // By turns, as the rates go: the name is what the user types.
    const compare_names = [_][]const u8{ "llama.cpp", "llama.cpp-b0000-a-build-of-forty-letters", "推理引擎推理引擎推理引擎推理引擎" };

    const flashes = [_]?[]const u8{
        null,
        "saved bench-20260728-004212.txt",
        "engine: failed to mmap model: /very/long/path/to/a/model/Sample-8B-Q4_0.gguf: FileNotFound",
        // Glyphs of two cells each, as in an engine's localised error.
        "engine: 模型文件找不到 — 请检查路径是否正确，然后重新运行基准测试",
    };

    var running = engine_mod.Engine{ .name = "zzz", .tok_s = 0, .model = "Sample-8B-Q4_0" };
    running.progress = .{
        .have_report = true,
        .phase = 1,
        .token_index = 30,
        .tokens_total = 60,
        .decode_tok_s = 12.34,
        .prefill_tok_s = 96.4,
    };

    // No plate and every placement of one, in both art formats. With them the
    // output panel: off, empty, and full with the gap warning.
    const long_text = "The bonsai is not a small tree; it is a full tree held at a scale " ++
        "where every decision about a branch becomes visible.\n" ++
        "第二段落は中国語と日本語の文字で構成されています。改行も含まれます。";
    const plate_cases = [_]struct {
        credit: ?credit_mod.Credit,
        at: cli.LogoAt,
        output: ?output_panel.Panel = null,
    }{
        .{ .credit = null, .at = .right, .output = .{
            .text = "",
            .truncated = false,
            .complete = false,
            .gap = false,
            .running = false,
        } },
        .{
            .credit = .{
                .mark = test_marks.mask,
                .model = "Neutrino-0.6B",
                .detail = "Example · Q4_K_M",
            },
            .at = .right,
        },
        .{
            .credit = .{
                .mark = test_marks.bitmap,
                .model = "Sample-8B-Q4_0",
                .detail = "Example · Q4_0",
            },
            .at = .left,
        },
        // A wide plate beside a full-width chart, for the hero's row buffer.
        .{ .credit = .{
            .mark = test_marks.wide_bitmap,
            .model = "zzz",
            .detail = "synthetic wide plate",
        }, .at = .right, .output = .{
            .text = long_text,
            .truncated = true,
            .complete = false,
            .gap = true,
            .running = true,
        } },
        .{
            .credit = .{
                .mark = test_marks.mask,
                // A name long enough to need the plate's own clamp.
                .model = "a-model-name-far-longer-than-any-plate-should-carry",
                .detail = "模型文件找不到 — 请检查路径",
            },
            .at = .top,
        },
    };

    var buf: [frame_buf_size]u8 = undefined;
    var label_buf: [160]u8 = undefined;
    var case_index: usize = 0;
    var drawn: usize = 0;

    const view = tui.Viewport.fromWinsize(
        .{ .col = cols, .row = rows, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    for ([_]usize{ 0, all_peers.len }) |peer_count| {
        for ([_]bool{ true, false }) |is_running| {
            for ([_]bool{ true, false }) |with_compare| {
                for (rates, 0..) |rate, rate_index| for (flashes) |flash| {
                    const compare: engine_mod.Engine = .{ .name = compare_names[rate_index % compare_names.len], .tok_s = 25.0 };
                    var engine = running;
                    engine.tok_s = rate;
                    if (!is_running) engine.progress.phase = engine_mod.phase_done;

                    var ui = UiState{};
                    if (flash) |text| ui.flash(text);
                    for (plate_cases) |plate| for ([_]cli.Multi{ .bands, .race }) |multi| {
                        case_index += 1;
                        if (!exhaustive and (case_index + viewport + 1) % sweep_stride != 0) continue;
                        drawn += 1;
                        var out: std.Io.Writer = .fixed(&buf);
                        ui.show_output = plate.output != null;
                        try draw(.{
                            .frame = &frame,
                            .tok_lane = &tok_lane,
                            .prime_lane = &prime_lane,
                            .engine = engine,
                            .compare = if (with_compare) compare else null,
                            .hello = &hello,
                            .hardware_info = null,
                            .peers = all_peers[0..peer_count],
                            .credit = plate.credit,
                            .credit_at = plate.at,
                            .multi = multi,
                            .output = plate.output,
                        }, &ui, view, &out);

                        const label = std.fmt.bufPrint(
                            &label_buf,
                            "{d}x{d} peers={d} running={} compare={} rate={d} flash={} plate={s} multi={s}",
                            .{ cols, rows, peer_count, is_running, with_compare, rate, flash != null, @tagName(plate.at), @tagName(multi) },
                        ) catch "case";
                        try expectFits(out.buffered(), cols, rows, view.content_w, label);
                        if (with_compare and multi == .bands and !isTooSmall(out.buffered())) {
                            errdefer std.debug.print("{s}: no rate to compare with\n", .{label});
                            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), " 25.00 tok/s") != null);
                        }
                    };
                };
            }
        }
    }
    std.debug.assert(case_index == sweep_cases);
    return drawn;
}

test "the rendered dashboard matches the golden frames" {
    var buf: [golden_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try goldenFrames(&out);
    try std.testing.expectEqualStrings(golden, out.buffered());
}

test "an above plate uses the slack over the number, not extra rows" {
    var hello = proto.Hello{};
    const frame = proto.sentinelFrame(0);
    var tok = Series{};
    var prime = Series{};
    const engine = engine_mod.Engine{ .name = "zzz", .tok_s = 0, .model = "Neutrino-0.6B" };

    const plate = credit_mod.Credit{
        .mark = test_marks.mask,
        .mark_sm = test_marks.small_mask,
        .model = "Neutrino-0.6B",
        .detail = "Example · Q4_K_M",
    };
    const view = tui.Viewport.fromWinsize(
        .{ .col = 160, .row = 44, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );

    var with_buf: [frame_buf_size]u8 = undefined;
    var without_buf: [frame_buf_size]u8 = undefined;
    var with: std.Io.Writer = .fixed(&with_buf);
    var without: std.Io.Writer = .fixed(&without_buf);

    const base = Snapshot{
        .frame = &frame,
        .tok_lane = &tok,
        .prime_lane = &prime,
        .engine = engine,
        .compare = null,
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{},
    };
    var ui_a = UiState{};
    var ui_b = UiState{};
    var snap = base;
    snap.credit = plate;
    snap.credit_at = .top;
    try draw(snap, &ui_a, view, &with);
    try draw(base, &ui_b, view, &without);

    try std.testing.expectEqual(
        std.mem.count(u8, without.buffered(), "\n"),
        std.mem.count(u8, with.buffered(), "\n"),
    );
    try std.testing.expect(std.mem.indexOf(u8, with.buffered(), "Example") != null);
}

test "the race header reports model agreement rather than asserting it" {
    var hello = proto.Hello{};
    fillName(&hello.model_name, "Neutrino-0.6B");

    var matching = Peer{ .label = "b", .endpoint = "tcp:2", .sock_opt = 0, .have_hello = true };
    var mh = proto.Hello{};
    fillName(&mh.model_name, "Neutrino-0.6B");
    @memcpy(&matching.hello_buf, std.mem.asBytes(&mh));

    var different = Peer{ .label = "c", .endpoint = "tcp:3", .sock_opt = 0, .have_hello = true };
    var dh = proto.Hello{};
    fillName(&dh.model_name, "Sample-8B-Q4_0");
    @memcpy(&different.hello_buf, std.mem.asBytes(&dh));

    // Not connected yet: it names no model, so it cannot disagree.
    const silent = Peer{ .label = "d", .endpoint = "tcp:4" };

    const frame = proto.sentinelFrame(1);
    const series = Series{};
    const base = Snapshot{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = .{ .name = "zzz", .tok_s = 0 },
        .compare = null,
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{},
    };

    var one = base;
    one.peers = &.{matching};
    try std.testing.expectEqual(title_bar.ModelAgreement.same, modelAgreement(one));

    // The model of the host's local runner counts, though its probe's Hello
    // does not name it.
    var host_hello = proto.Hello{};
    var host = one;
    host.hello = &host_hello;
    host.engine.model = "Neutrino-0.6B";
    try std.testing.expectEqual(title_bar.ModelAgreement.same, modelAgreement(host));

    var mixed = base;
    mixed.peers = &.{ matching, different };
    try std.testing.expectEqual(title_bar.ModelAgreement.differ, modelAgreement(mixed));

    var alone = base;
    alone.peers = &.{silent};
    try std.testing.expectEqual(title_bar.ModelAgreement.unknown, modelAgreement(alone));

    var buf: [frame_buf_size]u8 = undefined;
    const view = tui.Viewport.fromWinsize(
        .{ .col = 160, .row = 40, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    for ([_]struct { snap: Snapshot, want: []const u8, absent: []const u8 }{
        .{ .snap = one, .want = "same model", .absent = "models differ" },
        .{ .snap = mixed, .want = "models differ", .absent = "same model" },
    }) |case| {
        var ui = UiState{};
        var out: std.Io.Writer = .fixed(&buf);
        var snap = case.snap;
        snap.multi = .race;
        try draw(snap, &ui, view, &out);
        const text = out.buffered();
        try std.testing.expect(std.mem.indexOf(u8, text, case.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, case.absent) == null);
        // Nothing on the wire says what a device was prompted with.
        try std.testing.expect(std.mem.indexOf(u8, text, "same prompt") == null);
    }
}

test "the race footer shows a flash, like every other footer" {
    var hello = proto.Hello{};
    const frame = proto.sentinelFrame(1);
    const series = Series{};
    var ui = UiState{};
    ui.flash("saved bench-20260730-101500.txt");

    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try draw(.{
        .frame = &frame,
        .tok_lane = &series,
        .prime_lane = &series,
        .engine = .{ .name = "zzz", .tok_s = 0 },
        .compare = null,
        .hello = &hello,
        .hardware_info = null,
        .peers = &.{},
        .multi = .race,
    }, &ui, tui.Viewport.fromWinsize(
        .{ .col = 160, .row = 40, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    ), &out);

    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "saved bench-") != null);
}

test "a lost probe is said on the frame of any terminal, whatever the names" {
    var hello: proto.Hello = .{};
    fillName(&hello.device_name, "Pixel 8 Pro");
    fillName(&hello.soc_name, "Tensor G3");
    const frame = proto.sentinelFrame(1);
    const series: Series = .{};
    var buf: [frame_buf_size]u8 = undefined;
    for ([_]u16{ 56, 80, 90, 132 }) |cols| {
        var ui: UiState = .{};
        ui.setStatus("probe disconnected — reconnecting...");
        var out: std.Io.Writer = .fixed(&buf);
        const view = tui.Viewport.fromWinsize(.{ .col = cols, .row = 30, .xpixel = 0, .ypixel = 0 }, theme.limits);
        try draw(.{
            .frame = &frame,
            .tok_lane = &series,
            .prime_lane = &series,
            .engine = .{ .name = "zzz", .tok_s = 0, .model = "DeepSeek-R1-Distill-Qwen-1.5B" },
            .compare = null,
            .hello = &hello,
            .hardware_info = null,
            .peers = &.{},
        }, &ui, view, &out);
        try expectFits(out.buffered(), cols, 30, view.content_w, "a lost probe");
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "○ reconnecting") != null);
    }
}

test "a message is read whole at any width, and a lost probe leaves the keys" {
    const prompt = "comparison still running — press r again to abandon it";
    var buf: [frame_buf_size]u8 = undefined;
    for ([_]bool{ false, true }) |race_view| {
        for (theme.limits.min_cols - 1 - 2 * theme.margin..theme.limits.max_cols - 2 * theme.margin + 1) |content_w| {
            var ui: UiState = .{};
            ui.flash(prompt);
            for ([_]bool{ false, true }) |lost| {
                if (lost) ui.setStatus("probe disconnected — reconnecting...");
                var out: std.Io.Writer = .fixed(&buf);
                var canvas = tui.Canvas.init(&out, theme.margin, theme.canvas_style);
                if (race_view) try renderRaceFooter(&canvas, &ui, content_w, false, false) else try renderFooter(&canvas, &ui, content_w, false);
                const footer = out.buffered();
                errdefer std.debug.print("{d} cells: {s}\n", .{ content_w, footer });
                try std.testing.expect(tui.cell.width(footer) <= theme.margin + content_w);
                const keys = std.mem.indexOf(u8, footer, "[r]") != null;
                if (lost) {
                    try std.testing.expect(keys);
                    try std.testing.expect(std.mem.indexOf(u8, footer, "press r again") == null);
                } else {
                    // Beside the keys only when all of it fits there.
                    try std.testing.expectEqual(keys, std.mem.indexOf(u8, footer, "« " ++ prompt ++ " »") != null);
                    try std.testing.expect(std.mem.indexOf(u8, footer, tui.cell.truncate(prompt, content_w)) != null);
                    try std.testing.expect(std.mem.indexOf(u8, footer, "press r again") != null);
                }
            }
        }
    }

    const hello: proto.Hello = .{};
    const frame = proto.sentinelFrame(1);
    const series: Series = .{};
    for ([_]cli.Multi{ .bands, .race }) |multi| {
        for ([_]u16{ 56, 78, 80, 100 }) |cols| {
            var ui: UiState = .{};
            ui.flash(prompt);
            var out: std.Io.Writer = .fixed(&buf);
            const view = tui.Viewport.fromWinsize(.{ .col = cols, .row = 40, .xpixel = 0, .ypixel = 0 }, theme.limits);
            try draw(.{
                .frame = &frame,
                .tok_lane = &series,
                .prime_lane = &series,
                .engine = .{ .name = "zzz", .tok_s = 0 },
                .compare = null,
                .hello = &hello,
                .hardware_info = null,
                .peers = &.{},
                .multi = multi,
            }, &ui, view, &out);
            try expectFits(out.buffered(), cols, 40, view.content_w, "a message in the footer");
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "press r again") != null);
        }
    }
}

test "a dashboard without a model leads with model selection in both layouts" {
    const hello = proto.Hello{};
    const frame = proto.sentinelFrame(0);
    const series = Series{};
    var buf: [frame_buf_size]u8 = undefined;
    for ([_]cli.Multi{ .bands, .race }) |multi| {
        for ([_]bool{ true, false }) |needs_model| {
            for ([_]u16{ 56, 100, 160 }) |cols| {
                var ui = UiState{};
                var out: std.Io.Writer = .fixed(&buf);
                const view = tui.Viewport.fromWinsize(
                    .{ .col = cols, .row = 32, .xpixel = 0, .ypixel = 0 },
                    theme.limits,
                );
                try draw(.{
                    .frame = &frame,
                    .tok_lane = &series,
                    .prime_lane = &series,
                    .engine = .{ .name = "zzz", .tok_s = 0 },
                    .compare = null,
                    .hello = &hello,
                    .hardware_info = null,
                    .peers = &.{},
                    .multi = multi,
                    .needs_model = needs_model,
                }, &ui, view, &out);
                const rendered = out.buffered();
                // The footer is the frame's last row, hence `last`.
                const run_key = std.mem.lastIndexOf(u8, rendered, theme.accent ++ "[r]").?;
                try std.testing.expect(std.mem.indexOf(u8, rendered, theme.disabled ++ "[r]") == null);
                if (needs_model) {
                    const model_key = std.mem.lastIndexOf(u8, rendered, theme.accent ++ "[m]").?;
                    try std.testing.expect(model_key < run_key);
                    try std.testing.expect(std.mem.indexOf(u8, rendered, "run benchmark") == null);
                    if (multi == .bands) {
                        try std.testing.expect(std.mem.indexOf(u8, rendered, "NO MODEL SELECTED") != null);
                        try std.testing.expect(std.mem.indexOf(u8, rendered, "choose a model") != null);
                    }
                }
                try expectFits(rendered, cols, 32, view.content_w, "model selection guidance");
            }
        }
    }
}
