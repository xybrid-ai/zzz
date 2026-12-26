//! Raw engine output → one measured sample.
//!
//! Every adapter's output arrives as bytes and leaves as the same two
//! numbers, so the comparison coordinator never branches on which engine
//! produced them. Parsers are incremental — `push` as the bytes arrive,
//! `finish` once the process is over — because a streaming adapter has to
//! feed the dashboard while it runs, and a summary adapter still has to
//! survive output that arrives in arbitrary chunks.
//!
//! A parser reports progress zero or more times and then exactly one
//! result or one typed failure. "Nearly a result" is a failure: a
//! comparison that silently aggregates a half-parsed run publishes a
//! number nobody can reproduce.

const std = @import("std");
const proto = @import("proto");
const engine = @import("engine.zig");
const manifest_mod = @import("engine_manifest.zig");

/// Evidence from a single phase. Unknown fields stay unknown even if the
/// policy asked for a particular value.
pub const Work = struct {
    tokens: ?u32 = null,
    depth: ?u32 = null,
    threads: ?u32 = null,
    gpu_layers: ?i32 = null,
    samples: ?usize = null,
    ambiguous: bool = false,
};

/// Refers to no memory outside itself: a sample outlives the buffer and the
/// document it was read from.
pub const Sample = struct {
    prefill_work: Work = .{},
    decode_work: Work = .{},
    prefill_tps: ?f64 = null,
    decode_tps: ?f64 = null,

    /// Prefill and decode are stored and compared separately, so an
    /// engine that reports only one of them still produced a result —
    /// for that metric. A decode-only stream leaves prefill absent.
    pub fn any(self: Sample) bool {
        return self.prefill_tps != null or self.decode_tps != null;
    }

    pub fn both(self: Sample) bool {
        return self.prefill_tps != null and self.decode_tps != null;
    }
};

comptime {
    std.debug.assert(!holdsPointer(Sample));
}

fn holdsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float => false,
        .optional => |optional| holdsPointer(optional.child),
        .@"struct" => |info| for (info.fields) |field| {
            if (holdsPointer(field.type)) break true;
        } else false,
        else => true,
    };
}

/// What a streaming adapter knows mid-run. Summary adapters never
/// produce one, which is exactly the distinction the UI labels.
pub const Progress = struct {
    phase: u8,
    token_index: u32 = 0,
    tokens_total: u32 = 0,
    prefill_tps: f64 = 0,
    decode_tps: f64 = 0,
};

pub const Error = error{
    /// The process failed; whatever it printed is not a measurement.
    NonZeroExit,
    /// Output was well-formed but carried no usable result.
    NoResult,
    AmbiguousRows,
    /// Output was not the shape this parser consumes.
    Malformed,
    /// More output than the parse buffer holds. Truncating and parsing
    /// the head would produce a plausible wrong number.
    OutputTooLarge,
    /// This machine's failure: it says nothing about the output.
    OutOfMemory,
};

/// Counts the run asked for. `llama-bench` reports one row per test and
/// names them by these, so the parser can pick the prompt row and the
/// generation row instead of trusting their order.
pub const Expect = struct {
    n_prompt: u32,
    n_generate: u32,
    /// A single requested llama-bench depth applies to both tests. In
    /// a sweep, look for the phase that matches the baseline instead.
    depth: ?u32 = null,
};

