//! Splits what a raw-mode terminal sends into the keys it carries. A read is
//! not one keypress: a held `j` can arrive as `jjjj`, and a key without a
//! character of its own, such as an arrow, sends an escape sequence of several
//! bytes, which a slow connection can deliver in two reads.

const std = @import("std");

pub const Key = enum { up, down, left, right, select, toggle, cancel, unknown };

/// More than a terminal holds for its reader, which is 1024 bytes on macOS and
/// 4095 on Linux: a read this large takes everything typed so far, so nothing
/// typed after the key that closes a screen reaches the next one.
pub const read_max = 4096;

const escape = 0x1b;

/// What one keypress sent, once all of it is here.
const Input = union(enum) {
    /// A character, or a control character such as Ctrl-C.
    byte: u8,
    /// An arrow key by itself.
    arrow: Key,
    /// Any other escape sequence: a function key, or a key with a modifier.
    sequence,

    pub fn key(self: Input) Key {
        return switch (self) {
            .byte => |byte| switch (byte) {
                'k', 'K' => .up,
                'j', 'J' => .down,
                'h', 'H' => .left,
                'l', 'L' => .right,
                '\r', '\n' => .select,
                ' ' => .toggle,
                // Ctrl-C cancels: raw mode means no SIGINT is coming.
                'q', 'Q', 0x03 => .cancel,
                else => .unknown,
            },
            .arrow => |arrow| arrow,
            .sequence => .unknown,
        };
    }
};

/// Follows escape sequences to their ends, so that no part of one is taken for
/// a key of its own. A sequence is one of these:
///
/// - `ESC [` or `ESC O`, then any number of bytes from 0x20 to 0x3f, which name
///   the key or its modifiers, then a final byte from 0x40 to 0x7e. The Linux
///   console's F1 to F5 have a second `[` before the final byte.
/// - ESC and any other byte: that key, with Alt held down.
/// - ESC before either of them: Alt again, as in `ESC ESC [ A`.
///
/// It keeps how far into a sequence it is, not the bytes, so a sequence may be
/// of any length and spread over any number of reads.
pub const Splitter = struct {
    state: enum { between, after_escape, inside } = .between,
    /// Whether the sequence can still be an arrow key's, which is `ESC [` and
    /// the final byte alone.
    plain: bool = true,

    /// The keypress `byte` completes, or null when it completes none.
    pub fn take(self: *Splitter, byte: u8) ?Input {
        const before = self.state;
        if (byte == escape) {
            self.* = .{ .state = .after_escape, .plain = before != .after_escape };
            // One that was cut short by the next.
            return if (before == .inside) .sequence else null;
        }
        self.state = .between;
        switch (before) {
            .between => return .{ .byte = byte },
            .after_escape => switch (byte) {
                '[' => {},
                'O' => self.plain = false,
                else => return .sequence,
            },
            .inside => switch (byte) {
                0x20...0x3f, '[' => self.plain = false,
                0x40...'[' - 1, '[' + 1...0x7e => return if (self.plain) arrow(byte) else .sequence,
                // No part of a sequence, so this one was cut short: Ctrl-C
                // counts whatever came before it.
                else => return .{ .byte = byte },
            },
        }
        self.state = .inside;
        return null;
    }

    /// Call when nothing has come for a while. True when that makes the last
    /// byte the Escape key and not the start of a sequence, whose bytes a
    /// terminal sends together. The caller chooses the wait: too short, and a
    /// slow connection turns a sequence into Escape and its letters; too long,
    /// and the key typed after Escape is taken for part of one.
    ///
    /// Once its second byte is here, a sequence is waited for however long it
    /// takes: a person does not type `ESC [`, and its end would pass for a
    /// command.
    pub fn settle(self: *Splitter) bool {
        if (self.state != .after_escape) return false;
        self.state = .between;
        return true;
    }

    fn arrow(final: u8) Input {
        return switch (final) {
            'A' => .{ .arrow = .up },
            'B' => .{ .arrow = .down },
            'C' => .{ .arrow = .right },
            'D' => .{ .arrow = .left },
            else => .sequence,
        };
    }
};

