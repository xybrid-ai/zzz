//! The audit receipt for one comparison.
//!
//! A published number is only worth as much as the evidence that it was
//! produced the way it claims. Every comparison writes a directory
//! holding the plan it committed to before the first warm-up, the exact
//! bytes each process wrote, and the result computed from them — so a
//! reviewer can re-derive the aggregate, or spot that one arm ran a
//! different command than the other.
//!
//! This is diagnostic evidence, not a canonical benchmark fixture.
//! Publishing a number still means reviewing the receipt first.

const std = @import("std");
const proto = @import("proto");

const tty = @import("../tty.zig");
const json = @import("json.zig");
const markdown = @import("markdown.zig");
const plan_mod = @import("plan.zig");
const result_mod = @import("result.zig");
const run = @import("run.zig");

/// The files of one comparison. Losing one must not cost the measurement, so
/// a failure to save is kept here, for `writeLost` to name. Nothing after
/// `create` allocates: running out of memory is never one of those failures.
pub const Receipt = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Owned.
    root: []const u8,
    /// `root`, open. Null if it could not be made; then nothing is saved.
    dir: ?std.Io.Dir = null,
    /// Engine directory names, indexed the way `Invocation.arm` is.
    engine_ids: []const []const u8,
    stdout_file: ?std.Io.File = null,
    stderr_file: ?std.Io.File = null,
    /// The first error that kept each part from being saved whole.
    lost: std.EnumArray(Part, ?anyerror) = .initFill(null),
    /// A cancelation is no failure to save. One that reached a recorder
    /// callback, which cannot return it, is returned by the next write.
    canceled: bool = false,

    /// How many comparisons can have the same name for their directory before
    /// one goes without a receipt.
    const directory_tries = 16;

    pub const Part = enum { directory, plan, output, result, summary };

    /// Makes `root/STAMP-RUN_ID` for it, or that with `-2`, `-3` and so on
    /// after it when another comparison has the name: what is there already is
    /// never written to. Borrows `engine_ids`; the caller calls `deinit`.
    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        root: []const u8,
        stamp: []const u8,
        run_id: u64,
        engine_ids: []const []const u8,
    ) error{ OutOfMemory, Canceled }!Receipt {
        var receipt: Receipt = .{
            .gpa = gpa,
            .io = io,
            .root = try std.fmt.allocPrint(gpa, "{s}/{s}-{x}", .{ root, stamp, run_id }),
            .engine_ids = engine_ids,
        };
        errdefer gpa.free(receipt.root);
        var count: usize = 1;
        while (true) {
            receipt.dir = createNew(io, receipt.root) catch |err| {
                if (err == error.PathAlreadyExists and count < directory_tries) {
                    count += 1;
                    const next = try std.fmt.allocPrint(gpa, "{s}/{s}-{x}-{d}", .{ root, stamp, run_id, count });
                    gpa.free(receipt.root);
                    receipt.root = next;
                    continue;
                }
                try receipt.keep(.directory, err);
                return receipt;
            };
            return receipt;
        }
    }

    /// Makes the directory `path`, and those it is in, or fails if anything is
    /// there.
    fn createNew(io: std.Io, path: []const u8) !std.Io.Dir {
        const cwd = std.Io.Dir.cwd();
        cwd.createDir(io, path, .default_dir) catch |err| {
            if (err != error.FileNotFound) return err;
            try cwd.createDirPath(io, std.fs.path.dirname(path) orelse return err);
            try cwd.createDir(io, path, .default_dir);
        };
        return cwd.openDir(io, path, .{});
    }

    pub fn deinit(self: *Receipt) void {
        self.closeStreams();
        if (self.dir) |dir| dir.close(self.io);
        self.gpa.free(self.root);
    }

    pub fn recorder(self: *Receipt) run.Recorder {
        return .{
            .context = self,
            .started = started,
            .output = output,
            .finished = finished,
        };
    }

    /// Whether everything asked of it so far was saved.
    pub fn complete(self: *const Receipt) bool {
        return for (self.lost.values) |err| {
            if (err != null) break false;
        } else true;
    }

    /// Lines for the operator on what is missing from the receipt, none if
    /// nothing is.
    pub fn writeLost(self: Receipt, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.complete()) return;
        const root = tty.safe(self.root);
        for (std.enums.values(Part)) |part| {
            const err = self.lost.get(part) orelse continue;
            try writer.writeAll("zzzbench compare: could not ");
            switch (part) {
                .directory => try writer.print("create {f}", .{root}),
                .output => try writer.writeAll("write all of the engines' output"),
                .plan, .result, .summary => try writer.print("write {f}/{s}", .{ root, documentName(part) }),
            }
            try writer.print(": {s}\n", .{@errorName(err)});
        }
        if (self.dir == null)
            try writer.writeAll("zzzbench compare: this comparison has no receipt\n")
        else
            try writer.print("zzzbench compare: receipt at {f} is incomplete\n", .{root});
    }

    /// Written before the first warm-up: the plan is immutable once a
    /// measurement has started, and the file is the proof of that.
    pub fn writePlan(self: *Receipt, plan: plan_mod.Plan, sources: []const []const u8) error{Canceled}!void {
        try self.save(.plan, json.writePlan, .{ plan, sources });
    }

    pub fn writeResult(self: *Receipt, result: result_mod.Result) error{Canceled}!void {
        if (self.canceled) return error.Canceled;
        try self.save(.result, json.writeResult, .{result});
        try self.save(.summary, markdown.write, .{ result, markdown.Missing{
            .plan = self.lost.get(.plan) != null,
            .output = self.lost.get(.output) != null,
            .result = self.lost.get(.result) != null,
        } });
    }

    fn documentName(part: Part) []const u8 {
        return switch (part) {
            .plan => "plan.json",
            .result => "result.json",
            .summary => "SUMMARY.md",
            .directory, .output => unreachable,
        };
    }

    fn save(self: *Receipt, part: Part, comptime write: anytype, args: anytype) error{Canceled}!void {
        const dir = self.dir orelse return;
        writeWhole(self.io, dir, documentName(part), write, args) catch |err| try self.keep(part, err);
    }

    /// Notes the first error that `part` met.
    fn keep(self: *Receipt, part: Part, err: anyerror) error{Canceled}!void {
        if (err == error.Canceled) return error.Canceled;
        const first = self.lost.getPtr(part);
        if (first.* == null) first.* = err;
    }

    fn keepOutput(self: *Receipt, err: anyerror) void {
        self.keep(.output, err) catch {
            self.canceled = true;
        };
    }

    fn started(context: *anyopaque, invocation: run.Invocation) void {
        const self: *Receipt = @ptrCast(@alignCast(context));
        self.closeStreams();
        self.stdout_file = self.openStream(invocation, .stdout);
        self.stderr_file = self.openStream(invocation, .stderr);
    }

    fn output(
        context: *anyopaque,
        _: run.Invocation,
        stream: proto.RawOutput.Stream,
        bytes: []const u8,
    ) void {
        const self: *Receipt = @ptrCast(@alignCast(context));
        const file = switch (stream) {
            .stdout => self.stdout_file,
            .stderr => self.stderr_file,
        } orelse return;
        file.writeStreamingAll(self.io, bytes) catch |err| self.keepOutput(err);
    }

    fn finished(
        context: *anyopaque,
        _: run.Invocation,
        _: result_mod.Repetition,
    ) void {
        const self: *Receipt = @ptrCast(@alignCast(context));
        self.closeStreams();
    }

    fn openStream(self: *Receipt, invocation: run.Invocation, stream: proto.RawOutput.Stream) ?std.Io.File {
        const dir = self.dir orelse return null;
        return createStream(self.io, dir, self.engine_ids[invocation.arm], invocation.round, stream) catch |err| {
            self.keepOutput(err);
            return null;
        };
    }

    fn closeStreams(self: *Receipt) void {
        if (self.stdout_file) |file| file.close(self.io);
        if (self.stderr_file) |file| file.close(self.io);
        self.stdout_file = null;
        self.stderr_file = null;
    }
};