pub const Parser = struct {
    kind: manifest_mod.Parser,
    metrics: manifest_mod.Metrics = .{},
    expect: Expect,
    /// Caller-owned scratch. Must hold a whole `proto` frame for the
    /// streaming parser, and the engine's whole summary output for the
    /// others. What it held before does not matter, as only bytes pushed to
    /// this parser are read, and it can be reused once `finish` returns.
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,
    /// Set when the streaming parser saw bytes that are not frames. Kept
    /// separate from `overflow` so the failure names the actual cause
    /// (an engine built without `--report-binary`, say) rather than a
    /// size limit it never hit.
    malformed: bool = false,
    latest: ?Progress = null,
    streamed: Sample = .{},
    saw_final_report: bool = false,

    pub fn init(
        kind: manifest_mod.Parser,
        metrics: manifest_mod.Metrics,
        expect: Expect,
        buffer: []u8,
    ) Parser {
        // Only the streaming parser needs to hold a whole frame; a
        // summary parser's buffer is sized to its engine's output and
        // is allowed to be smaller than any frame.
        if (kind == .zzz_binary) std.debug.assert(buffer.len >= proto.max_frame_bytes);
        return .{ .kind = kind, .metrics = metrics, .expect = expect, .buffer = buffer };
    }

    /// Never fails: a parse problem is a result-time verdict, not a
    /// reason to stop reading a process that is still running. Output
    /// the buffer cannot hold is dropped and recorded, so `finish` can
    /// say which of the two it was.
    pub fn push(self: *Parser, bytes: []const u8) void {
        if (self.malformed) return;
        var rest = bytes;
        while (rest.len > 0) {
            const room = self.buffer.len - self.len;
            if (room == 0) {
                // The buffer holds a whole frame by construction, so a
                // streaming parser that cannot drain a full one is not
                // reading frames at all.
                if (self.kind == .zzz_binary) self.malformed = true else self.overflow = true;
                return;
            }
            const take = @min(room, rest.len);
            @memcpy(self.buffer[self.len..][0..take], rest[0..take]);
            self.len += take;
            rest = rest[take..];
            if (self.kind == .zzz_binary) self.drainFrames();
        }
    }

    /// `arena` takes what parsing a summary allocates. The sample refers to
    /// none of it, so it can be freed as soon as this returns.
    pub fn finish(self: *Parser, exit_code: i32, arena: std.mem.Allocator) Error!Sample {
        if (exit_code != 0) return error.NonZeroExit;
        if (self.overflow) return error.OutputTooLarge;
        return switch (self.kind) {
            .zzz_binary => self.finishBinary(),
            .llama_bench_json => self.finishLlamaBench(arena),
            .json_object => self.finishJsonObject(arena),
        };
    }

    fn finishBinary(self: *Parser) Error!Sample {
        if (self.malformed) return error.Malformed;
        // A run that ended without its final report is a run that died
        // mid-decode; the last running average is not its result.
        if (!self.saw_final_report or self.len != 0) return error.NoResult;
        if (!self.streamed.any()) return error.NoResult;
        return self.streamed;
    }

    fn drainFrames(self: *Parser) void {
        var offset: usize = 0;
        while (offset < self.len) {
            const span = switch (proto.frameSpan(self.buffer[offset..self.len])) {
                .need_more => break,
                .desync => {
                    // Not frames — most often an engine built without
                    // `--report-binary` printing human-readable text.
                    self.malformed = true;
                    self.len = 0;
                    return;
                },
                .total => |total| total,
            };
            if (self.len - offset < span) break;
            self.consumeFrame(self.buffer[offset..][0..span]);
            offset += span;
        }
        if (offset > 0) {
            const remaining = self.len - offset;
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.buffer[0..remaining], self.buffer[offset..self.len]);
            }
            self.len = remaining;
        }
    }

    fn consumeFrame(self: *Parser, frame: []const u8) void {
        // frameSpan also recognizes probe traffic. Engine stdout has a
        // narrower contract, and its scratch buffer can be byte-aligned.
        const magic = std.mem.readInt(u32, frame[0..4], .little);
        const version = std.mem.readInt(u16, frame[4..6], .little);
        if (version != 1 or (magic != proto.engine_report_magic and magic != proto.token_text_magic)) {
            self.malformed = true;
            return;
        }
        if (magic == proto.token_text_magic) return;

        const report = std.mem.bytesToValue(proto.EngineReport, frame[0..@sizeOf(proto.EngineReport)]);
        if (!self.validProgress(report)) {
            self.malformed = true;
            return;
        }
        self.latest = .{
            .phase = report.phase,
            .token_index = report.token_index,
            .tokens_total = report.tokens_total,
            .prefill_tps = engine.rateOrZero(report.prefill_tok_s),
            .decode_tps = engine.rateOrZero(report.decode_tok_s),
        };
        // Same bar the summary parsers apply: a report carrying zero, NaN
        // or infinity did not measure a rate, and letting one through
        // would put it in a mean.
        if (engine.validTokS(report.prefill_tok_s)) self.streamed.prefill_tps = report.prefill_tok_s;
        if (report.phase == phase_done) {
            self.saw_final_report = true;
            if (engine.validTokS(report.decode_tok_s)) {
                self.streamed.decode_tps = report.decode_tok_s;
                self.streamed.decode_work.tokens = report.token_index;
            }
        }
    }

    fn validProgress(self: *const Parser, report: proto.EngineReport) bool {
        if (self.saw_final_report or report.phase > phase_done) return false;
        if (self.latest) |previous| {
            if (report.phase < previous.phase or report.token_index < previous.token_index) return false;
            if (previous.phase == 1 and report.tokens_total != previous.tokens_total) return false;
        }
        if (report.phase == 0) return report.token_index == 0 and report.tokens_total == 0;
        if (report.token_index > report.tokens_total) return false;
        // A prompt-only terminal can carry a prefill measurement. Never
        // turn a zero-token decode (even with a rate) into a success.
        if (report.phase == phase_done and report.token_index == 0) {
            return report.tokens_total == 0 and !engine.validTokS(report.decode_tok_s) and
                engine.validTokS(report.prefill_tok_s);
        }
        // EOS may stop generation before the target.
        return report.tokens_total != 0 and report.tokens_total == self.expect.n_generate;
    }

    fn finishLlamaBench(self: *Parser, arena: std.mem.Allocator) Error!Sample {
        // `avg_ts` has no default: a row that does not carry it is a
        // row from an output schema this parser does not understand, and
        // defaulting it to zero would turn an upstream rename into a
        // run of perfectly successful zero-throughput measurements.
        const parsed = std.json.parseFromSliceLeaky(
            []const Row,
            arena,
            self.text(),
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };

        var prompt: Candidates = .{};
        var generation: Candidates = .{};
        for (parsed) |row| {
            if (!engine.validTokS(row.avg_ts)) return error.Malformed;
            if (row.n_gen == 0 and row.n_prompt > 0 and row.n_prompt == self.expect.n_prompt) {
                prompt.add(row, self.expect.depth orelse 0);
            } else if (row.n_prompt == 0 and row.n_gen > 0 and row.n_gen == self.expect.n_generate) {
                generation.add(row, self.expect.depth orelse self.expect.n_prompt);
            }
        }
        var sample: Sample = .{};
        sample.prefill_tps = prompt.select(&sample.prefill_work);
        sample.decode_tps = generation.select(&sample.decode_work);
        if (sample.any()) return sample;
        if (sample.prefill_work.ambiguous or sample.decode_work.ambiguous) return error.AmbiguousRows;
        return error.NoResult;
    }

    const Row = struct {
        n_prompt: u32,
        n_gen: u32,
        avg_ts: f64,
        n_depth: ?u32 = null,
        n_threads: ?u32 = null,
        n_gpu_layers: ?i32 = null,
        ts: ?[]const f64 = null,
    };

    /// An exact depth beats a count-only match. A single other row is
    /// useful as a raw measurement, but a tie has no defensible winner.
    const Candidates = struct {
        row: ?Row = null,
        exact: bool = false,
        ambiguous: bool = false,

        fn add(self: *Candidates, row: Row, depth: u32) void {
            const exact = row.n_depth == depth;
            if (self.row == null or (exact and !self.exact)) {
                self.* = .{ .row = row, .exact = exact };
            } else if (self.exact == exact) {
                self.ambiguous = true;
            }
        }

        fn select(self: Candidates, work: *Work) ?f64 {
            if (self.ambiguous) {
                work.ambiguous = true;
                return null;
            }
            const row = self.row orelse return null;
            work.* = .{
                .tokens = row.n_prompt + row.n_gen,
                .depth = row.n_depth,
                .threads = row.n_threads,
                .gpu_layers = row.n_gpu_layers,
                .samples = if (row.ts) |ts| ts.len else null,
            };
            return row.avg_ts;
        }
    };

    fn finishJsonObject(self: *Parser, arena: std.mem.Allocator) Error!Sample {
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            self.text(),
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        if (parsed != .object) return error.Malformed;

        // The manifest names the fields; the registry refuses a
        // `json-object` adapter that does not. Guessing at field names
        // here would let a manifest silently measure something else.
        const prefill_field = self.metrics.prefill orelse return error.Malformed;
        const decode_field = self.metrics.decode orelse return error.Malformed;
        var sample: Sample = .{};
        sample.prefill_tps = try readNumber(parsed.object, prefill_field);
        sample.decode_tps = try readNumber(parsed.object, decode_field);
        // Zero, negative, NaN and infinity are all "the tool did not
        // measure this", and none of them belong in a mean.
        if (sample.prefill_tps) |rate| {
            if (!engine.validTokS(rate)) return error.Malformed;
        }
        if (sample.decode_tps) |rate| {
            if (!engine.validTokS(rate)) return error.Malformed;
        }
        if (!sample.any()) return error.NoResult;
        return sample;
    }

    fn text(self: *const Parser) []const u8 {
        return self.buffer[0..self.len];
    }

    const phase_done: u8 = 2;
};

