//! recap-bars — deterministic ASCII bar renderer for recap/SUMMARY blocks.
//!
//! Bars are drawn by code, never typed by hand, so a given set of numbers
//! always renders byte-identically, in a receipt's SUMMARY.md or anywhere
//! else the output is pasted.
//!
//! Usage (reads rows from stdin, one per line, `|`-separated):
//!
//!   perf mode  —  group | series | value [| baseline]
//!     zig run shared/recap_bars.zig -- perf [--width N] [--unit STR]
//!     Bars are normalized to the largest value across all rows. When a
//!     baseline above zero is given, a signed delta% vs it is appended.
//!
//!   progress mode  —  label | current | total [| note]
//!     zig run shared/recap_bars.zig -- progress [--width N]
//!     Each bar fills current/total; the note is printed after the count.
//!
//! Every number must be finite and within ±1e15. A negative one is printed
//! as given beside an empty bar. N is a cell count from 1 to 200, 22 by
//! default. Anything else is a usage error, and nothing is drawn.
//!
//! Blank lines and lines beginning with `#` are ignored, so a heredoc can
//! carry comments. Output is meant to sit inside a ``` code fence so the
//! monospace alignment survives Markdown rendering (glow and GitHub).
//!
//! Example:
//!   printf 'Sample Q4_0 t8 pp512 | serial | 32.5\n%s\n' \
//!     'Sample Q4_0 t8 pp512 | threaded | 63.0 | 32.5' \
//!     | zig run shared/recap_bars.zig -- perf --unit tok/s

const std = @import("std");

const full_block = "\u{2588}"; // █  (8/8)
// partials[i] renders (i+1)/8 of a cell: ▏▎▍▌▋▊▉
const partials = [_][]const u8{
    "\u{258F}", "\u{258E}", "\u{258D}", "\u{258C}", "\u{258B}", "\u{258A}", "\u{2589}",
};
const empty_block = "\u{2591}"; // ░  (empty track)

const default_width: usize = 22;
/// Widest `--width`: a terminal's worth of cells, not a memory limit.
const max_width: usize = 200;
/// Largest magnitude accepted for any number. Much past it an f64 cannot
/// hold the one decimal place `fmtNum` prints.
const max_number: f64 = 1e15;

const PerfRow = struct {
    group: []const u8,
    series: []const u8,
    value: f64,
    /// Finite, and an i64 once rounded; see `deltaPct`.
    delta_pct: ?f64,
};

const ProgRow = struct {
    label: []const u8,
    cur: f64,
    total: f64,
    note: []const u8,
};

/// Why the input was refused. Whatever returns `error.Usage` says so here;
/// only `main` prints it.
const Problem = struct {
    message: []const u8 = "",

    fn fail(self: *Problem, message: []const u8) error{Usage} {
        self.message = message;
        return error.Usage;
    }
};

/// A program of its own, run by `zig run`: the bench's rules for its terminal
/// (`tools/zzzbench/tty.zig`) end here, and stdout and stderr are its to write.
pub fn main(init: std.process.Init) !void {
    var problem: Problem = .{};
    run(init, &problem) catch |err| {
        if (err == error.Usage) {
            std.log.err("recap-bars: {s}", .{problem.message});
            std.log.err("usage: recap-bars perf|progress [--width N] [--unit STR]  (rows on stdin)", .{});
        }
        return err;
    };
}

fn run(init: std.process.Init, problem: *Problem) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) return problem.fail("missing mode (perf|progress)");
    const mode = argv[1];

    var width: usize = default_width;
    var unit: []const u8 = "";
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--width")) {
            i += 1;
            if (i >= argv.len) return problem.fail("--width needs a value");
            width = try parseWidth(problem, argv[i]);
        } else if (std.mem.eql(u8, a, "--unit")) {
            i += 1;
            if (i >= argv.len) return problem.fail("--unit needs a value");
            unit = argv[i];
        } else {
            return problem.fail("unknown flag");
        }
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var fr = std.Io.File.stdin().reader(io, &in_buf);
    const input = try fr.interface.allocRemaining(gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(input);

    var out_buf: [64 * 1024]u8 = undefined;
    var ow = output(.stdout(), io, &out_buf);
    const w = &ow.interface;

    if (std.mem.eql(u8, mode, "perf")) {
        try renderPerf(gpa, arena, w, problem, input, width, unit);
    } else if (std.mem.eql(u8, mode, "progress")) {
        try renderProgress(gpa, arena, w, problem, input, width);
    } else {
        return problem.fail("mode must be perf or progress");
    }
    try w.flush();
}

