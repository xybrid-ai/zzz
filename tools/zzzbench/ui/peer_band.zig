//! One band per peer device: an accent bar, its index and name, its rate, and
//! the tokens and seconds the rate is derived from, with the hardware and
//! model on a second line. Like the hero it shows no peak
//! (`hero.writeRunStats`).

const std = @import("std");
const proto = @import("proto");
const tui = @import("tuiz");

const engine_mod = @import("../engine.zig");
const Peer = @import("../peer.zig").Peer;
const run_policy = @import("../run_policy.zig");
const stats = @import("stats.zig");
const theme = @import("theme.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");

/// Rows one band occupies: two of content and the gap that separates
/// it from the next.
const rows_per_peer: usize = 3;

/// Rows the section spends once, whatever the peer count: a blank, the
/// heading, and a blank.
const heading_rows: usize = 3;

/// Left rule of a band, in the peer accent.
const bar = "▌";

/// Cells from the gutter to the device name: the bar, the index, and the
/// spaces around them. The second line starts there too.
const name_col: usize = 8;

/// Cells given to the name before the rate starts, so rates line up
/// down the column whatever the devices are called. Squeezed on a
/// narrow terminal — see `writeTopRow`.
const name_w: usize = 18;
/// Shortest the name column is allowed to squeeze to before the row
/// starts dropping whole segments instead.
const name_w_min: usize = 8;

/// Cells the rate and its unit take: `999.99 avg`.
const rate_w: usize = 10;
/// Narrowest sparkline worth drawing in a band.
const spark_min: usize = 8;
/// Blank cells between the segments of the row.
const seg_gap: usize = 3;

/// Rows the whole peer section occupies, heading included.
pub fn rowCount(peers: usize) usize {
    return if (peers == 0) 0 else heading_rows + peers * rows_per_peer;
}

/// A blank, `P E E R S`, then another blank. Drawn once above the
/// bands.
pub fn renderHeading(canvas: *tui.Canvas) !void {
    try canvas.blank();
    try canvas.rowPrint("{s} {s}P E E R S{s}", .{ theme.margin_pad, theme.label, theme.reset });
    try canvas.blank();
}

/// `index` numbers the device within the window. The primary is 1, so the
/// first peer is 2.
pub fn render(
    canvas: *tui.Canvas,
    p: *const Peer,
    index: usize,
    policy: ?run_policy.Shown,
    content_w: usize,
) !void {
    try writeTopRow(canvas, p, index, content_w);
    try writeSubRow(canvas, p, policy, content_w);
    try canvas.blank();
}

/// The band's top row. The canvas does not clip, and a row wider than the
/// terminal wraps and pushes everything below it down, so each segment is
/// measured before it is written. At `theme.limits.min_cols`, where the
/// content is 52 cells, not all fit: the sparkline goes first, then the tokens
/// and seconds, then the status chip, and last the name is shortened.
fn writeTopRow(canvas: *tui.Canvas, p: *const Peer, index: usize, content_w: usize) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    const budget = theme.margin + content_w;

    const fixed = name_col + rate_w + seg_gap;
    const name_room = std.math.clamp(
        content_w -| fixed,
        name_w_min,
        name_w,
    );

    try writeBar(&lw, p);
    try lw.print(" {s}[{d}]{s}  ", .{ theme.faint, index, theme.reset });
    try lw.writeAll(theme.text);
    var name_buf: [4 * name_w]u8 = undefined;
    try lw.writeAll(tty.fitted(&name_buf, displayName(p), name_room -| 1));
    try lw.writeAll(theme.reset);

    // First, because the last frame's numbers are still there.
    if (p.sock_opt == null) return finish(canvas, &lw, budget, "disconnected — retrying...");
    if (!p.have_frame) return finish(canvas, &lw, budget, "connecting...");

    try tui.cell.padTo(&lw, theme.margin + name_col + name_room);
    if (p.have_engine_report) try writeRate(&lw, p) else try writeTelemetry(&lw, p);

    var chip_buf: [96]u8 = undefined;
    var chip: std.Io.Writer = .fixed(&chip_buf);
    try writeStatus(&chip, p);
    const chip_w = tui.cell.width(chip.buffered());
    if (p.have_engine_report) {
        try writeDerivation(&lw, p.engine_progress, room(&lw, budget -| chip_w));
    } else {
        try writeRam(&lw, &p.current, room(&lw, budget -| chip_w));
    }
    try writeSparkline(&lw, p, room(&lw, budget -| chip_w));

    if (room(&lw, budget) >= chip_w) {
        try tui.cell.padTo(&lw, budget - chip_w);
        try lw.writeAll(chip.buffered());
    }
    try canvas.row(clip(lw.buffered(), budget));
}