fn readNumber(object: std.json.ObjectMap, field: []const u8) Error!?f64 {
    const value = object.get(field) orelse return null;
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string, .string => |literal| engine.parseTokS(f64, literal) orelse
            return error.Malformed,
        else => error.Malformed,
    };
}

const testing = std.testing;

fn testParser(kind: manifest_mod.Parser, buffer: []u8) Parser {
    // Every `json-object` adapter carries its field mapping; these are
    // the names the fixture uses.
    const metrics: manifest_mod.Metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" };
    return .init(kind, metrics, .{ .n_prompt = 128, .n_generate = 32 }, buffer);
}

/// One `EngineReport`, as the engine writes it onto its stdout pipe.
fn reportBytes(phase: u8, prefill: f32, decode: f32) [@sizeOf(proto.EngineReport)]u8 {
    const report = proto.EngineReport{
        .phase = phase,
        .ts_ns = 1,
        .token_index = if (phase == 2) 32 else 0,
        .tokens_total = if (phase == 0) 0 else 32,
        .decode_tok_s = decode,
        .prefill_tok_s = prefill,
    };
    const bytes: *const [@sizeOf(proto.EngineReport)]u8 = @ptrCast(&report);
    return bytes.*;
}

test "zzz-binary reports progress and takes its result from the final report" {
    var buffer: [proto.max_frame_bytes]u8 align(8) = undefined;
    var parser = testParser(.zzz_binary, &buffer);

    const prefill = reportBytes(0, 236.75, 0);
    const decode = reportBytes(1, 236.75, 40.0);
    const final = reportBytes(2, 236.75, 48.5);

    // Split every frame across two pushes: the bytes arrive in whatever
    // chunks the socket hands over, never one frame at a time.
    parser.push(prefill[0..17]);
    parser.push(prefill[17..]);
    try testing.expect(parser.latest != null);
    try testing.expectEqual(@as(u8, 0), parser.latest.?.phase);

    parser.push(&decode);
    try testing.expectEqual(@as(f64, 40.0), parser.latest.?.decode_tps);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Still running: no final report, so no result.
    try testing.expectError(error.NoResult, parser.finish(0, arena.allocator()));

    parser.push(final[0..3]);
    parser.push(final[3..]);
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, 236.75), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.5), sample.decode_tps);
}