/// `<engine>/<round>.stdout`, with the warm-up named as such so a
/// reader never mistakes it for a measured round.
fn createStream(io: std.Io, dir: std.Io.Dir, engine_id: []const u8, round: u8, stream: proto.RawOutput.Stream) !std.Io.File {
    try dir.createDirPath(io, engine_id);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = (if (round == 0)
        std.fmt.bufPrint(&path_buf, "{s}/warmup.{s}", .{ engine_id, @tagName(stream) })
    else
        std.fmt.bufPrint(&path_buf, "{s}/round{d}.{s}", .{ engine_id, round, @tagName(stream) })) catch return error.NameTooLong;
    return dir.createFile(io, path, .{});
}

/// Creates `name` in `dir` with what `write` renders from `args`, whole: it is
/// written under a temporary name beside it first, and removed on any failure.
fn writeWhole(io: std.Io, dir: std.Io.Dir, name: []const u8, comptime write: anytype, args: anytype) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [8 * 1024]u8 = undefined;
    var writer = file.file.writerStreaming(io, &buffer);
    @call(.auto, write, .{&writer.interface} ++ args) catch |err| switch (err) {
        error.WriteFailed => return writer.err.?,
    };
    try writer.flush();
    try file.replace(io);
}

const testing = std.testing;
const failing_io = @import("../failing_io.zig");
const fixture = @import("fixture.zig");