/// Cells left before `lw` reaches `budget`.
fn room(lw: anytype, budget: usize) usize {
    const used = tui.cell.width(lw.buffered());
    return budget -| used;
}

/// `line` cut to `budget` cells. `truncate` keeps its escapes whole.
fn clip(line: []const u8, budget: usize) []const u8 {
    return tui.cell.truncate(line, budget);
}

/// The sparkline, in `avail` cells with a gap at both ends, or nothing if they
/// are too few. The status chip follows them.
fn writeSparkline(lw: anytype, p: *const Peer, avail: usize) !void {
    if (avail <= 2 * seg_gap) return;
    const w = avail - 2 * seg_gap;
    if (w < spark_min) return;
    try tui.padWidth(lw, seg_gap);
    try lw.writeAll(if (p.have_engine_report) theme.accent_dark else theme.axis);
    if (p.have_engine_report) {
        try p.tok_series.sparkline(lw, w);
    } else {
        try p.prime_series.sparkline(lw, w);
    }
    try lw.writeAll(theme.reset);
}

/// `SoC · model · t8 · 128/60`, indented under the name.
fn writeSubRow(canvas: *tui.Canvas, p: *const Peer, policy: ?run_policy.Shown, content_w: usize) !void {
    var line_buf: [tui.scratch_len]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&line_buf);
    try writeBar(&lw, p);
    try tui.cell.padTo(&lw, theme.margin + name_col);
    try lw.writeAll(theme.label);

    var wrote = false;
    if (p.have_hello) {
        const soc = proto.Hello.nameSlice(&p.helloPtr().soc_name);
        const model = proto.Hello.nameSlice(&p.helloPtr().model_name);
        if (soc.len > 0) {
            try tui.sanitize.write(&lw, soc);
            wrote = true;
        }
        if (model.len > 0) {
            if (wrote) try lw.writeAll(" · ");
            try tui.sanitize.write(&lw, model);
            wrote = true;
        }
    }
    // No Hello yet, so only the endpoint is known.
    var endpoint_buf: [512]u8 = undefined;
    if (!wrote) try lw.writeAll(tty.fitted(&endpoint_buf, p.endpoint, content_w));
    try lw.writeAll(theme.reset);

    // Appended only when it fits whole: `t8 · 128/60` cut to `t8 · 12` would
    // show a count that was never set. The buffer also holds the colours,
    // about 19 bytes each.
    var policy_buf: [160]u8 = undefined;
    var pw: std.Io.Writer = .fixed(&policy_buf);
    if (policy) |in_force| {
        try pw.print(" {s}· ", .{theme.faint});
        try run_policy.writeSummary(&pw, in_force);
        try pw.writeAll(theme.reset);
    }
    const policy_text = pw.buffered();
    const budget = theme.margin + content_w;
    if (policy_text.len > 0 and
        tui.cell.width(lw.buffered()) + tui.cell.width(policy_text) <= budget)
    {
        try lw.writeAll(policy_text);
    }
    try canvas.row(clip(lw.buffered(), theme.margin + content_w));
}

/// The band's left rule, lit only while the peer is actually reporting.
fn writeBar(lw: anytype, p: *const Peer) !void {
    const live = p.sock_opt != null and p.have_frame;
    try lw.print("{s} {s}{s}{s}", .{
        theme.margin_pad,
        if (live) theme.accent_dark else theme.rule,
        bar,
        theme.reset,
    });
}