/// The keys that one read completes. An ESC at its end is no key yet: once
/// nothing has followed it, `Splitter.settle` tells the screen that it was
/// Escape, which cancels.
pub const Iterator = struct {
    bytes: []const u8,
    /// The screen's, kept from one read to the next: a slow connection can
    /// hand over `ESC [` and `A` separately.
    splitter: *Splitter,
    pos: usize = 0,

    pub fn next(self: *Iterator) ?Key {
        while (self.pos < self.bytes.len) {
            const input = self.splitter.take(self.bytes[self.pos]);
            self.pos += 1;
            if (input) |whole| return whole.key();
        }
        return null;
    }
};

test "a coalesced auto-repeat burst yields every key" {
    var typed: Splitter = .{};
    var it: Iterator = .{ .bytes = "jjk", .splitter = &typed };
    try std.testing.expectEqual(Key.down, it.next().?);
    try std.testing.expectEqual(Key.down, it.next().?);
    try std.testing.expectEqual(Key.up, it.next().?);
    try std.testing.expectEqual(@as(?Key, null), it.next());
}

test "arrow sequences are consumed whole" {
    var typed: Splitter = .{};
    var it: Iterator = .{ .bytes = "\x1b[B\x1b[A\x1b[C\x1b[D\r", .splitter = &typed };
    try std.testing.expectEqual(Key.down, it.next().?);
    try std.testing.expectEqual(Key.up, it.next().?);
    try std.testing.expectEqual(Key.right, it.next().?);
    try std.testing.expectEqual(Key.left, it.next().?);
    try std.testing.expectEqual(Key.select, it.next().?);
    try std.testing.expectEqual(@as(?Key, null), it.next());
}

test "hjkl moves the same way the arrows do" {
    var typed: Splitter = .{};
    var it: Iterator = .{ .bytes = "hjkl", .splitter = &typed };
    try std.testing.expectEqual(Key.left, it.next().?);
    try std.testing.expectEqual(Key.down, it.next().?);
    try std.testing.expectEqual(Key.up, it.next().?);
    try std.testing.expectEqual(Key.right, it.next().?);
}

test "Escape is a key once nothing has followed it, and the start of a sequence is none" {
    for ([_]struct { read: []const u8, keys: []const Key = &.{}, escape: bool }{
        .{ .read = "\x1b", .escape = true },
        // Held down, and after another key.
        .{ .read = "\x1b\x1b\x1b", .escape = true },
        .{ .read = "j\x1b", .keys = &.{.down}, .escape = true },
        .{ .read = "\x1b[A", .keys = &.{.up}, .escape = false },
        .{ .read = "", .escape = false },
        .{ .read = "\x1b[", .escape = false },
        .{ .read = "\x1bO", .escape = false },
        .{ .read = "\x1b[1;2", .escape = false },
        .{ .read = "\x1b\x1b[", .escape = false },
        .{ .read = "\x1b[[", .escape = false },
    }) |case| {
        var typed: Splitter = .{};
        var it: Iterator = .{ .bytes = case.read, .splitter = &typed };
        for (case.keys) |key| try std.testing.expectEqual(key, it.next());
        try std.testing.expectEqual(null, it.next());
        try std.testing.expectEqual(case.escape, typed.settle());
        try std.testing.expect(!typed.settle());
    }
}

test "a key is the same one however the reads split it" {
    for (other_keys ++ .{ "\x1b[A", "\x1b[B", "\x1b[C", "\x1b[D" }) |sequence| {
        var whole: Splitter = .{};
        var one_read: Iterator = .{ .bytes = sequence, .splitter = &whole };
        const key = one_read.next().?;
        // Of the longest, the first cuts say as much as the rest.
        for (1..@min(sequence.len, 32)) |cut| {
            var typed: Splitter = .{};
            var head: Iterator = .{ .bytes = sequence[0..cut], .splitter = &typed };
            try std.testing.expectEqual(null, head.next());
            var tail: Iterator = .{ .bytes = sequence[cut..], .splitter = &typed };
            try std.testing.expectEqual(key, tail.next());
            try std.testing.expectEqual(null, tail.next());
        }
    }
}