/// Never positional: a file stdout leads to may already hold what an earlier
/// command wrote, and a writer that begins at offset 0 would replace it.
fn output(file: std.Io.File, io: std.Io, buffer: []u8) std.Io.File.Writer {
    return file.writerStreaming(io, buffer);
}

fn parseWidth(problem: *Problem, text: []const u8) error{Usage}!usize {
    const width = std.fmt.parseInt(usize, text, 10) catch 0;
    if (width == 0 or width > max_width) {
        return problem.fail(std.fmt.comptimePrint("--width must be a whole number from 1 to {d}", .{max_width}));
    }
    return width;
}

fn parseNumber(problem: *Problem, comptime what: []const u8, text: []const u8) error{Usage}!f64 {
    const value = std.fmt.parseFloat(f64, text) catch return problem.fail(what ++ " is not a number");
    // Negated so that NaN, which compares false to everything, is refused.
    if (!(@abs(value) <= max_number)) {
        return problem.fail(what ++ std.fmt.comptimePrint(" must be a finite number within ±{e}", .{max_number}));
    }
    return value;
}

/// How far `value` is from `baseline`, in percent. Null without a baseline
/// above zero, which leaves nothing to take a percentage of.
fn deltaPct(problem: *Problem, value: f64, baseline: f64) error{Usage}!?f64 {
    if (baseline <= 0) return null;
    const pct = (value - baseline) / baseline * 100.0;
    if (!(@abs(@round(pct)) < 0x1p63)) return problem.fail("perf baseline is too close to zero to compare the value with");
    return pct;
}

fn renderPerf(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    problem: *Problem,
    input: []const u8,
    width: usize,
    unit: []const u8,
) !void {
    var rows: std.ArrayList(PerfRow) = try .initCapacity(gpa, 8);
    defer rows.deinit(gpa);

    var max_val: f64 = 0;
    var group_w: usize = 0;
    var series_w: usize = 0;

    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '|');
        const group = std.mem.trim(u8, fields.next() orelse continue, " \t");
        const series = std.mem.trim(u8, fields.next() orelse return problem.fail("perf row needs group|series|value"), " \t");
        const val_s = std.mem.trim(u8, fields.next() orelse return problem.fail("perf row needs a value"), " \t");
        const value = try parseNumber(problem, "perf value", val_s);
        var delta_pct: ?f64 = null;
        if (fields.next()) |b_s| {
            const bt = std.mem.trim(u8, b_s, " \t");
            if (bt.len != 0) delta_pct = try deltaPct(problem, value, try parseNumber(problem, "perf baseline", bt));
        }
        try rows.append(gpa, .{ .group = group, .series = series, .value = value, .delta_pct = delta_pct });
        if (value > max_val) max_val = value;
        group_w = @max(group_w, group.len);
        series_w = @max(series_w, series.len);
    }
    if (rows.items.len == 0) return problem.fail("no perf rows on stdin");
    if (max_val <= 0) max_val = 1;

    var prev_group: ?[]const u8 = null;
    for (rows.items) |r| {
        const same = prev_group != null and std.mem.eql(u8, prev_group.?, r.group);
        if (same) {
            try padSpaces(w, group_w);
        } else {
            try writePadded(w, r.group, group_w);
        }
        try w.writeAll("  ");
        try writePadded(w, r.series, series_w);
        try w.writeAll("  ");
        try renderBar(w, r.value / max_val, width);
        try w.print("  {s}", .{try fmtNum(arena, r.value)});
        if (unit.len != 0) try w.print(" {s}", .{unit});
        if (r.delta_pct) |pct| {
            const sign: []const u8 = if (pct >= 0) "+" else "";
            try w.print("  {s}{d}%", .{ sign, @as(i64, @intFromFloat(@round(pct))) });
        }
        try w.writeAll("\n");
        prev_group = r.group;
    }
}