/// `24.76 avg`, the run's average so far, or a dash. What a failed run got to
/// is no result.
fn writeRate(lw: anytype, p: *const Peer) !void {
    const progress = p.engine_progress;
    const rate = if (engine_mod.validTokS(progress.decode_tok_s))
        progress.decode_tok_s
    else
        p.last_tok_s;

    if (progress.state() != .failed and engine_mod.validTokS(rate)) {
        try lw.print("{s}{s}{d: >6.2}{s} {s}avg{s}", .{
            theme.bold, theme.text, rate, theme.reset, theme.label, theme.reset,
        });
    } else {
        try lw.print("{s}{s: >6}{s}    ", .{ theme.faint, "—", theme.reset });
    }
}

/// The tokens produced so far and the seconds they took, written only if
/// `avail` cells can hold them whole: a token count can reach seven figures.
fn writeDerivation(lw: anytype, progress: engine_mod.Progress, avail: usize) !void {
    if (progress.token_index == 0 and progress.elapsed_ns == 0) return;

    var buf: [48]u8 = undefined;
    var dw: std.Io.Writer = .fixed(&buf);
    dw.print("{d} tok", .{progress.token_index}) catch return;
    if (progress.elapsed_ns > 0) {
        const secs = @as(f64, @floatFromInt(progress.elapsed_ns)) / std.time.ns_per_s;
        dw.print(" · {d:.2} s", .{secs}) catch return;
    }

    const text = dw.buffered();
    if (tui.cell.width(text) + seg_gap > avail) return;
    try tui.padWidth(lw, seg_gap);
    try lw.print("{s}{s}{s}", .{ theme.label, text, theme.reset });
}

/// What a peer without an engine shows in place of a rate.
fn writeTelemetry(lw: anytype, p: *const Peer) !void {
    const frame = &p.current;
    const ios_probe = p.have_hello and wire.isIosProbe(p.helloPtr());
    const util = if (ios_probe) null else stats.displayPct(frame.cpu_util_pct[0]);
    if (util) |pct| {
        // A Mac sends its performance cores' average there, not a core.
        const label: []const u8 = if (p.have_hello and wire.isSampledMac(p.helloPtr())) "P-core" else "prime";
        try lw.print("{s}{d: >5.0}%{s} {s}{s}{s}", .{
            theme.mid, pct, theme.reset, theme.label, label, theme.reset,
        });
    } else {
        try lw.print("{s}     —{s}", .{ theme.faint, theme.reset });
    }
}

/// `RAM 2.0/8G`, written only if `avail` holds it whole: cut, a number reads
/// as another number.
fn writeRam(lw: anytype, frame: *const proto.TelemetryFrame, avail: usize) !void {
    if (frame.sys_total_mb == 0) return;

    var buf: [32]u8 = undefined;
    var rw: std.Io.Writer = .fixed(&buf);
    rw.print("RAM {d:.1}/{d:.0}G", .{
        @as(f64, @floatFromInt(frame.sys_used_mb)) / 1024.0,
        @as(f64, @floatFromInt(frame.sys_total_mb)) / 1024.0,
    }) catch return;

    const text = rw.buffered();
    if (tui.cell.width(text) + seg_gap > avail) return;
    try tui.padWidth(lw, seg_gap);
    try lw.print("{s}{s}{s}", .{ theme.label, text, theme.reset });
}

fn writeStatus(lw: anytype, p: *const Peer) !void {
    switch (p.engine_progress.state()) {
        .running => try lw.print("{s}● {s}{s}", .{ theme.green, p.engine_progress.activityLabel(), theme.reset }),
        .complete => try lw.print("{s}✓ done{s}", .{ theme.green, theme.reset }),
        .failed => try lw.print("{s}✗ failed{s}", .{ theme.red, theme.reset }),
        .never_ran => try lw.print("{s}○ idle{s}", .{ theme.faint, theme.reset }),
    }
}

/// The label the user gave, or whatever the device called itself.
fn displayName(p: *const Peer) []const u8 {
    if (p.label.len > 0) return p.label;
    if (p.have_hello) {
        const dev = proto.Hello.nameSlice(&p.helloPtr().device_name);
        if (dev.len > 0) return dev;
    }
    return p.endpoint;
}

