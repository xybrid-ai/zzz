//! Owns the model a session runs and the one it was last asked to run.
//!
//! The two differ while a choice is on its way: a sync can fail on its second
//! device, and until every device has the new model the session still points at
//! the previous one. Both are held then, each in an arena of its own, and
//! never more than two between calls, however often the model is changed or
//! retried. `request` holds a third until it has freed the one it replaces.

const std = @import("std");

const catalog = @import("model_catalog.zig");
const model_sync = @import("model_sync.zig");

/// One chosen model, and the file each device opens for it.
pub const SelectedModel = struct {
    /// Owns the strings of `model` and the paths in `prepared`. Moving this
    /// struct leaves them where they are.
    arena: std.heap.ArenaAllocator,
    model: catalog.Model,
    /// What `model_sync.prepare` returned for `model`, once it has.
    prepared: model_sync.Prepared = .{},

    fn init(gpa: std.mem.Allocator, model: catalog.Model) error{OutOfMemory}!SelectedModel {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var copy = model;
        copy.path = try arena.dupe(u8, model.path);
        copy.name = try arena.dupe(u8, model.name);
        copy.quant = try arena.dupe(u8, model.quant);
        copy.architecture = try arena.dupe(u8, model.architecture);
        return .{ .arena = arena_state, .model = copy };
    }
};

pub const Selection = struct {
    /// Chosen, but not on every device yet. No session field points into it,
    /// so another `request` may free it.
    requested: ?SelectedModel = null,
    /// What the session runs, on every device it was chosen for. It stays until
    /// `apply` puts another in its place, because these may point into it: the
    /// session's `devices.model_paths`, `host_run.engine_model`,
    /// `fallback_model_name` and `engine.model`, and the paths of a device set
    /// about to replace its own.
    applied: ?SelectedModel = null,

    /// The latest choice, whether or not every device has it. Its strings are
    /// valid until the next `request`, `apply` or `deinit`.
    pub fn current(self: *const Selection) ?catalog.Model {
        const latest = self.requested orelse self.applied orelse return null;
        return latest.model;
    }

    /// Take a copy of `model` as the latest choice, in place of one that was
    /// never applied. `model` may be `current()`: that is a retry, and starts
    /// over without the paths of the attempt before. The result points into
    /// this selection: it is valid until the next `request`, `apply`, `take` or
    /// `deinit`. A copy of its `model` stays valid through `apply` and `take`.
    /// On failure nothing changes.
    pub fn request(self: *Selection, gpa: std.mem.Allocator, model: catalog.Model) error{OutOfMemory}!*SelectedModel {
        const replacement = try SelectedModel.init(gpa, model);
        if (self.requested) |unapplied| unapplied.arena.deinit();
        self.requested = replacement;
        return &self.requested.?;
    }

    /// Take the requested model for the one being run, and free the one it
    /// replaces: whatever pointed into that must point elsewhere by now.
    pub fn apply(self: *Selection) void {
        const replacement = self.requested.?;
        if (self.applied) |replaced| replaced.arena.deinit();
        self.applied = replacement;
        self.requested = null;
    }

    /// Hand everything to the caller, leaving nothing here to free.
    pub fn take(self: *Selection) Selection {
        defer self.* = .{};
        return self.*;
    }

    pub fn deinit(self: *Selection) void {
        if (self.requested) |unapplied| unapplied.arena.deinit();
        if (self.applied) |applied| applied.arena.deinit();
        self.* = .{};
    }
};

fn testModel(path: []const u8, name: []const u8) catalog.Model {
    return .{
        .path = path,
        .name = name,
        .quant = "Q4_0",
        .architecture = "llama",
        .parameter_count = 600_000_000,
        .size_bytes = 24,
        .source = .workspace,
    };
}

fn expectModel(path: []const u8, name: []const u8, model: ?catalog.Model) !void {
    try std.testing.expectEqualStrings(path, model.?.path);
    try std.testing.expectEqualStrings(name, model.?.name);
    try std.testing.expectEqualStrings("Q4_0", model.?.quant);
    try std.testing.expectEqualStrings("llama", model.?.architecture);
    try std.testing.expectEqual(@as(u64, 24), model.?.size_bytes);
}

test "a selection outlives the catalogue it was chosen from" {
    const gpa = std.testing.allocator;
    var selection: Selection = .{};
    defer selection.deinit();
    try std.testing.expect(selection.current() == null);
    {
        var catalogue: std.heap.ArenaAllocator = .init(gpa);
        defer catalogue.deinit();
        const path = try catalogue.allocator().dupe(u8, "/models/first.gguf");
        const name = try catalogue.allocator().dupe(u8, "first");
        _ = try selection.request(gpa, testModel(path, name));
        @memset(path, '?');
        @memset(name, '?');
    }
    try expectModel("/models/first.gguf", "first", selection.current());
}