/// A transport that writes one line to each stream, so the receipt's
/// files can be compared byte for byte.
const EchoTransport = struct {
    fn transport() run.Transport {
        return .{ .context = undefined, .execute = execute };
    }

    fn execute(
        _: *anyopaque,
        invocation: run.Invocation,
        sink: @import("../exec_client.zig").Sink,
    ) anyerror!@import("../exec_client.zig").Outcome {
        var buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(
            &buf,
            "{{\"prefill_tps\": {d}, \"decode_tps\": {d}}}",
            .{ 100 + invocation.round, 10 + invocation.round },
        );
        sink.write(sink.context, .stdout, body);
        sink.write(sink.context, .stderr, "warming up\n");
        return .{ .kind = .exited, .reason = .none, .exit_code = 0 };
    }
};

test "a comparison leaves a receipt that can be re-derived from" {
    var temporary_directory = testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    const root = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}/runs",
        .{temporary_directory.sub_path},
    );
    defer testing.allocator.free(root);

    const plan: plan_mod.Plan = .{
        .run_id = 0x2a,
        .device = "oneplus13",
        .model_path = "/data/local/tmp/model.gguf",
        .model_sha256 = "abc123",
        .policy = .{ .reps = 2, .warmup = true, .stat = .mean },
        .arms = &.{
            .{
                .id = "zzz",
                .label = "zzz",
                .parser = .json_object,
                .fidelity = .streaming,
                .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
                .argv = &.{ "fixture-engine", "model.gguf" },
            },
            .{
                .id = "llamacpp",
                .label = "llama.cpp",
                .parser = .json_object,
                .fidelity = .summary,
                .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
                .argv = &.{ "llama-bench", "-o", "json" },
                .environment = &.{ "LD_LIBRARY_PATH=/lib", "HF_TOKEN=hf_secret" },
                .binary_sha256 = "cafe",
            },
        },
    };

    var receipt = try Receipt.create(
        testing.allocator,
        testing.io,
        root,
        "20260826-120000",
        plan.run_id,
        &.{ "zzz", "llamacpp" },
    );
    defer receipt.deinit();
    try receipt.writePlan(plan, &.{ "builtin:zzz.toml", "builtin:llamacpp.toml" });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try run.execute(
        testing.allocator,
        arena.allocator(),
        plan,
        EchoTransport.transport(),
        receipt.recorder(),
    );
    try receipt.writeResult(result);
    try testing.expect(receipt.complete());

    const plan_text = try readReceiptFile(receipt.root, "plan.json");
    defer testing.allocator.free(plan_text);
    // The order is committed to before the first warm-up, so a reviewer
    // can check the rotation actually happened.
    try testing.expect(std.mem.indexOf(u8, plan_text, "\"engine\": \"llamacpp\"") != null);
    // So are the rules that can void a repetition.
    try testing.expect(std.mem.indexOf(u8, plan_text, "\"conditions\": \"unjudged\"") != null);
    try testing.expect(std.mem.indexOf(u8, plan_text, "\"measured\": false") != null);
    try testing.expect(std.mem.indexOf(u8, plan_text, "hf_secret") == null);
    try testing.expect(std.mem.indexOf(u8, plan_text, "HF_TOKEN=<redacted>") != null);
    // The safe entry survives in full, so the receipt still says what
    // the run actually ran with.
    try testing.expect(std.mem.indexOf(u8, plan_text, "LD_LIBRARY_PATH=/lib") != null);
    try testing.expect(std.mem.indexOf(u8, plan_text, "\"binary_sha256\": \"cafe\"") != null);
    try testing.expect(std.mem.indexOf(u8, plan_text, "\"prefill\": \"prefill_tps\"") != null);

    // Raw bytes, per engine, per round — including the warm-up, named so
    // it cannot be read as a measured round.
    const warmup = try readReceiptFile(receipt.root, "zzz/warmup.stdout");
    defer testing.allocator.free(warmup);
    try testing.expectEqualStrings("{\"prefill_tps\": 100, \"decode_tps\": 10}", warmup);
    const round2 = try readReceiptFile(receipt.root, "llamacpp/round2.stderr");
    defer testing.allocator.free(round2);
    try testing.expectEqualStrings("warming up\n", round2);

    const result_text = try readReceiptFile(receipt.root, "result.json");
    defer testing.allocator.free(result_text);
    try testing.expect(std.mem.indexOf(u8, result_text, "\"prefill_tps\": 101.5") != null);
    const summary = try readReceiptFile(receipt.root, "SUMMARY.md");
    defer testing.allocator.free(summary);
    try testing.expect(std.mem.indexOf(u8, summary, "101.50") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "## Recap") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "```text") != null);
}

