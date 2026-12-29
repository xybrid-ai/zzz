//! The bench's one way out to the terminal.
//!
//! - A command's output, on stdout, is exact: `output` and `write` change
//!   nothing in it, and a write that fails ends the command with a failure. A
//!   pipe whose reader has gone is no exception: the reader got less than was
//!   asked for, and stderr says so.
//! - Diagnostics, on stderr, are `diag`: one message at a time, with nothing in
//!   it a terminal would act on. One that cannot be written is dropped, unless
//!   it is what the command was asked for: that is `report`, which fails.
//! - Screens are escape sequences, so `write` and `writeErr` pass them on as
//!   they are. Whoever draws one filters the text it did not write.
//!
//! No other application file writes to either stream, but for the processes
//! that are not the bench talking to its user: ssh's askpass program
//! (`ssh_askpass`), the login's first step (`ssh_login.terminalTrampoline`)
//! and the SSH check's worker, whose stdout is a protocol
//! (`ssh_check_worker`).
//!
//! `tuiz` renders into a writer it is given and never writes to the terminal.
//! What does here is `net_compat`'s `write`, which retries on EINTR and which
//! `std.posix` no longer has in Zig 0.16.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net_compat");
const tui = @import("tuiz");

/// Write every byte to stdout, tolerating short writes.
pub fn write(bytes: []const u8) !void {
    try writeFd(std.posix.STDOUT_FILENO, bytes);
}

/// The same, to stderr. The device picker at startup draws here, so that
/// `zzzbench | tee` works.
pub fn writeErr(bytes: []const u8) !void {
    try writeFd(std.posix.STDERR_FILENO, bytes);
}

/// The size of the terminal `writeErr` reaches, or null when that is none.
/// What `write` reaches may be another: `tui.terminal.size` asks there.
pub fn sizeErr() ?std.posix.winsize {
    var size: std.posix.winsize = undefined;
    if (std.c.ioctl(std.posix.STDERR_FILENO, std.c.T.IOCGWINSZ, &size) != 0) return null;
    return size;
}

/// A writer for a command's output, through `buffer`. The caller flushes it,
/// and returns the error of a write that failed.
pub fn output(io: std.Io, buffer: []u8) std.Io.File.Writer {
    return streaming(.stdout(), io, buffer);
}

/// Never positional: a file stdout leads to may already hold what an earlier
/// command wrote, and a writer that begins at offset 0 would replace it.
fn streaming(file: std.Io.File, io: std.Io, buffer: []u8) std.Io.File.Writer {
    return file.writerStreaming(io, buffer);
}

/// Off in tests, so that a run that passes stays silent. `stand_in.Stderr`
/// turns it on for a test that reads the diagnostics. Only the thread that
/// runs the tests writes it, while no other thread reports.
pub var diagnostics_in_tests = false;

/// Say something on stderr: stdout is for what a command was asked for.
///
/// `fmt` is one whole message, newlines included, and no other thread's comes
/// between its parts. Everything else a terminal acts on is replaced by `?`
/// wherever it is, but a newline in a value still ends the line: a value this
/// program did not write goes in as `safe` or `quoted`.
///
/// Never fails. Whatever the message is about goes on without it.
pub fn diag(comptime fmt: []const u8, args: anytype) void {
    report(fmt, args) catch return;
}

/// `diag` for a command whose answer is what it says on stderr. The caller
/// ends with the error and does no more work: nobody would learn what came of
/// it, and a connection opened since may have the number of a closed stderr.
pub fn report(comptime fmt: []const u8, args: anytype) std.Io.File.Writer.Error!void {
    if (builtin.is_test and !diagnostics_in_tests) return;
    // An ordinary message is one write, which ssh's own output on the same
    // terminal does not split. A longer one still comes out whole.
    var buffer: [1024]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const writer = &stderr.file_writer.interface;
    var filter: Filter = .{ .out = writer };
    filter.interface.print(fmt, args) catch return stderr.file_writer.err.?;
    writer.flush() catch return stderr.file_writer.err.?;
}

/// Passes on what is written to `interface`, but for what a terminal acts on;
/// newlines stay. Unbuffered, so each value `std.fmt` writes arrives whole. A
/// character split between two writes would come out as `?`, never as it is.
const Filter = struct {
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    out: *std.Io.Writer,

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Filter = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| try self.pass(text);
        for (0..splat) |_| try self.pass(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn pass(self: *Filter, text: []const u8) std.Io.Writer.Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        try tui.sanitize.write(self.out, lines.first());
        while (lines.next()) |line| {
            try self.out.writeByte('\n');
            try tui.sanitize.write(self.out, line);
        }
    }
};