test "the applied model stays until another is on every device" {
    const gpa = std.testing.allocator;
    var selection: Selection = .{};
    defer selection.deinit();
    const first = try selection.request(gpa, testModel("/models/first.gguf", "first"));
    first.prepared.paths[0] = try first.arena.allocator().dupe(u8, "/data/first.gguf");
    selection.apply();
    const borrowed = selection.applied.?.prepared.paths[0];

    // Two attempts at the second, then a third model instead: none reaches
    // every device, so the first is still the one being run.
    _ = try selection.request(gpa, testModel("/models/second.gguf", "second"));
    _ = try selection.request(gpa, selection.current().?);
    try expectModel("/models/second.gguf", "second", selection.current());
    _ = try selection.request(gpa, testModel("/models/third.gguf", "third"));
    try expectModel("/models/third.gguf", "third", selection.current());
    try expectModel("/models/first.gguf", "first", selection.applied.?.model);
    try std.testing.expectEqualStrings("/data/first.gguf", borrowed);

    selection.apply();
    try expectModel("/models/third.gguf", "third", selection.applied.?.model);
    try std.testing.expect(selection.requested == null);
}

test "a retry starts without the paths of the attempt before" {
    const gpa = std.testing.allocator;
    var selection: Selection = .{};
    defer selection.deinit();
    const attempt = try selection.request(gpa, testModel("/models/first.gguf", "first"));
    attempt.prepared = .{ .len = 1 };
    attempt.prepared.paths[0] = try attempt.arena.allocator().dupe(u8, "/data/first.gguf");
    const retry = try selection.request(gpa, selection.current().?);
    try expectModel("/models/first.gguf", "first", retry.model);
    try std.testing.expectEqual(@as(usize, 0), retry.prepared.len);
    try std.testing.expectEqualStrings("", retry.prepared.paths[0]);
}

test "changing the model again and again keeps no more than two" {
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const gpa = counting.allocator();
    var selection: Selection = .{};
    defer selection.deinit();
    const models = [_]catalog.Model{ testModel("/models/alpha.gguf", "alpha"), testModel("/models/bravo.gguf", "bravo") };
    for (0..2) |i| {
        _ = try selection.request(gpa, models[i]);
        selection.apply();
    }
    const one = counting.allocated_bytes - counting.freed_bytes;
    for (0..50) |i| {
        _ = try selection.request(gpa, models[i % 2]);
        _ = try selection.request(gpa, models[i % 2]);
        try std.testing.expectEqual(2 * one, counting.allocated_bytes - counting.freed_bytes);
        selection.apply();
        try std.testing.expectEqual(one, counting.allocated_bytes - counting.freed_bytes);
    }
}

test "a selection that is handed over is freed once, by its new owner" {
    const gpa = std.testing.allocator;
    var old: Selection = .{};
    _ = try old.request(gpa, testModel("/models/first.gguf", "first"));
    old.apply();
    _ = try old.request(gpa, testModel("/models/second.gguf", "second"));
    const running = old.applied.?.model.path;

    var new = old.take();
    defer new.deinit();
    old.deinit();
    try std.testing.expect(old.current() == null);
    try expectModel("/models/second.gguf", "second", new.current());
    try std.testing.expectEqualStrings("/models/first.gguf", running);
}

/// Replace an applied and a requested model using `gpa`, checking that a
/// failure leaves both as they were.
fn replaceBoth(gpa: std.mem.Allocator) !void {
    var selection: Selection = .{};
    defer selection.deinit();
    _ = try selection.request(std.testing.allocator, testModel("/models/first.gguf", "first"));
    selection.apply();
    _ = try selection.request(std.testing.allocator, testModel("/models/second.gguf", "second"));
    _ = selection.request(gpa, testModel("/models/third.gguf", "third")) catch |err| {
        try expectModel("/models/first.gguf", "first", selection.applied.?.model);
        try expectModel("/models/second.gguf", "second", selection.requested.?.model);
        return err;
    };
    selection.apply();
    try expectModel("/models/third.gguf", "third", selection.applied.?.model);
}

test "a choice there is no memory for changes nothing" {
    const failing_allocator = @import("failing_allocator.zig");
    try failing_allocator.checkEach(replaceBoth, .{});
}