/// End a band's top row with a status in place of numbers it does not have.
fn finish(canvas: *tui.Canvas, lw: anytype, budget: usize, text: []const u8) !void {
    try tui.padWidth(lw, seg_gap);
    try lw.print("{s}{s}{s}", .{ theme.faint, text, theme.reset });
    try canvas.row(clip(lw.buffered(), budget));
}

const testing = std.testing;

fn testCanvas(out: *std.Io.Writer) tui.Canvas {
    return tui.Canvas.init(out, theme.margin, theme.canvas_style);
}

fn liveEnginePeer(label: []const u8) Peer {
    var p = Peer{ .label = label, .endpoint = "tcp:7780" };
    p.sock_opt = 0;
    p.have_frame = true;
    p.current = proto.sentinelFrame(1);
    p.have_engine_report = true;
    return p;
}

test "a band is two rows of content and a gap, in every state" {
    var connected = liveEnginePeer("Mac mini");
    connected.engine_progress = .{ .have_report = true, .phase = 1, .decode_tok_s = 57.3 };

    var no_engine = Peer{ .label = "pi", .endpoint = "tcp:7781" };
    no_engine.sock_opt = 0;
    no_engine.have_frame = true;
    no_engine.current = proto.sentinelFrame(1);

    var connecting = Peer{ .label = "pixel", .endpoint = "tcp:7779" };
    connecting.sock_opt = 0;

    const down = Peer{ .label = "pixel", .endpoint = "tcp:7779" };

    for ([_]Peer{ connected, no_engine, connecting, down }) |peer| {
        var buf: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = testCanvas(&out);
        var p = peer;
        try render(&canvas, &p, 2, .{ .policy = .{} }, 120);
        try testing.expectEqual(rows_per_peer, std.mem.count(u8, out.buffered(), "\n"));
    }
}

test "a disconnected peer says so instead of showing stale numbers" {
    var p = liveEnginePeer("pixel");
    p.sock_opt = null; // socket dropped, frame still buffered
    p.engine_progress = .{ .have_report = true, .phase = 1, .decode_tok_s = 24.76 };

    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = testCanvas(&out);
    try render(&canvas, &p, 2, .{ .policy = .{} }, 120);
    const text = out.buffered();

    try testing.expect(std.mem.indexOf(u8, text, "disconnected") != null);
    try testing.expect(std.mem.indexOf(u8, text, "24.76") == null);
}

test "a band shows the rate with the pair it divides out of, and no peak" {
    var p = liveEnginePeer("Mac mini");
    p.engine_progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .token_index = 320,
        .tokens_total = 320,
        .decode_tok_s = 57.30,
        .elapsed_ns = 5_584_642_233,
    };

    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = testCanvas(&out);
    try render(&canvas, &p, 3, .{ .policy = .{} }, 120);
    const text = out.buffered();

    try testing.expect(std.mem.indexOf(u8, text, "57.30") != null);
    try testing.expect(std.mem.indexOf(u8, text, "avg") != null);
    // 320 ÷ 5.58 = 57.3, so a reader can check the headline itself.
    try testing.expect(std.mem.indexOf(u8, text, "320 tok") != null);
    try testing.expect(std.mem.indexOf(u8, text, "5.58 s") != null);
    try testing.expect(std.mem.indexOf(u8, text, "✓ done") != null);
    try testing.expect(std.mem.indexOf(u8, text, "peak") == null);
}

test "a peer with no engine shows telemetry rather than an invented rate" {
    var p = Peer{ .label = "pi", .endpoint = "tcp:7781" };
    p.sock_opt = 0;
    p.have_frame = true;
    p.current = proto.sentinelFrame(1);
    p.current.cpu_util_pct[0] = 42;
    p.current.sys_used_mb = 2048;
    p.current.sys_total_mb = 8192;

    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = testCanvas(&out);
    try render(&canvas, &p, 2, .{ .policy = .{} }, 120);
    const text = out.buffered();

    try testing.expect(std.mem.indexOf(u8, text, "42%") != null);
    try testing.expect(std.mem.indexOf(u8, text, "RAM 2.0/8G") != null);
    try testing.expect(std.mem.indexOf(u8, text, "avg") == null);
}