fn readReceiptFile(root: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ root, name });
    defer testing.allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 * 1024));
}

fn writeWholeReceipt(gpa: std.mem.Allocator, root: []const u8, plan: plan_mod.Plan, result: result_mod.Result) !void {
    var receipt = try Receipt.create(gpa, testing.io, root, "20260826-120000", plan.run_id, &.{"zzz"});
    defer receipt.deinit();
    try receipt.writePlan(plan, &.{"builtin:zzz.toml"});
    try receipt.writeResult(result);
}

test "a receipt that cannot be written for want of memory says so" {
    const failing_allocator = @import("../failing_allocator.zig");
    var temporary_directory = testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    const root = try temporary_directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const plan: plan_mod.Plan = .{
        .run_id = 0x2a,
        .device = "example",
        .model_path = "/data/local/tmp/model.gguf",
        .model_sha256 = "abc123",
        .policy = .{ .reps = 1, .warmup = false, .stat = .mean },
        .arms = &.{.{
            .id = "zzz",
            .label = "zzz",
            .parser = .json_object,
            .fidelity = .streaming,
            .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
            .argv = &.{ "fixture-engine", "model.gguf" },
        }},
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try run.execute(testing.allocator, arena.allocator(), plan, EchoTransport.transport(), null);
    try failing_allocator.checkEach(writeWholeReceipt, .{ root, plan, result });
}

/// A receipt whose plan and result were written whole, in `directory`.
fn wholeReceipt(directory: std.testing.TmpDir) !Receipt {
    var root_buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{directory.sub_path});
    var receipt = try Receipt.create(testing.allocator, testing.io, root, "whole", fixture.plan.run_id, &.{ "zzz", "llamacpp", "other" });
    errdefer receipt.deinit();
    try receipt.writePlan(fixture.plan, &fixture.sources);
    try receipt.writeResult(fixture.result);
    try testing.expect(receipt.complete());
    return receipt;
}