test "zzz-binary reads frames from a buffer at any alignment" {
    // The buffer is plain bytes: nothing promises that a frame in it sits
    // at its alignment.
    var storage: [proto.max_frame_bytes + 1]u8 align(8) = undefined;
    var parser = testParser(.zzz_binary, storage[1..]);
    const final = reportBytes(2, 236.75, 48.5);
    parser.push(&final);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, 48.5), sample.decode_tps);
}

test "zzz-binary accepts a decode-only stream" {
    var buffer: [proto.max_frame_bytes]u8 align(8) = undefined;
    var parser = testParser(.zzz_binary, &buffer);
    // A stream with no prefill measurement still yields a decode result.
    parser.push(&reportBytes(1, 0, 40.0));
    parser.push(&reportBytes(2, 0, 88.75));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, null), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 88.75), sample.decode_tps);
}

test "zzz-binary refuses output that is not frames" {
    var buffer: [proto.max_frame_bytes]u8 align(8) = undefined;
    var parser = testParser(.zzz_binary, &buffer);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // An engine built without --report-binary prints its numbers as text.
    parser.push("prefill 236.75 tok/s\ndecode 48.50 tok/s\n");
    try testing.expectError(error.Malformed, parser.finish(0, arena.allocator()));
}

test "llama-bench-json picks rows by what they measured" {
    var buffer: [16 * 1024]u8 = undefined;
    var parser = testParser(.llama_bench_json, &buffer);
    const fixture = @embedFile("testdata/llama-bench.json");
    // Arbitrary split, as a pipe would deliver it.
    parser.push(fixture[0 .. fixture.len / 3]);
    parser.push(fixture[fixture.len / 3 ..]);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, 236.75), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.50), sample.decode_tps);
}