test "a peer label and its Hello cannot inject terminal commands" {
    var p = Peer{ .label = "pi\x1b[2J", .endpoint = "tcp:7779" };
    p.sock_opt = 0;
    p.have_frame = true;
    p.have_hello = true;
    var hello = proto.Hello{};
    const soc = "\x1b]0;pwned\x07";
    @memcpy(hello.soc_name[0..soc.len], soc);
    @memcpy(&p.hello_buf, std.mem.asBytes(&hello));

    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = testCanvas(&out);
    try render(&canvas, &p, 2, .{ .policy = .{} }, 120);
    const text = out.buffered();

    try testing.expect(std.mem.indexOf(u8, text, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b]") == null);
}

test "an escape in a peer's name does not move its numbers" {
    var columns: [2]usize = undefined;
    for ([_][]const u8{ "pixel", "\x1b[31m\x1b[1m\x1b[4m\x1b[1;31mpixel" }, &columns) |label, *column| {
        var p = liveEnginePeer(label);
        p.engine_progress = .{ .have_report = true, .phase = 1, .decode_tok_s = 24.76 };
        var buf: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var canvas = testCanvas(&out);
        try render(&canvas, &p, 2, .{ .policy = .{} }, 96);
        column.* = tui.cell.width(out.buffered()[0..std.mem.indexOf(u8, out.buffered(), "24.76").?]);
    }
    try testing.expectEqual(columns[0], columns[1]);
}

test "an endpoint of any length is cut to its row, not lost with the frame" {
    const p = Peer{ .label = "", .endpoint = "ssh:example-pi:/\x1b[31m" ++ "x" ** 3000 };
    var buf: [8192]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var canvas = testCanvas(&out);
    try render(&canvas, &p, 2, .{ .policy = .{} }, 96);
    try testing.expect(widestRow(out.buffered()) <= theme.margin + 96);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "ssh:example-pi:/?[31mxxx") != null);
}

test "the section costs nothing when there are no peers" {
    try testing.expectEqual(@as(usize, 0), rowCount(0));
    try testing.expectEqual(heading_rows + rows_per_peer, rowCount(1));
    try testing.expectEqual(heading_rows + 3 * rows_per_peer, rowCount(3));
}

/// Widest visible row in `frame`, erase codes excluded.
fn widestRow(frame: []const u8) usize {
    var w: usize = 0;
    var it = std.mem.splitScalar(u8, frame, '\n');
    while (it.next()) |line| {
        const body = if (std.mem.endsWith(u8, line, "\x1b[K")) line[0 .. line.len - 3] else line;
        w = @max(w, tui.cell.width(body));
    }
    return w;
}

test "no band overruns its width, at any accepted terminal size" {
    // Unbudgeted, an engine's band measures 63 cells and a seven-figure token
    // count makes it 70.
    var engine_peer = liveEnginePeer("Mac mini");
    engine_peer.engine_progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .token_index = 320,
        .tokens_total = 320,
        .decode_tok_s = 57.30,
        .elapsed_ns = 5_584_642_233,
    };

    var telemetry_peer = Peer{ .label = "pi-5", .endpoint = "tcp:7781" };
    telemetry_peer.sock_opt = 0;
    telemetry_peer.have_frame = true;
    telemetry_peer.current = proto.sentinelFrame(1);
    telemetry_peer.current.cpu_util_pct[0] = 37;
    telemetry_peer.current.sys_used_mb = 2048;
    telemetry_peer.current.sys_total_mb = 8192;

    // `Hello` caps its names at 32 bytes, but nothing caps an endpoint.
    var long_peer = Peer{
        .label = "a-device-with-a-very-long-name",
        .endpoint = "tcp:host.example.internal.very.long:7781",
    };
    long_peer.sock_opt = 0;
    long_peer.have_frame = true;
    long_peer.have_hello = true;
    var hello = proto.Hello{};
    const soc = "A-Very-Long-System-On-Chip-Name";
    const model = "a-long-model-identifier-Q4_K_M";
    @memcpy(hello.soc_name[0..soc.len], soc);
    @memcpy(hello.model_name[0..model.len], model);
    @memcpy(&long_peer.hello_buf, std.mem.asBytes(&hello));

    var big_peer = engine_peer;
    big_peer.engine_progress.token_index = 4_000_000;
    big_peer.engine_progress.elapsed_ns = 999_999_999_999;

    var connecting = Peer{ .label = "pixel", .endpoint = "tcp:7779" };
    connecting.sock_opt = 0;
    const down = Peer{ .label = "pixel", .endpoint = "tcp:7779" };

    const peers = [_]Peer{ engine_peer, telemetry_peer, long_peer, big_peer, connecting, down };

    // From the narrowest content the dashboard accepts to the widest.
    for ([_]usize{ 52, 53, 56, 60, 63, 64, 72, 96, 196 }) |content_w| {
        for (peers) |peer| {
            var buf: [16384]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            var canvas = testCanvas(&out);
            var p = peer;
            try render(&canvas, &p, 2, .{ .policy = .{} }, content_w);
            const w = widestRow(out.buffered());
            if (w > theme.margin + content_w) {
                std.debug.print(
                    "band overran: content_w={d} budget={d} widest={d}\n",
                    .{ content_w, theme.margin + content_w, w },
                );
                return error.BandOverflowsWidth;
            }
            try testing.expectEqual(rows_per_peer, std.mem.count(u8, out.buffered(), "\n"));
        }
    }
}