/// Passes JSON on to `out` with DEL and U+0080 to U+009F as `\u` escapes: a
/// terminal may act on them, and `std.json` leaves them as they are. JSON has
/// them only inside strings, where a reader takes the escape for the character.
///
/// `std.json.Stringify` writes to `interface`. That is unbuffered, so each
/// write arrives whole, and `std.json` never ends one inside a character: it
/// breaks a string only at the ASCII it escapes.
pub const JsonEscaper = struct {
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    out: *std.Io.Writer,

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *JsonEscaper = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| try self.pass(text);
        for (0..splat) |_| try self.pass(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn pass(self: *JsonEscaper, text: []const u8) std.Io.Writer.Error!void {
        var passed: usize = 0;
        for (text, 0..) |byte, index| {
            const start = switch (byte) {
                0x7f => index,
                // In UTF-8, 0xC2 and then the code point itself.
                0x80...0x9f => if (index > 0 and text[index - 1] == 0xc2) index - 1 else continue,
                else => continue,
            };
            try self.out.writeAll(text[passed..start]);
            try self.out.print("\\u{x:0>4}", .{byte});
            passed = index + 1;
        }
        try self.out.writeAll(text[passed..]);
    }
};

/// `json.write` for a value with text in it that this program did not write:
/// each text is a string, whatever its bytes are. `std.json` turns one that is
/// not valid UTF-8 into an array of numbers, and a reader that expects a name
/// fails on that. What `Utf8Pieces` replaces is lost, so a path read back from
/// the JSON may not name its file.
pub fn writeJson(json: *std.json.Stringify, value: anytype) std.json.Stringify.Error!void {
    switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |present| try writeJson(json, present) else try json.write(null),
        .@"struct" => |info| {
            try json.beginObject();
            inline for (info.fields) |field| {
                try json.objectField(field.name);
                try writeJson(json, @field(value, field.name));
            }
            try json.endObject();
        },
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            if (pointer.child == u8) return writeJsonText(json, value);
            try json.beginArray();
            for (value) |item| try writeJson(json, item);
            try json.endArray();
        },
        else => try json.write(value),
    }
}

fn writeJsonText(json: *std.json.Stringify, text: []const u8) std.json.Stringify.Error!void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    var pieces: Utf8Pieces = .{ .rest = text };
    while (pieces.next()) |piece| try std.json.Stringify.encodeJsonStringChars(piece, json.options, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// Text this program did not write, as pieces of valid UTF-8, for a file whose
/// readers take nothing else. A piece holds whole characters, or is U+FFFD in
/// place of one byte that belongs to none. Borrows the text.
pub const Utf8Pieces = struct {
    rest: []const u8,

    pub fn next(self: *Utf8Pieces) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var end: usize = 0;
        while (end < self.rest.len) {
            const len = std.unicode.utf8ByteSequenceLength(self.rest[end]) catch break;
            if (len > self.rest.len - end) break;
            _ = std.unicode.utf8Decode(self.rest[end..][0..len]) catch break;
            end += len;
        }
        defer self.rest = self.rest[@max(end, 1)..];
        return if (end > 0) self.rest[0..end] else "\u{fffd}";
    }
};

/// Text this program did not write, for `{f}` in a line for the terminal:
/// bytes the terminal would act on come out as `?`. Borrows `text`.
pub fn safe(text: []const u8) std.fmt.Alt([]const u8, writeSafe) {
    return .{ .data = text };
}

fn writeSafe(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.sanitize.write(writer, text);
}

/// As much of `text` as `cells` hold, as `safe` gives it, in `buf`, which the
/// result borrows. It is filtered before it is measured: an escape has no
/// width, and the `?` shown for it has one. Filtering never makes text
/// longer, so four bytes a cell are enough for any but combining characters,
/// which are cut to fit.
pub fn fitted(buf: []u8, text: []const u8, cells: usize) []const u8 {
    return tui.cell.truncate(tui.sanitize.into(buf, text), cells);
}

/// `safe`, for `{f}` in a table: spaces follow it up to `cells`. Longer text
/// is written whole, and pushes the rest of its row. Borrows `text`.
pub fn column(text: []const u8, cells: usize) std.fmt.Alt(Column, writeColumn) {
    return .{ .data = .{ .text = text, .cells = cells } };
}