fn renderProgress(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    problem: *Problem,
    input: []const u8,
    width: usize,
) !void {
    var rows: std.ArrayList(ProgRow) = try .initCapacity(gpa, 8);
    defer rows.deinit(gpa);
    var label_w: usize = 0;

    var lines = std.mem.tokenizeScalar(u8, input, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '|');
        const label = std.mem.trim(u8, fields.next() orelse continue, " \t");
        const cur_s = std.mem.trim(u8, fields.next() orelse return problem.fail("progress row needs label|current|total"), " \t");
        const total_s = std.mem.trim(u8, fields.next() orelse return problem.fail("progress row needs a total"), " \t");
        const cur = try parseNumber(problem, "progress current", cur_s);
        const total = try parseNumber(problem, "progress total", total_s);
        var note: []const u8 = "";
        if (fields.next()) |n| note = std.mem.trim(u8, n, " \t");
        try rows.append(gpa, .{ .label = label, .cur = cur, .total = total, .note = note });
        label_w = @max(label_w, label.len);
    }
    if (rows.items.len == 0) return problem.fail("no progress rows on stdin");

    for (rows.items) |r| {
        try writePadded(w, r.label, label_w);
        try w.writeAll("  ");
        const frac = if (r.total > 0) r.cur / r.total else 0;
        try renderBar(w, frac, width);
        try w.print("  {s}/{s}", .{ try fmtNum(arena, r.cur), try fmtNum(arena, r.total) });
        if (r.note.len != 0) try w.print(" · {s}", .{r.note});
        try w.writeAll("\n");
    }
}

/// `width` cells filled in proportion to `frac_in`, to an eighth of a cell.
/// Defined for every float: below zero and NaN draw an empty bar, above one
/// a full bar.
pub fn renderBar(w: *std.Io.Writer, frac_in: f64, width: usize) !void {
    const frac = if (std.math.isNan(frac_in)) 0.0 else std.math.clamp(frac_in, 0.0, 1.0);
    const total_eighths = std.math.lossyCast(usize, @round(frac * @as(f64, @floatFromInt(width)) * 8.0));
    const full_n = total_eighths / 8;
    const rem = total_eighths % 8;
    var cells: usize = 0;
    var k: usize = 0;
    while (k < full_n and cells < width) : (k += 1) {
        try w.writeAll(full_block);
        cells += 1;
    }
    if (rem > 0 and cells < width) {
        try w.writeAll(partials[rem - 1]);
        cells += 1;
    }
    while (cells < width) : (cells += 1) try w.writeAll(empty_block);
}

/// Format a number: whole values print without a decimal, otherwise one place.
/// `v` is within ±`max_number`, so it always fits the integer.
fn fmtNum(arena: std.mem.Allocator, v: f64) ![]const u8 {
    const rounded = @round(v * 10.0) / 10.0;
    if (rounded == @round(rounded)) {
        return std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(@round(rounded)))});
    }
    return std.fmt.allocPrint(arena, "{d:.1}", .{rounded});
}

fn writePadded(w: *std.Io.Writer, s: []const u8, width: usize) !void {
    try w.writeAll(s);
    if (s.len < width) try padSpaces(w, width - s.len);
}

fn padSpaces(w: *std.Io.Writer, n: usize) !void {
    var k: usize = 0;
    while (k < n) : (k += 1) try w.writeByte(' ');
}

const testing = std.testing;

const TestMode = enum { perf, progress };

/// Render `input` into `buf`, or return the error with `problem` filled in.
fn renderForTest(buf: []u8, problem: *Problem, mode: TestMode, input: []const u8, width: usize, unit: []const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var w: std.Io.Writer = .fixed(buf);
    switch (mode) {
        .perf => try renderPerf(testing.allocator, arena.allocator(), &w, problem, input, width, unit),
        .progress => try renderProgress(testing.allocator, arena.allocator(), &w, problem, input, width),
    }
    return w.buffered();
}

fn expectRender(expected: []const u8, mode: TestMode, input: []const u8, width: usize, unit: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var problem: Problem = .{};
    try testing.expectEqualStrings(expected, try renderForTest(&buf, &problem, mode, input, width, unit));
}

test "perf rows group, scale to the largest value and show the change from a baseline" {
    try expectRender(
        \\Sample Q4_0 t8 pp512  serial    ███████████▍░░░░░░░░░░  32.5 tok/s
        \\                      threaded  ██████████████████████  63 tok/s  +94%
        \\other                 one       ██▌░░░░░░░░░░░░░░░░░░░  7 tok/s  +0%
        \\
    , .perf,
        \\# comments and blank lines are skipped
        \\Sample Q4_0 t8 pp512 | serial | 32.5
        \\
        \\Sample Q4_0 t8 pp512 | threaded | 63.0 | 32.5
        \\other | one | 7 | 7
    , default_width, "tok/s");
    try expectRender(
        \\a  b  ████████  10  +150%
        \\   c  ████░░░░  5
        \\   d  ███▏░░░░  4
        \\   e  ███████▉  9.9  -1%
        \\
    , .perf,
        \\a | b | 10 | 4
        \\a | c | 5 | 0
        \\a | d | 3.96 |
        \\a | e | 9.9 | 10
    , 8, "");
}