/// What `receipt` says is missing, with its path written as ROOT.
fn expectLost(receipt: Receipt, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try receipt.writeLost(&out.writer);
    const lost = try std.mem.replaceOwned(u8, testing.allocator, out.written(), receipt.root, "ROOT");
    defer testing.allocator.free(lost);
    try testing.expectEqualStrings(expected, lost);
}

/// Two repetitions of what `EchoTransport` answers.
const echo_plan: plan_mod.Plan = .{
    .run_id = 1,
    .device = "test-device",
    .model_path = "/tmp/model.gguf",
    .policy = .{ .reps = 2 },
    .arms = &.{.{
        .id = "echo",
        .label = "echo",
        .parser = .json_object,
        .fidelity = .summary,
        .metrics = .{ .prefill = "prefill_tps", .decode = "decode_tps" },
        .argv = &.{"/bench/echo"},
    }},
};

test "each file of a receipt appears whole or not at all" {
    // One failure before the last byte is out, one after.
    for ([_]std.Io{ failing_io.write(error.NoSpaceLeft), failing_io.rename(error.NoSpaceLeft) }, 0..) |failing, index| {
        errdefer std.debug.print("in case {d}\n", .{index});
        var temporary_directory = testing.tmpDir(.{});
        defer temporary_directory.cleanup();
        var receipt = try wholeReceipt(temporary_directory);
        defer receipt.deinit();

        const names = [_][]const u8{ "plan.json", "result.json", "SUMMARY.md" };
        const old = "what was there before";
        for ([_]bool{ true, false }) |present| {
            for (names) |name| {
                if (present) {
                    try receipt.dir.?.writeFile(testing.io, .{ .sub_path = name, .data = old });
                } else try receipt.dir.?.deleteFile(testing.io, name);
            }
            receipt.io = failing;
            defer receipt.io = testing.io;
            try receipt.writePlan(fixture.plan, &fixture.sources);
            try receipt.writeResult(fixture.result);
            for (names) |name| {
                errdefer std.debug.print("in {s}\n", .{name});
                if (present) {
                    const text = try readReceiptFile(receipt.root, name);
                    defer testing.allocator.free(text);
                    try testing.expectEqualStrings(old, text);
                } else try testing.expectError(error.FileNotFound, receipt.dir.?.access(testing.io, name, .{}));
            }
        }
        // Nor is a temporary file left behind.
        var directory = try std.Io.Dir.cwd().openDir(testing.io, receipt.root, .{ .iterate = true });
        defer directory.close(testing.io);
        var entries = directory.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
        try expectLost(receipt,
            \\zzzbench compare: could not write ROOT/plan.json: NoSpaceLeft
            \\zzzbench compare: could not write ROOT/result.json: NoSpaceLeft
            \\zzzbench compare: could not write ROOT/SUMMARY.md: NoSpaceLeft
            \\zzzbench compare: receipt at ROOT is incomplete
            \\
        );
    }
}

test "engine output that is not saved costs neither the numbers nor the result file" {
    var temporary_directory = testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    var receipt = try wholeReceipt(temporary_directory);
    defer receipt.deinit();
    try expectLost(receipt, "");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    receipt.io = failing_io.write(error.NoSpaceLeft);
    const result = try run.execute(testing.allocator, arena.allocator(), echo_plan, EchoTransport.transport(), receipt.recorder());
    receipt.io = testing.io;
    try receipt.writeResult(result);

    try testing.expectEqual(101.5, result.arms[0].metrics.get(.prefill).tps);
    const saved = try readReceiptFile(receipt.root, "result.json");
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "\"prefill_tps\": 101.5") != null);
    try expectLost(receipt,
        \\zzzbench compare: could not write all of the engines' output: NoSpaceLeft
        \\zzzbench compare: receipt at ROOT is incomplete
        \\
    );
}

