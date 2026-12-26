//! Allocation-failure tests where the failure passes and memory comes back.
//!
//! `std.testing.checkAllAllocationFailures` fails every allocation after the
//! first failure too, so code that swallows it still ends in
//! `error.OutOfMemory`, at the next allocation. Here only one fails: what was
//! swallowed shows up as success, or as a wrong answer.

const std = @import("std");

/// Run `test_fn` with its first allocation failing, then with its second, and
/// so on until a run that no failure reached, which must succeed. Every other
/// run must return `error.OutOfMemory` and free what it allocated.
///
/// `test_fn` takes the allocator, then `extra_args`, and uses the allocator
/// from one thread.
pub fn checkEach(comptime test_fn: anytype, extra_args: anytype) !void {
    var fail_index: usize = 0;
    errdefer std.debug.print("while only allocation {d} failed\n", .{fail_index});
    try sweep(.caller, test_fn, extra_args, &fail_index);
}

/// `checkEach` for a function that leaves its memory to the caller's arena.
/// Each of its allocations fails in turn, where an arena over a failing
/// allocator would serve most of them from a block it already has.
pub fn checkEachInArena(comptime test_fn: anytype, extra_args: anytype) !void {
    var fail_index: usize = 0;
    errdefer std.debug.print("while only allocation {d} failed\n", .{fail_index});
    try sweep(.arena, test_fn, extra_args, &fail_index);
}

/// `freed_by` is who frees what `test_fn` allocates: itself, for its caller,
/// or an arena. `fail_index` is left at the run that ended the sweep.
fn sweep(comptime freed_by: enum { caller, arena }, comptime test_fn: anytype, extra_args: anytype, fail_index: *usize) !void {
    while (true) : (fail_index.* += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var once: FailOnce = .{
            .backing = if (freed_by == .arena) arena_state.allocator() else std.testing.allocator,
            .fail_index = fail_index.*,
        };
        const result: anyerror!void = @call(.auto, test_fn, .{once.allocator()} ++ extra_args);
        if (!once.failed) return result;
        if (result) |_| return error.SwallowedOutOfMemoryError else |err| if (err != error.OutOfMemory) return err;
        if (freed_by == .caller and once.live != 0) return error.MemoryLeakDetected;
    }
}

const FailOnce = struct {
    backing: std.mem.Allocator,
    /// The one allocation that fails, counting from 0.
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,
    /// Allocations not yet freed.
    live: usize = 0,

    fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(context));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        const memory = self.backing.rawAlloc(len, alignment, return_address) orelse return null;
        self.live += 1;
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(context));
        return self.backing.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(context));
        return self.backing.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, return_address);
        self.live -= 1;
    }
};

const Sample = struct {
    /// Joins two copies of `text`, freeing all three.
    fn careful(gpa: std.mem.Allocator, text: []const u8) !void {
        const first = try gpa.dupe(u8, text);
        defer gpa.free(first);
        const second = try gpa.dupe(u8, text);
        defer gpa.free(second);
        const both = try std.mem.concat(gpa, u8, &.{ first, second });
        defer gpa.free(both);
        try std.testing.expectEqual(2 * text.len, both.len);
    }

    /// Goes on without the first copy when it fails.
    fn swallows(gpa: std.mem.Allocator, text: []const u8) !void {
        if (gpa.dupe(u8, text)) |first| gpa.free(first) else |_| {}
        const second = try gpa.dupe(u8, text);
        gpa.free(second);
    }

    var lost: []u8 = &.{};

    /// Loses the first copy when the second fails.
    fn leaks(gpa: std.mem.Allocator, text: []const u8) !void {
        lost = try gpa.dupe(u8, text);
        const second = try gpa.dupe(u8, text);
        gpa.free(second);
        gpa.free(lost);
    }

    fn keeps(arena: std.mem.Allocator, text: []const u8) !void {
        _ = try arena.dupe(u8, text);
        _ = try arena.dupe(u8, text);
    }
};

test "a swallowed failure is caught though the next allocation succeeds" {
    var fail_index: usize = 0;
    try sweep(.caller, Sample.careful, .{"example"}, &fail_index);
    // Three runs with a failure, then the one without.
    try std.testing.expectEqual(@as(usize, 3), fail_index);

    fail_index = 0;
    try std.testing.expectError(error.SwallowedOutOfMemoryError, sweep(.caller, Sample.swallows, .{"example"}, &fail_index));
    try std.testing.expectEqual(@as(usize, 0), fail_index);

    try std.testing.expectError(error.MemoryLeakDetected, sweep(.caller, Sample.leaks, .{"example"}, &fail_index));
    try std.testing.expectEqual(@as(usize, 1), fail_index);
    std.testing.allocator.free(Sample.lost);

    // Memory an arena keeps is no leak, and each allocation still fails.
    fail_index = 0;
    try sweep(.arena, Sample.keeps, .{"example"}, &fail_index);
    try std.testing.expectEqual(@as(usize, 2), fail_index);
}