test "a peer's status ends at the right edge in every state of its run" {
    const Case = struct { progress: engine_mod.Progress, status: []const u8 };
    const decoding: engine_mod.Progress = .{ .have_report = true, .phase = engine_mod.phase_decode, .token_index = 32, .decode_tok_s = 57.3 };
    var done = decoding;
    done.phase = engine_mod.phase_done;
    var failed = decoding;
    failed.failed = true;
    for ([_]Case{
        .{ .progress = .{}, .status = "○ idle" },
        .{ .progress = .{ .requested = true }, .status = "● starting" },
        .{ .progress = decoding, .status = "● decoding" },
        .{ .progress = done, .status = "✓ done" },
        .{ .progress = failed, .status = "✗ failed" },
    }) |case| {
        for ([_]bool{ false, true }) |have_engine| {
            for ([_]usize{ 52, 80, 120 }) |content_w| {
                var p = liveEnginePeer("Mac mini");
                p.engine_progress = case.progress;
                p.have_engine_report = have_engine;
                var buf: [8192]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                var canvas = testCanvas(&out);
                try render(&canvas, &p, 2, .{ .policy = .{} }, content_w);
                const row = out.buffered()[0..std.mem.indexOfScalar(u8, out.buffered(), '\n').?];
                errdefer std.debug.print("{d} cells: {s}\n", .{ content_w, row });
                try testing.expect(std.mem.indexOf(u8, row, case.status) != null);
                try testing.expectEqual(theme.margin + content_w, tui.cell.width(row));
            }
        }
    }
}

test "a narrow band gives up its sparkline and derivation, never its rate" {
    var p = liveEnginePeer("Mac mini");
    p.engine_progress = .{
        .have_report = true,
        .phase = engine_mod.phase_done,
        .token_index = 320,
        .tokens_total = 320,
        .decode_tok_s = 57.30,
        .elapsed_ns = 5_584_642_233,
    };

    var narrow_buf: [8192]u8 = undefined;
    var narrow_out: std.Io.Writer = .fixed(&narrow_buf);
    var narrow = testCanvas(&narrow_out);
    try render(&narrow, &p, 2, .{ .policy = .{} }, 52);
    const tight = narrow_out.buffered();

    var wide_buf: [8192]u8 = undefined;
    var wide_out: std.Io.Writer = .fixed(&wide_buf);
    var wide = testCanvas(&wide_out);
    try render(&wide, &p, 2, .{ .policy = .{} }, 120);
    const roomy = wide_out.buffered();

    // The rate survives everywhere.
    try testing.expect(std.mem.indexOf(u8, tight, "57.30") != null);
    try testing.expect(std.mem.indexOf(u8, roomy, "57.30") != null);
    try testing.expect(std.mem.indexOf(u8, tight, "320 tok") == null);
    try testing.expect(std.mem.indexOf(u8, roomy, "320 tok") != null);
}