test "llama-bench-json ignores rows that answer a different question" {
    var buffer: [16 * 1024]u8 = undefined;
    // Against a run that asked for 512 prompt tokens, the fixture's
    // 128-token prompt row is not that run's prefill — but its 32-token
    // generation row is still that run's decode.
    var parser: Parser = .init(
        .llama_bench_json,
        .{},
        .{ .n_prompt = 512, .n_generate = 32 },
        &buffer,
    );
    parser.push(@embedFile("testdata/llama-bench.json"));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, null), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.50), sample.decode_tps);

    // Neither row matching is no sample at all.
    var neither: Parser = .init(
        .llama_bench_json,
        .{},
        .{ .n_prompt = 512, .n_generate = 64 },
        &buffer,
    );
    neither.push(@embedFile("testdata/llama-bench.json"));
    try testing.expectError(error.NoResult, neither.finish(0, arena.allocator()));
}

test "json-object reads mapped fields and ignores the rest" {
    var buffer: [16 * 1024]u8 = undefined;
    var parser = testParser(.json_object, &buffer);
    parser.push(@embedFile("testdata/json-object.json"));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sample = try parser.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, 236.75), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.50), sample.decode_tps);

    // Each adapter names its own fields, and only those are read.
    var mapped: Parser = .init(
        .json_object,
        .{ .prefill = "pp", .decode = "tg" },
        .{ .n_prompt = 128, .n_generate = 32 },
        &buffer,
    );
    mapped.push("{\"pp\": 100, \"tg\": \"25.5\", \"prefill_tps\": 1}");
    const remapped = try mapped.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, 100), remapped.prefill_tps);
    try testing.expectEqual(@as(?f64, 25.5), remapped.decode_tps);

    // No mapping is a refusal, not a guess at conventional names.
    var unmapped: Parser = .init(
        .json_object,
        .{},
        .{ .n_prompt = 128, .n_generate = 32 },
        &buffer,
    );
    unmapped.push("{\"prefill_tps\": 1, \"decode_tps\": 2}");
    try testing.expectError(error.Malformed, unmapped.finish(0, arena.allocator()));
}

test "a failed process is never a measurement" {
    var buffer: [16 * 1024]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var parser = testParser(.llama_bench_json, &buffer);
    parser.push(@embedFile("testdata/llama-bench.json"));
    // Well-formed output plus a non-zero exit is still a failed run: the
    // numbers may be from the half of the work that completed.
    try testing.expectError(error.NonZeroExit, parser.finish(1, arena.allocator()));

    var malformed = testParser(.json_object, &buffer);
    malformed.push("{not json");
    try testing.expectError(error.Malformed, malformed.finish(0, arena.allocator()));

    var missing = testParser(.json_object, &buffer);
    missing.push("{\"neither_field\": 48.5}");
    // Neither metric present is no sample; one of the two is a sample
    // for that metric alone.
    try testing.expectError(error.NoResult, missing.finish(0, arena.allocator()));
}

test "output past the parse buffer fails instead of parsing its head" {
    // Small on purpose: the real buffer is sized for a whole summary,
    // and the failure has to name the size, not a plausible number
    // parsed from a truncated document.
    var buffer: [64]u8 = undefined;
    var parser = testParser(.llama_bench_json, &buffer);
    parser.push(@embedFile("testdata/llama-bench.json"));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.OutputTooLarge, parser.finish(0, arena.allocator()));
}

test "a row without a usable throughput is not a zero-throughput result" {
    var buffer: [16 * 1024]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // The field renamed upstream: every count still matches, so the
    // rows look right and carry no number.
    var renamed = testParser(.llama_bench_json, &buffer);
    renamed.push(
        \\[{"n_prompt": 128, "n_gen": 0, "average_ts": 236.75},
        \\ {"n_prompt": 0, "n_gen": 32, "average_ts": 48.5}]
    );
    try testing.expectError(error.Malformed, renamed.finish(0, arena.allocator()));

    // A tool that reported zero measured nothing.
    var zeroed = testParser(.llama_bench_json, &buffer);
    zeroed.push(
        \\[{"n_prompt": 128, "n_gen": 0, "avg_ts": 0},
        \\ {"n_prompt": 0, "n_gen": 32, "avg_ts": 48.5}]
    );
    try testing.expectError(error.Malformed, zeroed.finish(0, arena.allocator()));

    var negative = testParser(.json_object, &buffer);
    negative.push("{\"prefill_tps\": -1, \"decode_tps\": 48.5}");
    try testing.expectError(error.Malformed, negative.finish(0, arena.allocator()));
}