test "unknown bytes are reported rather than silently skipped" {
    var typed: Splitter = .{};
    var it: Iterator = .{ .bytes = "x \x1b[Z", .splitter = &typed };
    try std.testing.expectEqual(Key.unknown, it.next().?);
    try std.testing.expectEqual(Key.toggle, it.next().?);
    try std.testing.expectEqual(Key.unknown, it.next().?);
    try std.testing.expectEqual(@as(?Key, null), it.next());
}

fn expectKeys(bytes: []const u8, expected: []const Key) !void {
    var typed: Splitter = .{};
    var it: Iterator = .{ .bytes = bytes, .splitter = &typed };
    for (expected) |key| try std.testing.expectEqual(key, it.next());
    try std.testing.expectEqual(null, it.next());
}

/// Sequences of one keypress each, none of them an arrow's alone.
const other_keys = [_][]const u8{
    // Ctrl-Home, Shift-F2, F5, Shift-F5, End, Shift-Tab.
    "\x1b[1;5H", "\x1b[1;2Q", "\x1b[15~",   "\x1b[15;2~",                              "\x1b[F", "\x1b[Z",
    // Ctrl-Right, Alt-Up as two terminals send it, Right where an application
    // has asked for the other form of it.
    "\x1b[1;5C", "\x1b[1;3A", "\x1b\x1b[A", "\x1bOC",
    // F2, Ctrl-F2 as older terminals send it, F3 on the Linux console.
                                     "\x1bOQ", "\x1bO5Q",
    "\x1b[[C",
    // Alt-q, Alt-Enter.
      "\x1bq",     "\x1b\r",
    // Every byte a sequence may hold before its last, and the last at either
    // end of its range.
        "\x1b[0123456789:;<=>? !\"#$%&'()*+,-./@", "\x1b[~",
    // More than any terminal sends.
    "\x1b[" ++ "1;" ** 5000 ++ "Q",
};

test "a key held with a modifier, and a function key, is one unknown key" {
    // Shift-F2, Ctrl-Home and Page Up, then `j`.
    try expectKeys("\x1b[1;2Q\x1b[1;5H\x1b[5~j", &.{ .unknown, .unknown, .unknown, .down });
    for (other_keys) |sequence| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(std.testing.allocator);
        // Twice, with a key on either side.
        for ([_][]const u8{ "j", sequence, sequence, "q" }) |part| try bytes.appendSlice(std.testing.allocator, part);
        try expectKeys(bytes.items, &.{ .down, .unknown, .unknown, .cancel });
    }
}

test "a sequence is one keypress, which its last byte completes" {
    for (other_keys ++ .{"\x1b[A"}) |sequence| {
        var splitter: Splitter = .{};
        for (sequence[0 .. sequence.len - 1]) |byte| try std.testing.expectEqual(null, splitter.take(byte));
        const plain = std.mem.eql(u8, sequence, "\x1b[A");
        try std.testing.expectEqual(if (plain) Key.up else .unknown, splitter.take(sequence[sequence.len - 1]).?.key());
        try std.testing.expectEqual(Key.cancel, splitter.take('q').?.key());
    }
}

test "a sequence cut short hides no key after it" {
    // Ctrl-C, Enter, and a character of more than one byte.
    try expectKeys("\x1b[1;5\x03", &.{.cancel});
    try expectKeys("\x1bO\rj", &.{ .select, .down });
    try expectKeys("\x1b[é", &.{ .unknown, .unknown });
    try expectKeys("\x1b[\x7f", &.{.unknown});
    // The next sequence.
    try expectKeys("\x1b[1;\x1b[A", &.{ .unknown, .up });
    try expectKeys("\x1bO\x1b\x1b[A", &.{ .unknown, .unknown });
}
