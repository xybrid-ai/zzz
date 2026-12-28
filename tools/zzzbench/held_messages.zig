//! What is said on stderr while a screen covers the terminal, kept until the
//! screen is gone (`tty.report`). The size is fixed: running out of memory is
//! one of the things there is to say.

const std = @import("std");
const tui = @import("tuiz");

/// Whole messages, in the order they came. One that begins with a space goes on
/// with the one before it, and the two are one from then on. When there is no
/// more room the oldest make way, since the last one says why the bench ended.
/// One that is too long by itself keeps its beginning. `writeTo` says how much
/// is missing.
///
/// It stays where it is from `begin` to `end`. The caller lets in one thread at
/// a time.
pub const HeldMessages = struct {
    /// Takes the text of the message begun last, and never fails.
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    bytes: [bytes_max]u8 = undefined,
    used: usize = 0,
    /// Their texts follow each other in `bytes`.
    messages: [messages_max]Message = undefined,
    count: usize = 0,
    /// How many have made way.
    dropped: usize = 0,

    const bytes_max = 16 * 1024;
    const messages_max = 64;

    const Message = struct {
        len: usize = 0,
        /// Bytes of its end that there was no room for.
        missing: usize = 0,
    };

    pub fn begin(self: *HeldMessages) *std.Io.Writer {
        if (self.count == messages_max) self.dropOldest();
        self.messages[self.count] = .{};
        self.count += 1;
        return &self.interface;
    }

    /// The message begun last is whole. One that was there already, as when the
    /// same thing fails again, stays only where it was said last.
    pub fn end(self: *HeldMessages) void {
        if (self.count > 1 and std.mem.startsWith(u8, self.lastText(), " ")) {
            // Neither has lost anything: there was room for both.
            const len = self.messages[self.count - 1].len;
            self.count -= 1;
            self.messages[self.count - 1].len += len;
        }
        const last = self.lastText();
        var start: usize = 0;
        for (self.messages[0 .. self.count - 1], 0..) |message, index| {
            if (std.mem.eql(u8, self.bytes[start..][0..message.len], last)) return self.remove(index, start);
            start += message.len;
        }
    }

    fn lastText(self: *const HeldMessages) []const u8 {
        return self.bytes[self.used - self.messages[self.count - 1].len .. self.used];
    }

    /// Writes all there is and starts over, whether or not `out` takes it.
    pub fn writeTo(self: *HeldMessages, out: *std.Io.Writer) std.Io.Writer.Error!void {
        defer {
            self.used = 0;
            self.count = 0;
            self.dropped = 0;
        }
        if (self.dropped > 0) try out.print("zzzbench: {d} earlier message{s} not shown\n", .{ self.dropped, if (self.dropped == 1) "" else "s" });
        var start: usize = 0;
        for (self.messages[0..self.count]) |message| {
            const text = self.bytes[start..][0..message.len];
            start += message.len;
            if (message.missing == 0) {
                try out.writeAll(text);
                continue;
            }
            const whole = tui.cell.trimPartialCodepoint(text);
            try out.print("{s} [{d} B more]\n", .{ whole, text.len - whole.len + message.missing });
        }
    }

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *HeldMessages = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| self.append(text);
        for (0..splat) |_| self.append(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn append(self: *HeldMessages, text: []const u8) void {
        while (text.len > bytes_max - self.used and self.count > 1) self.dropOldest();
        const message = &self.messages[self.count - 1];
        // Nothing follows a gap.
        const room = if (message.missing > 0) 0 else bytes_max - self.used;
        const kept = text[0..@min(text.len, room)];
        @memcpy(self.bytes[self.used..][0..kept.len], kept);
        self.used += kept.len;
        message.len += kept.len;
        message.missing += text.len - kept.len;
    }

    fn dropOldest(self: *HeldMessages) void {
        self.remove(0, 0);
        self.dropped += 1;
    }

    fn remove(self: *HeldMessages, index: usize, start: usize) void {
        const len = self.messages[index].len;
        std.mem.copyForwards(u8, self.bytes[start..], self.bytes[start + len .. self.used]);
        self.used -= len;
        std.mem.copyForwards(Message, self.messages[index..], self.messages[index + 1 .. self.count]);
        self.count -= 1;
    }
};

fn expectHeld(expected: []const u8, held: *HeldMessages) !void {
    var buf: [HeldMessages.bytes_max + 128]u8 = undefined;
    // Then there is nothing.
    for ([_][]const u8{ expected, "" }) |text| {
        var out: std.Io.Writer = .fixed(&buf);
        try held.writeTo(&out);
        try std.testing.expectEqualStrings(text, out.buffered());
    }
}

fn hold(held: *HeldMessages, comptime fmt: []const u8, args: anytype) !void {
    try held.begin().print(fmt, args);
    held.end();
}

test "messages come out in order, and what is said again only where it was said last" {
    var held: HeldMessages = .{};
    try expectHeld("", &held);
    for ([_][]const u8{ "a", "bb", "a", "ab", "c", "bb", "c" }) |text| try hold(&held, "{s:_>4}\n  {s}\n", .{ text, "." });
    try expectHeld("___a\n  .\n__ab\n  .\n__bb\n  .\n___c\n  .\n", &held);

    // What follows a message stays with it, and does not count for another.
    for ([_][]const u8{ "taken by x:\n", "  free it\n", "taken by y:\n", "  free it\n", "taken by x:\n", "  free it\n" }) |text| {
        try hold(&held, "{s}", .{text});
    }
    try expectHeld("taken by y:\n  free it\ntaken by x:\n  free it\n", &held);

    // Also with nothing before it, and with nothing in it.
    for ([_][]const u8{ "  free it\n", "", "", "x\n" }) |text| try hold(&held, "{s}", .{text});
    try expectHeld("  free it\nx\n", &held);
}

test "the oldest messages make way for new ones, and are counted" {
    const half = HeldMessages.bytes_max / 2;
    var held: HeldMessages = .{};
    try hold(&held, "{s}\n", .{"a" ** (half - 1)});
    try hold(&held, "{s}\n", .{"b" ** (half - 1)});
    try expectHeld("a" ** (half - 1) ++ "\n" ++ "b" ** (half - 1) ++ "\n", &held);

    // A byte more than there is room for costs the whole of the first.
    try hold(&held, "{s}\n", .{"a" ** (half - 1)});
    try hold(&held, "{s}\n", .{"b" ** half});
    try expectHeld("zzzbench: 1 earlier message not shown\n" ++ "b" ** half ++ "\n", &held);

    // So does one message too many, however short.
    for (0..HeldMessages.messages_max + 2) |at| try hold(&held, "{d}\n", .{at});
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try held.writeTo(&out);
    try std.testing.expectStringStartsWith(out.buffered(), "zzzbench: 2 earlier messages not shown\n2\n3\n");
    try std.testing.expectStringEndsWith(out.buffered(), "\n64\n65\n");
}

test "a message too long for all the room keeps its beginning, and says how much is missing" {
    const all = HeldMessages.bytes_max;
    var held: HeldMessages = .{};
    try hold(&held, "{s}", .{"x" ** all});
    try expectHeld("x" ** all, &held);

    try hold(&held, "first\n", .{});
    try hold(&held, "{s}{s}\n", .{ "x" ** all, "more" });
    try expectHeld("zzzbench: 1 earlier message not shown\n" ++ "x" ** all ++ " [5 B more]\n", &held);

    // Never cut inside a character.
    try hold(&held, "{s}°\n", .{"x" ** (all - 1)});
    try expectHeld("x" ** (all - 1) ++ " [3 B more]\n", &held);

    // It makes way like any other, also for what goes on with it.
    try hold(&held, "{s}\n", .{"x" ** all});
    try hold(&held, "  last\n", .{});
    try expectHeld("zzzbench: 1 earlier message not shown\n  last\n", &held);
}

test "messages that could not be written are not kept for later" {
    var held: HeldMessages = .{};
    try hold(&held, "zzzbench: {s}\n", .{"OutOfMemory"});
    var out: std.Io.Writer = .fixed(&.{});
    try std.testing.expectError(error.WriteFailed, held.writeTo(&out));
    try expectHeld("", &held);
}