const Column = struct {
    text: []const u8,
    cells: usize,
};

fn writeColumn(self: Column, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.sanitize.write(writer, self.text);
    // Text the buffer cannot hold is wider than any column.
    var buf: [256]u8 = undefined;
    var used = tui.cell.width(tui.sanitize.into(&buf, self.text));
    while (used < self.cells) : (used += 1) try writer.writeByte(' ');
}

/// What another program printed, for `{f}` in a message: `safe`, but its lines
/// stay lines. Each after the first is marked `|`, so that none passes for one
/// of the bench's own. Past `bytes_max` it is cut, and says by how much.
/// Borrows `text`.
pub fn quoted(text: []const u8, bytes_max: usize) std.fmt.Alt(Quoted, writeQuoted) {
    return .{ .data = .{ .text = text, .bytes_max = bytes_max } };
}

const Quoted = struct {
    text: []const u8,
    bytes_max: usize,
};

fn writeQuoted(quote: Quoted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const kept = if (quote.text.len <= quote.bytes_max)
        quote.text
    else
        tui.cell.trimPartialCodepoint(quote.text[0..quote.bytes_max]);
    var lines = std.mem.splitScalar(u8, kept, '\n');
    var line: ?[]const u8 = lines.first();
    while (line) |text| {
        try tui.sanitize.write(writer, std.mem.trimEnd(u8, text, "\r"));
        line = lines.next();
        if (line != null) try writer.writeAll("\n  | ");
    }
    if (kept.len < quote.text.len) try writer.print(" [{d} B more]", .{quote.text.len - kept.len});
}

fn writeFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = try net.write(fd, bytes[written..]);
        if (n == 0) return error.WriteFailed;
        written += n;
    }
}