test "a rate that would not survive as an f32 is malformed, not infinite" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;

    // The largest and smallest f32 are rates; the next power out is not.
    const Case = struct { rate: []const u8, usable: bool };
    for ([_]Case{
        .{ .rate = "3.4028234e38", .usable = true },
        .{ .rate = "1e39", .usable = false },
        .{ .rate = "1e300", .usable = false },
        .{ .rate = "2e-45", .usable = true },
        .{ .rate = "1e-60", .usable = false },
        .{ .rate = "99999999999999999999", .usable = true },
        // Strings are read as a rate would be typed, not as Zig literals.
        .{ .rate = "\"48.5\"", .usable = true },
        .{ .rate = "\"1_000\"", .usable = false },
        .{ .rate = "\"0x10\"", .usable = false },
        .{ .rate = "\"inf\"", .usable = false },
        .{ .rate = "\"nan\"", .usable = false },
        .{ .rate = "\"\"", .usable = false },
    }) |case| {
        var text_buf: [128]u8 = undefined;
        var object = testParser(.json_object, &buffer);
        object.push(try std.fmt.bufPrint(&text_buf, "{{\"decode_tps\": {s}}}", .{case.rate}));
        if (case.usable) {
            try testing.expect((try object.finish(0, arena.allocator())).decode_tps != null);
        } else {
            try testing.expectError(error.Malformed, object.finish(0, arena.allocator()));
        }
    }
    var rows = testParser(.llama_bench_json, &buffer);
    rows.push("[{\"n_prompt\": 0, \"n_gen\": 32, \"avg_ts\": 1e39}]");
    try testing.expectError(error.Malformed, rows.finish(0, arena.allocator()));
}

test "a binary report carrying a non-rate is not a result" {
    var buffer: [proto.max_frame_bytes]u8 align(8) = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Final report, right phase, and a decode figure that is not a
    // measurement. Accepting it would publish a ratio against zero.
    var zeroed = testParser(.zzz_binary, &buffer);
    zeroed.push(&reportBytes(2, 0, 0));
    try testing.expectError(error.NoResult, zeroed.finish(0, arena.allocator()));

    var infinite = testParser(.zzz_binary, &buffer);
    infinite.push(&reportBytes(2, std.math.inf(f32), std.math.inf(f32)));
    try testing.expectError(error.NoResult, infinite.finish(0, arena.allocator()));
    // Nor is it progress to draw on the way.
    try testing.expectEqual(@as(f64, 0), infinite.latest.?.prefill_tps);
    try testing.expectEqual(@as(f64, 0), infinite.latest.?.decode_tps);

    // A usable decode with an unusable prefill is still a decode result.
    var mixed = testParser(.zzz_binary, &buffer);
    mixed.push(&reportBytes(2, -1, 48.5));
    const sample = try mixed.finish(0, arena.allocator());
    try testing.expectEqual(@as(?f64, null), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.5), sample.decode_tps);
}

test "zzz-binary accepts prompt alone and split text alongside an early stop" {
    var storage: [proto.max_frame_bytes + 1]u8 align(8) = undefined;
    var parser = testParser(.zzz_binary, storage[1..]);
    var report: proto.EngineReport = .{
        .phase = 2,
        .ts_ns = 1,
        .token_index = 0,
        .tokens_total = 0,
        .prefill_tok_s = 100,
        .decode_tok_s = 0,
    };
    parser.push(std.mem.asBytes(&report));
    const prompt = try parser.finish(0, testing.allocator);
    try testing.expectEqual(100, prompt.prefill_tps.?);
    try testing.expect(prompt.decode_tps == null);

    parser = testParser(.zzz_binary, storage[1..]);
    report.token_index = 7;
    report.tokens_total = 32;
    report.decode_tok_s = 21;
    const text: proto.TokenText = .{ .seq = 0, .byte_len = 1, .flags = proto.TokenText.flag_final };
    const bytes = std.mem.asBytes(&text).* ++ "a" ++ ([_]u8{0} ** 7) ++ std.mem.asBytes(&report).*;
    for (0..bytes.len) |i| parser.push(bytes[i..][0..1]);
    try testing.expectEqual(21, (try parser.finish(0, testing.allocator)).decode_tps.?);
}

