//! The `p` screen: edits what each device is asked to run, inside the
//! dashboard's raw mode and alternate screen. The next `r` sends it, in a
//! `RunSpec`.
//!
//! Column 0 is ALL, which writes to every device at once. The columns after it
//! are the devices', whose best thread counts can differ.

const std = @import("std");

const keys = @import("keys.zig");
const picker_screen = @import("ui/picker_screen.zig");
const run_policy = @import("run_policy.zig");
const RunPolicy = run_policy.RunPolicy;

/// Edits `policies` in place. Returns false when the operator cancelled, with
/// `policies` as it was.
pub fn interactive(
    labels: []const []const u8,
    policies: []RunPolicy,
    managed: []const bool,
) !bool {
    if (policies.len == 0) return error.NoDevices;
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0) {
        return error.InteractiveSelectionNeedsTty;
    }

    var working: [max_columns]RunPolicy = undefined;
    if (policies.len > working.len) return error.TooManyDevices;
    @memcpy(working[0..policies.len], policies);
    const editing = working[0..policies.len];

    var field: usize = 0;
    var column: usize = 0;
    while (true) {
        // A narrow terminal shows fewer devices, and the cursor stays on those.
        const columns = picker_screen.visibleParamColumns(editing.len);
        if (column >= columns) column = 0;
        try picker_screen.renderParams(labels, editing, managed, field, column);
        var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = try std.posix.poll(&pfd, -1);
        var input: [keys.read_max]u8 = undefined;
        const n = try std.posix.read(std.posix.STDIN_FILENO, &input);
        if (n == 0) return false;
        var burst: keys.Iterator = .{ .bytes = input[0..n] };
        while (burst.next()) |key| switch (key) {
            .cancel => return false,
            .select => {
                @memcpy(policies, editing);
                return true;
            },
            .up => field = if (field == 0) run_policy.Field.all.len - 1 else field - 1,
            .down => field = (field + 1) % run_policy.Field.all.len,
            .left => adjust(editing, field, column, -1),
            .right => adjust(editing, field, column, 1),
            .toggle => column = (column + 1) % columns,
            .unknown => {},
        };
    }
}

/// The most devices that can be edited. The dashboard never has more.
const max_columns: usize = 8;

fn adjust(policies: []RunPolicy, field: usize, column: usize, steps: i32) void {
    const f = run_policy.Field.all[field];
    if (column == 0) {
        for (policies) |*policy| policy.* = policy.adjusted(f, steps);
        return;
    }
    const index = column - 1;
    if (index >= policies.len) return;
    policies[index] = policies[index].adjusted(f, steps);
}

test "the ALL column moves every device together" {
    var policies = [_]RunPolicy{ .{ .threads = 4 }, .{ .threads = 6 } };
    adjust(&policies, 0, 0, 2);
    try std.testing.expectEqual(@as(u32, 6), policies[0].threads);
    try std.testing.expectEqual(@as(u32, 8), policies[1].threads);
}

test "a device column moves only that device" {
    var policies = [_]RunPolicy{ .{ .threads = 4 }, .{ .threads = 4 } };
    adjust(&policies, 0, 2, 4);
    try std.testing.expectEqual(@as(u32, 4), policies[0].threads);
    try std.testing.expectEqual(@as(u32, 8), policies[1].threads);
}

test "adjusting past the last device is a no-op, not a write out of bounds" {
    var policies = [_]RunPolicy{.{ .threads = 4 }};
    adjust(&policies, 0, 9, 1);
    try std.testing.expectEqual(@as(u32, 4), policies[0].threads);
}

test "each field moves by its own step" {
    var policies = [_]RunPolicy{.{ .threads = 4, .n_prompt = 16, .n_generate = 32 }};
    adjust(&policies, 1, 1, 1); // prompt tokens, +16
    adjust(&policies, 2, 1, -1); // generate tokens, -16
    try std.testing.expectEqual(@as(u32, 32), policies[0].n_prompt);
    try std.testing.expectEqual(@as(u32, 16), policies[0].n_generate);
}
