//! The model picker, which runs inside the dashboard's raw mode and alternate
//! screen.

const std = @import("std");
const tui = @import("tuiz");

const catalog = @import("model_catalog.zig");
const keys = @import("keys.zig");
const picker_screen = @import("ui/picker_screen.zig");

/// The index of the model the operator chose, or an error when they chose
/// none.
pub fn interactive(models: []const catalog.Model) !usize {
    if (models.len == 0) return error.NoModels;
    // Frames go to stdout and keys come from stdin.
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0) {
        return error.InteractiveSelectionNeedsTty;
    }
    var cursor = initialCursor(models);
    var typed: keys.Splitter = .{};
    draw: while (true) {
        const size = tui.terminal.size();
        const visible = try picker_screen.renderPicker(models, cursor, picker_screen.visibleRows(models.len));
        var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        while (try std.posix.poll(&pfd, picker_screen.tick_ms) == 0) {
            if (typed.settle()) return error.SelectionCancelled;
            if (!std.meta.eql(size, tui.terminal.size())) continue :draw;
        }
        var input: [keys.read_max]u8 = undefined;
        const n = try std.posix.read(std.posix.STDIN_FILENO, &input);
        if (n == 0) return error.SelectionCancelled;
        var burst: keys.Iterator = .{ .bytes = input[0..n], .splitter = &typed };
        while (burst.next()) |key| {
            if (try press(models, &cursor, key, visible)) |index| return index;
        }
    }
}

/// The index of the model `key` chose, or null when it only moved the cursor
/// or did nothing. Where the list is not `visible`, only cancel does anything.
fn press(models: []const catalog.Model, cursor: *usize, key: keys.Key, visible: bool) error{SelectionCancelled}!?usize {
    if (!visible and key != .cancel) return null;
    switch (key) {
        .cancel => return error.SelectionCancelled,
        .select => return selection(models, cursor.*),
        .up => cursor.* = previous(cursor.*, models.len),
        .down => cursor.* = next(cursor.*, models.len),
        .toggle, .left, .right, .unknown => {},
    }
    return null;
}

fn initialCursor(models: []const catalog.Model) usize {
    for (models, 0..) |_, index| {
        if (selection(models, index) != null) return index;
    }
    return 0;
}

fn selection(models: []const catalog.Model, cursor: usize) ?usize {
    if (cursor >= models.len or models[cursor].unavailableReason() != null) return null;
    return cursor;
}

fn previous(cursor: usize, len: usize) usize {
    return if (cursor == 0) len - 1 else cursor - 1;
}

fn next(cursor: usize, len: usize) usize {
    return (cursor + 1) % len;
}

test "model picker navigation wraps in both directions" {
    try std.testing.expectEqual(@as(usize, 2), previous(0, 3));
    try std.testing.expectEqual(@as(usize, 0), next(2, 3));
}

test "model picker starts on a decode model and refuses an embedding model" {
    const bge: catalog.Model = .{
        .path = "/models/bge.gguf",
        .name = "BGE",
        .quant = "F16",
        .architecture = "bert",
        .parameter_count = 33_000_000,
        .size_bytes = 67_000_000,
        .source = .huggingface,
    };
    var gemma = bge;
    gemma.architecture = "gemma3";
    const models = [_]catalog.Model{ bge, gemma };
    try std.testing.expectEqual(@as(usize, 1), initialCursor(&models));
    try std.testing.expect(selection(&models, 0) == null);
    try std.testing.expectEqual(@as(?usize, 1), selection(&models, 1));
    try std.testing.expect(selection(&models, 2) == null);
    try std.testing.expect(selection(&.{bge}, initialCursor(&.{bge})) == null);
}

test "a list the terminal has no room for takes no key but cancel" {
    const model: catalog.Model = .{
        .path = "/models/sample.gguf",
        .name = "Sample-8B",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 8_188_548_096,
        .size_bytes = 1_158_654_496,
        .source = .workspace,
    };
    const models = [_]catalog.Model{model} ** 3;
    var cursor: usize = 1;
    for (std.enums.values(keys.Key)) |key| {
        if (key == .cancel) continue;
        try std.testing.expectEqual(@as(?usize, null), try press(&models, &cursor, key, false));
        try std.testing.expectEqual(@as(usize, 1), cursor);
    }
    try std.testing.expectError(error.SelectionCancelled, press(&models, &cursor, .cancel, false));
    // Shown again, the list is where it was left.
    try std.testing.expectEqual(@as(?usize, null), try press(&models, &cursor, .down, true));
    try std.testing.expectEqual(@as(?usize, 2), try press(&models, &cursor, .select, true));
}