test "zzz-binary rejects foreign frames, bad versions and inconsistent progress" {
    var buffer: [proto.max_frame_bytes]u8 = undefined;
    const final = reportBytes(2, 100, 20);
    const foreign: proto.HardwareInfoRequest = .{};
    const text: proto.TokenText = .{ .version = 2, .seq = 0, .byte_len = 0 };
    for ([_][]const u8{ std.mem.asBytes(&foreign), std.mem.asBytes(&text), &final, &reportBytes(1, 0, 5) }) |tail| {
        var parser = testParser(.zzz_binary, &buffer);
        parser.push(&final);
        parser.push(tail);
        try testing.expectError(error.Malformed, parser.finish(0, testing.allocator));
    }
    var progress = std.mem.bytesToValue(proto.EngineReport, &final);
    progress.phase = 1;
    progress.token_index = 12;
    for (0..6) |case| {
        var invalid = std.mem.bytesToValue(proto.EngineReport, &final);
        switch (case) {
            0 => invalid.version = 2,
            1 => invalid.phase = 3,
            2 => invalid.token_index = 33,
            3 => invalid.token_index = 11,
            4 => invalid.tokens_total = 33,
            5 => invalid.phase = 0,
            else => unreachable,
        }
        var parser = testParser(.zzz_binary, &buffer);
        parser.push(std.mem.asBytes(&progress));
        parser.push(std.mem.asBytes(&invalid));
        try testing.expectError(error.Malformed, parser.finish(0, testing.allocator));
    }
}

test "llama-bench comparison selects phases independently and never breaks ties by position" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buffer: [2048]u8 = undefined;
    const empty =
        \\{"n_prompt":0,"n_gen":9,"n_depth":0,"avg_ts":60}
    ;
    const deep =
        \\{"n_prompt":0,"n_gen":9,"n_depth":72,"avg_ts":40}
    ;
    const prompt =
        \\{"n_prompt":72,"n_gen":0,"n_depth":0,"avg_ts":100}
    ;
    const other =
        \\{"n_prompt":72,"n_gen":0,"n_depth":72,"avg_ts":75}
    ;
    const request: Expect = .{ .n_prompt = 72, .n_generate = 9 };
    for ([_][]const u8{
        "[" ++ empty ++ "," ++ deep ++ "," ++ prompt ++ "," ++ other ++ "]",
        "[" ++ other ++ "," ++ prompt ++ "," ++ deep ++ "," ++ empty ++ "]",
    }) |rows| {
        var parser = Parser.init(.llama_bench_json, .{}, request, &buffer);
        parser.push(rows);
        const sample = try parser.finish(0, a);
        try testing.expectEqual(40, sample.decode_tps.?);
        try testing.expectEqual(100, sample.prefill_tps.?);
    }
    var tied = Parser.init(.llama_bench_json, .{}, request, &buffer);
    tied.push("[" ++ prompt ++ "," ++ deep ++ "," ++ deep ++ "]");
    const partial = try tied.finish(0, a);
    try testing.expectEqual(100, partial.prefill_tps.?);
    try testing.expect(partial.decode_tps == null and partial.decode_work.ambiguous);

    var duplicate = Parser.init(.llama_bench_json, .{}, request, &buffer);
    duplicate.push("[" ++ deep ++ "," ++ deep ++ "]");
    try testing.expectError(error.AmbiguousRows, duplicate.finish(0, a));
    var missing = Parser.init(.llama_bench_json, .{}, request, &buffer);
    missing.push(
        \\[{"n_gen":9,"avg_ts":90}]
    );
    try testing.expectError(error.Malformed, missing.finish(0, a));
}

fn finishSummary(arena: std.mem.Allocator, kind: manifest_mod.Parser, output: []const u8) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var parser = testParser(kind, &buffer);
    parser.push(output);
    const sample = try parser.finish(0, arena);
    try testing.expectEqual(@as(?f64, 236.75), sample.prefill_tps);
    try testing.expectEqual(@as(?f64, 48.50), sample.decode_tps);
}

test "a summary that cannot be parsed for want of memory is not malformed" {
    const failing_allocator = @import("failing_allocator.zig");
    try failing_allocator.checkEachInArena(finishSummary, .{ .llama_bench_json, @embedFile("testdata/llama-bench.json") });
    try failing_allocator.checkEachInArena(finishSummary, .{ .json_object, @embedFile("testdata/json-object.json") });
}
