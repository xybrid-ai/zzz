//! Optional artwork catalogue. No brand or project artwork is bundled.
//! Adding artwork is deferred; see ARTWORK.md for the inclusion requirements.
const std = @import("std");
const Mark = @import("mark.zig").Mark;

pub const Named = struct {
    /// What `--logo` matches on: lowercase, no spaces.
    id: []const u8,
    label: []const u8,
    /// The cut that goes beside headline digits of double size. Null when the
    /// mark has none small enough, and `--logo` refuses it.
    plate: ?Mark,
    /// A smaller cut, for digits of single size. Null when there is none.
    plate_sm: ?Mark = null,
};

pub const catalog: [0]Named = .{};

/// Resolve an available mark by its case-insensitive command-line name.
pub fn byName(id: []const u8) ?Named {
    for (catalog) |n| {
        if (std.ascii.eqlIgnoreCase(n.id, id)) return n;
    }
    return null;
}

/// The ids `--logo` takes, separated by commas.
pub fn writeIds(w: anytype) !void {
    var first = true;
    for (catalog) |n| {
        if (n.plate == null) continue;
        if (!first) try w.writeAll(", ");
        try w.writeAll(n.id);
        first = false;
    }
}

test "the public catalogue ships no artwork" {
    try std.testing.expectEqual(@as(usize, 0), catalog.len);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeIds(&w);
    try std.testing.expectEqualStrings("", w.buffered());
}

test "deferred marks cannot be selected by name" {
    for ([_][]const u8{ "zzz", "example", "sample", "Example", "missing" }) |id| {
        try std.testing.expect(byName(id) == null);
    }
}