test "progress rows fill current over total and keep their note" {
    try expectRender(
        \\build  ███▊░░░░░░  3/8 · tests left
        \\docs   ░░░░░░░░░░  0/0
        \\run    ██████████  9.5/4
        \\
    , .progress,
        \\build | 3 | 8 | tests left
        \\docs | 0 | 0
        \\run | 9.5 | 4
    , 10, "");
}

test "a negative number prints as given beside an empty bar" {
    try expectRender(
        \\a  b  ░░░░  -10  -350%
        \\   c  ░░░░  0
        \\
    , .perf, "a | b | -10 | 4\na | c | -0.04 | -3\n", 4, "");
    try expectRender("neg  ░░░░  -1/4\n", .progress, "neg | -1 | 4\n", 4, "");
}

test "numbers are accepted up to the limit and refused past it" {
    try expectRender("a  b  ██  1000000000000000  +0%\n", .perf, "a | b | 1e15 | 1e15\n", 2, "");
    try expectRender("a  ██  1000000000000000/1\n", .progress, "a | 1e15 | 1\n", 2, "");

    const Case = struct { mode: TestMode, input: []const u8, message: []const u8 };
    const range = " must be a finite number within ±1e15";
    for ([_]Case{
        .{ .mode = .perf, .input = "a | b | inf", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | -inf", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | nan", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | 1e400", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | 1000000000000001", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | -1000000000000001", .message = "perf value" ++ range },
        .{ .mode = .perf, .input = "a | b | fast", .message = "perf value is not a number" },
        .{ .mode = .perf, .input = "a | b | 1 | inf", .message = "perf baseline" ++ range },
        .{ .mode = .perf, .input = "a | b | 1 | nan", .message = "perf baseline" ++ range },
        .{ .mode = .perf, .input = "a | b | 1 | 5e-324", .message = "perf baseline is too close to zero to compare the value with" },
        .{ .mode = .progress, .input = "a | inf | 1", .message = "progress current" ++ range },
        .{ .mode = .progress, .input = "a | 1 | nan", .message = "progress total" ++ range },
    }) |case| {
        // A good row first: a refused run draws none of it.
        var input_buf: [128]u8 = undefined;
        const input = try std.fmt.bufPrint(&input_buf, "ok | 1 | 2\n{s}\n", .{case.input});
        var buf: [256]u8 = @splat(0);
        var problem: Problem = .{};
        try testing.expectError(error.Usage, renderForTest(&buf, &problem, case.mode, input, 4, ""));
        try testing.expectEqualStrings(case.message, problem.message);
        try testing.expectEqual(@as(u8, 0), buf[0]);
    }
}

test "--width takes a whole number from 1 to its documented maximum" {
    var problem: Problem = .{};
    try testing.expectEqual(@as(usize, 1), try parseWidth(&problem, "1"));
    try testing.expectEqual(@as(usize, 200), try parseWidth(&problem, "200"));
    for ([_][]const u8{ "0", "201", "-1", "4.5", "wide", "", "18446744073709551615", "99999999999999999999" }) |text| {
        problem = .{};
        try testing.expectError(error.Usage, parseWidth(&problem, text));
        try testing.expectEqualStrings("--width must be a whole number from 1 to 200", problem.message);
    }
}

test "bars are added after what stdout's file already holds" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "SUMMARY.md", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "an earlier command's\n");
    var buffer: [16]u8 = undefined;
    var bars = output(file, io, &buffer);
    try renderBar(&bars.interface, 0.5, 4);
    try bars.interface.flush();
    var held: [64]u8 = undefined;
    try testing.expectEqualStrings("an earlier command's\n██░░", held[0..try file.readPositionalAll(io, &held, 0)]);
}

test "renderBar draws exactly its width for any fraction" {
    const Case = struct { frac: f64, bar: []const u8 };
    for ([_]Case{
        .{ .frac = 0, .bar = "░░░" },
        .{ .frac = 0.5, .bar = "█▌░" },
        .{ .frac = 1, .bar = "███" },
        .{ .frac = 1.5, .bar = "███" },
        .{ .frac = std.math.inf(f64), .bar = "███" },
        .{ .frac = -0.5, .bar = "░░░" },
        .{ .frac = -std.math.inf(f64), .bar = "░░░" },
        .{ .frac = std.math.nan(f64), .bar = "░░░" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try renderBar(&w, case.frac, 3);
        try testing.expectEqualStrings(case.bar, w.buffered());
    }
    // No width is too large to compute; this one only runs out of room.
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.WriteFailed, renderBar(&w, 1, std.math.maxInt(usize)));
    try renderBar(&w, 1, 0);
}