test "a comparison whose receipt directory cannot be made still runs, and says it has none" {
    var temporary_directory = testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    try temporary_directory.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/file", .{temporary_directory.sub_path});
    defer testing.allocator.free(root);

    var receipt = try Receipt.create(testing.allocator, testing.io, root, "none", 1, &.{"echo"});
    defer receipt.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try receipt.writePlan(echo_plan, &.{"/etc/engines/echo.toml"});
    const result = try run.execute(testing.allocator, arena.allocator(), echo_plan, EchoTransport.transport(), receipt.recorder());
    try receipt.writeResult(result);
    try testing.expectEqual(101.5, result.arms[0].metrics.get(.prefill).tps);
    try testing.expect(!receipt.complete());
    try expectLost(receipt,
        \\zzzbench compare: could not create ROOT: NotDir
        \\zzzbench compare: this comparison has no receipt
        \\
    );
}

test "a receipt never goes into a directory that is there already" {
    var temporary_directory = testing.tmpDir(.{ .iterate = true });
    defer temporary_directory.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/runs", .{temporary_directory.sub_path});
    defer testing.allocator.free(root);

    var names: [Receipt.directory_tries][]const u8 = undefined;
    var receipts: [Receipt.directory_tries]Receipt = undefined;
    var made: usize = 0;
    defer for (receipts[0..made]) |*receipt| receipt.deinit();
    for (&names, &receipts, 1..) |*name, *receipt, count| {
        receipt.* = try Receipt.create(testing.allocator, testing.io, root, "20260826-120000", 0x2a, &.{"echo"});
        made += 1;
        name.* = receipt.root[root.len + 1 ..];
        var expected_buf: [64]u8 = undefined;
        // The first has the name every receipt used to have.
        const expected = if (count == 1) "20260826-120000-2a" else try std.fmt.bufPrint(&expected_buf, "20260826-120000-2a-{d}", .{count});
        try testing.expectEqualStrings(expected, name.*);
        try testing.expect(receipt.complete());
        try receipt.dir.?.writeFile(testing.io, .{ .sub_path = "plan.json", .data = name.* });
    }
    // One more has nowhere to go, and says so rather than taking a place.
    var none = try Receipt.create(testing.allocator, testing.io, root, "20260826-120000", 0x2a, &.{"echo"});
    defer none.deinit();
    try testing.expectEqual(error.PathAlreadyExists, none.lost.get(.directory).?);
    try none.writePlan(echo_plan, &.{"/etc/engines/echo.toml"});
    for (receipts, names) |receipt, name| {
        const plan = try readReceiptFile(receipt.root, "plan.json");
        defer testing.allocator.free(plan);
        try testing.expectEqualStrings(name, plan);
    }
}

test "a canceled run is no failure to save its receipt" {
    var temporary_directory = testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    var receipt = try wholeReceipt(temporary_directory);
    defer receipt.deinit();

    receipt.io = failing_io.write(error.Canceled);
    try testing.expectError(error.Canceled, receipt.writePlan(fixture.plan, &fixture.sources));
    try testing.expectError(error.Canceled, receipt.writeResult(fixture.result));
    // A recorder callback cannot return it, so the next write does.
    const recorder = receipt.recorder();
    const invocation: run.Invocation = .{ .arm = 0, .round = 1, .argv = &.{}, .environment = &.{}, .timeout_ms = 0 };
    recorder.started(recorder.context, invocation);
    recorder.output(recorder.context, invocation, .stdout, "x");
    receipt.io = testing.io;
    try testing.expectError(error.Canceled, receipt.writeResult(fixture.result));
    try expectLost(receipt, "");
}

test "a receipt's path cannot drive the terminal" {
    var receipt: Receipt = .{ .gpa = testing.allocator, .io = testing.io, .root = "/runs\x1b[2J", .engine_ids = &.{} };
    receipt.lost = .initFill(error.NoSpaceLeft);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try receipt.writeLost(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "could not create /runs?[2J: NoSpaceLeft") != null);
    try testing.expectEqual(null, std.mem.indexOfScalar(u8, out.written(), 0x1b));
}