fn expectJson(expected: []const u8, value: anytype) !void {
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var escaper: JsonEscaper = .{ .out = &writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface };
    try writeJson(&json, value);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "text in JSON is a string, with U+FFFD for each byte that is not UTF-8" {
    const Case = struct { text: []const u8, json: []const u8 };
    for ([_]Case{
        .{ .text = "", .json = "\"\"" },
        .{ .text = "42°C \u{1f07f}", .json = "\"42°C \u{1f07f}\"" },
        // Alone, at both ends, and between what JSON escapes.
        .{ .text = "\xff", .json = "\"\u{fffd}\"" },
        .{ .text = "\xe9t\xe9", .json = "\"\u{fffd}t\u{fffd}\"" },
        .{ .text = "a\"\xc3\"\\\x1b\u{9b}", .json = "\"a\\\"\u{fffd}\\\"\\\\\\u001b\\u009b\"" },
        // The end of a longer character, which has two bytes of it.
        .{ .text = "42\xe2\x82", .json = "\"42\u{fffd}\u{fffd}\"" },
        // A C1 control as one byte is no character, whatever is before it.
        .{ .text = "\xc3\xa9\x9b", .json = "\"é\u{fffd}\"" },
        // An overlong slash, and half of a surrogate pair.
        .{ .text = "\xc0\xaf", .json = "\"\u{fffd}\u{fffd}\"" },
        .{ .text = "\xed\xa0\x80", .json = "\"\u{fffd}\u{fffd}\u{fffd}\"" },
    }) |case| try expectJson(case.json, case.text);
}

test "every text in a value is a string, and the rest is as std.json has it" {
    const Value = struct { name: []const u8, paths: []const []const u8, note: ?[]const u8, kind: enum { one, two }, rate: ?f64 };
    try expectJson(
        "{\"name\":\"a\u{fffd}\",\"paths\":[\"b\",\"\u{fffd}\"],\"note\":null,\"kind\":\"two\",\"rate\":2.5}",
        Value{ .name = "a\xff", .paths = &.{ "b", "\xff" }, .note = null, .kind = .two, .rate = 2.5 },
    );
    try expectJson(
        "{\"name\":\"\",\"paths\":[],\"note\":\"\\n\u{fffd}\",\"kind\":\"one\",\"rate\":null}",
        Value{ .name = "", .paths = &.{}, .note = "\n\xff", .kind = .one, .rate = null },
    );
}

fn expectSaid(expected: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const Stderr = @import("stand_in.zig").Stderr;
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    diag(fmt, args);
    try std.testing.expectEqualStrings(expected, try stderr.take());
}

test "a diagnostic keeps the lines of its format and no escape of its values" {
    try expectSaid("zzzbench: done\n", "zzzbench: done\n", .{});
    try expectSaid(
        "zzzbench: ?[2JDemo — ?]0;Pixel?  |42\n  try again\n",
        "zzzbench: {s} — {s: <12}|{d}\n  try again\n",
        .{ "\x1b[2JDemo", "\x1b]0;Pixel\x07", 42 },
    );
    // `safe` also holds a value to its line. Raw, malformed and reordering
    // bytes are no more welcome in it than an escape.
    try expectSaid("a?zzzbench: b, c????d\n", "{f}, {f}\n", .{ safe("a\nzzzbench: b"), safe("c\x9b\xff\u{9b}\u{202e}d") });
}

test "a diagnostic longer than any buffer comes out whole" {
    try expectSaid("zzzbench: " ++ "x" ** 6000 ++ ": no such file\n", "zzzbench: {s}: no such file\n", .{"x" ** 6000});
}

test "a stderr nobody reads any more stops a report, and no remark beside the work" {
    const Stderr = @import("stand_in.zig").Stderr;
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    const unread = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(unread[0]);
    _ = std.c.dup2(unread[1], std.posix.STDERR_FILENO);
    _ = std.c.close(unread[1]);
    // The first fits the writer's buffer, the second does not.
    inline for (.{ "x", "x" ** 6000 }) |text| {
        diag("zzzbench: {s}\n", .{text});
        try std.testing.expectError(error.BrokenPipe, report("zzzbench: {s}\n", .{text}));
    }
}

test "quoted text keeps its lines, marked, and says how much of it is missing" {
    var buf: [128]u8 = undefined;
    const Case = struct { text: []const u8, bytes_max: usize, expected: []const u8 };
    for ([_]Case{
        .{ .text = "", .bytes_max = 8, .expected = "" },
        .{ .text = "one line", .bytes_max = 8, .expected = "one line" },
        .{ .text = "one line", .bytes_max = 7, .expected = "one lin [1 B more]" },
        .{ .text = "first\r\n\x1b[2Jsecond\n", .bytes_max = 64, .expected = "first\n  | ?[2Jsecond\n  | " },
        // Cut inside a character, which goes whole.
        .{ .text = "42°C", .bytes_max = 3, .expected = "42 [3 B more]" },
        // The text's own last byte, malformed, is not a cut.
        .{ .text = "42\xc2", .bytes_max = 3, .expected = "42?" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, try std.fmt.bufPrint(&buf, "{f}", .{quoted(case.text, case.bytes_max)}));
    }
}

test "text is measured as it is shown: cut to its cells, and padded to its column" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a?[3", fitted(&buf, "a\x1b[31mb", 4));
    try std.testing.expectEqualStrings("a?[31mb", fitted(&buf, "a\x1b[31mb", 7));
    try std.testing.expectEqualStrings("42°", fitted(&buf, "42°C", 3));
    // More than `buf` holds is cut too, and not inside a character.
    try std.testing.expectEqualStrings("x" ** 15, fitted(&buf, "x" ** 15 ++ "°C", 40));

    var line: [64]u8 = undefined;
    const Case = struct { text: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .text = "", .expected = "      |" },
        .{ .text = "a\x1b[1m", .expected = "a?[1m |" },
        .{ .text = "42.0°", .expected = "42.0° |" },
        .{ .text = "a\nzzzb", .expected = "a?zzzb|" },
        .{ .text = "zzzbench", .expected = "zzzbench|" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, try std.fmt.bufPrint(&line, "{f}|", .{column(case.text, 6)}));
    }
}

test "a command's output follows what the file already holds, byte for byte" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "listing", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "an earlier command's\n");
    var buffer: [4]u8 = undefined;
    var listing = streaming(file, io, &buffer);
    try listing.interface.writeAll("\x1b[1mbold\x1b[m\n");
    try listing.interface.flush();
    var held: [64]u8 = undefined;
    try std.testing.expectEqualStrings("an earlier command's\n\x1b[1mbold\x1b[m\n", held[0..try file.readPositionalAll(io, &held, 0)]);
}

test "a command's output that cannot be written is a failure" {
    const io = @import("failing_io.zig").write(error.BrokenPipe);
    var buffer: [64]u8 = undefined;
    var listing = output(io, &buffer);
    try listing.interface.writeAll("DEVICE\n");
    try std.testing.expectError(error.WriteFailed, listing.interface.flush());
    try std.testing.expectEqual(error.BrokenPipe, listing.err.?);
}
