//! Host-side GGUF discovery and header summaries for `zzzbench models` and
//! the live model picker. Scanning maps files read-only and parses metadata;
//! tensor payloads are never copied into process-private memory.

const std = @import("std");
const gguf_api = @import("gguf_metadata");
const proto = @import("proto");

const config_file = @import("config_file.zig");
const tty = @import("tty.zig");

pub const Source = enum {
    workspace,
    huggingface,
    config,

    /// What a listing calls it. Static.
    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .workspace => "workspace",
            .huggingface => "hf-cache",
            .config => "config",
        };
    }
};

/// One GGUF file. Its strings belong to the arena `scan` or `inspect` was given,
/// which every copy of the struct needs alive.
pub const Model = struct {
    path: []const u8,
    name: []const u8,
    quant: []const u8,
    architecture: []const u8,
    parameter_count: u64,
    size_bytes: u64,
    source: Source,

    /// Why it cannot be chosen; null when it can. Static.
    pub fn unavailableReason(self: Model) ?[]const u8 {
        if (std.mem.eql(u8, self.architecture, "bert") or std.mem.eql(u8, self.architecture, "nomic-bert")) {
            return "Embedding model — this benchmark measures text generation.";
        }
        // Runtime admission belongs to the supplied engine, not a compiled UI list.
        return null;
    }
};

pub const ScanOptions = struct {
    workspace_path: []const u8,
    home: ?[]const u8 = null,
    config_home: ?[]const u8 = null,
};

/// Every model under the workspace, the Hugging Face cache and the configured
/// directories, by name. A file that cannot be read or is no GGUF is left out,
/// and so is a directory that may not be read, which stderr names; running out
/// of memory or descriptors is an error. `arena` owns the list and
/// its strings; the work of finding them comes from `gpa` and is freed.
pub fn scan(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    options: ScanOptions,
) ![]Model {
    var models: std.ArrayListUnmanaged(Model) = .empty;
    defer models.deinit(gpa);
    // Resolved paths of everything already listed, each owned by the set.
    // Kept beside the models rather than inside them so the JSON contract
    // stays the path the operator can actually type.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var paths = seen.keyIterator();
        while (paths.next()) |path| gpa.free(path.*);
        seen.deinit(gpa);
    }

    const fixtures = try std.fs.path.join(gpa, &.{ options.workspace_path, "fixtures", "models" });
    defer gpa.free(fixtures);
    try scanRoot(gpa, arena, io, fixtures, .workspace, &models, &seen);

    if (options.home) |home| {
        const cache = try std.fs.path.join(gpa, &.{ home, ".cache", "huggingface", "hub" });
        defer gpa.free(cache);
        try scanRoot(gpa, arena, io, cache, .huggingface, &models, &seen);
    }

    const configured = try readConfiguredDirs(gpa, arena, io, options);
    for (configured) |path| try scanRoot(gpa, arena, io, path, .config, &models, &seen);

    std.sort.pdq(Model, models.items, {}, struct {
        fn lessThan(_: void, a: Model, b: Model) bool {
            // Case-insensitive: a lowercase repo name is not "after"
            // every capitalised one to a reader scanning the list.
            const by_name = std.ascii.orderIgnoreCase(a.name, b.name);
            if (by_name != .eq) return by_name == .lt;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return try arena.dupe(Model, models.items);
}

fn scanRoot(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    source: Source,
    models: *std.ArrayListUnmanaged(Model),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        error.AccessDenied, error.PermissionDenied => return reportUnreadable(root, "", err),
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    // The walker leaves the directories it is in open.
    defer while (walker.stack.items.len > 0) walker.leave(io);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            walker.enter(io, entry) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => reportUnreadable(root, entry.path, err),
                else => return err,
            };
            continue;
        }
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!endsWithGguf(entry.basename)) continue;
        const joined = try std.fs.path.join(gpa, &.{ root, entry.path });
        defer gpa.free(joined);
        // Dedupe on the resolved path so one blob reached through two
        // links is listed once, but keep the *walked* path: a
        // Hugging Face snapshot entry is a symlink named
        // `Sample-8B.gguf` pointing at a blob named after its SHA, and
        // the name is where both the display name and the quant tag
        // live. Symlinks open fine on every consumer of this path.
        var canonical_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const canonical_len = std.Io.Dir.cwd().realPathFile(io, joined, &canonical_buf) catch |err| switch (err) {
            error.Canceled,
            error.SystemResources,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            => |e| return e,
            else => continue,
        };
        const canonical = canonical_buf[0..canonical_len];
        if (seen.contains(canonical)) continue;
        // Unreadable, or not a GGUF: not a model to offer.
        const model = inspect(arena, joined, source) catch |err| switch (err) {
            error.OutOfMemory,
            error.Canceled,
            error.SystemResources,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            => |e| return e,
            else => continue,
        };
        try models.ensureUnusedCapacity(gpa, 1);
        try seen.ensureUnusedCapacity(gpa, 1);
        seen.putAssumeCapacityNoClobber(try gpa.dupe(u8, canonical), {});
        models.appendAssumeCapacity(model);
    }
}

/// `path` is under `root`, or empty for `root` itself.
fn reportUnreadable(root: []const u8, path: []const u8, err: anyerror) void {
    tty.diag("zzzbench: models in {f}{s}{f} are not listed: {s}\n", .{
        tty.safe(root),
        if (path.len > 0) "/" else "",
        tty.safe(path),
        @errorName(err),
    });
}

fn endsWithGguf(path: []const u8) bool {
    if (path.len < ".gguf".len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - ".gguf".len ..], ".gguf");
}

/// One GGUF, described from its path and header, which are copied into
/// `arena`; the file is closed again.
pub fn inspect(
    arena: std.mem.Allocator,
    path: []const u8,
    source: Source,
) !Model {
    const reader = try gguf_api.MmapReader.init(path);
    defer reader.deinit();
    const summary = try gguf_api.parse(reader.data);
    const architecture = summary.architecture;
    return .{
        .path = try arena.dupe(u8, path),
        // Filename, not `general.name`: it is the convention the probe
        // already puts in Hello, so the picker row and the title bar
        // agree after a selection — and repacked community GGUFs carry
        // a `general.name` that is a bare content hash.
        .name = try arena.dupe(u8, proto.deriveModelName(path)),
        .quant = try arena.dupe(u8, proto.quantFromPath(path) orelse summary.quant),
        .architecture = try arena.dupe(u8, architecture),
        .parameter_count = summary.parameters,
        .size_bytes = reader.data.len,
        .source = source,
    };
}

fn readConfiguredDirs(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    options: ScanOptions,
) ![][]const u8 {
    const text = try config_file.read(gpa, io, options.home, options.config_home) orelse return &.{};
    defer gpa.free(text);
    return parseModelDirs(arena, text, options.home);
}

/// What an error from `scan` says, for a diagnostic. One in config.toml is
/// named with the file and the key. The text is static, or `buf`'s.
pub fn describeError(buf: []u8, err: anyerror) []const u8 {
    const problem = config_file.describe(err);
    return switch (err) {
        error.ConfigTooLarge => std.fmt.bufPrint(buf, "config.toml is {s}", .{problem}),
        error.ConfigAccessDenied => std.fmt.bufPrint(buf, "config.toml cannot be read: {s}", .{problem}),
        error.ConfigListTooLong, error.InvalidConfig => std.fmt.bufPrint(buf, "model_dirs in config.toml: {s}", .{problem}),
        else => problem,
    } catch problem;
}

/// `model_dirs`, with `~` standing for `home`. The list and its paths are
/// `arena`'s.
fn parseModelDirs(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) ![][]const u8 {
    const paths = try config_file.stringArray(arena, text, "model_dirs");
    errdefer {
        for (paths) |path| arena.free(path);
        arena.free(paths);
    }
    for (paths) |*path| {
        const raw = path.*;
        if (std.mem.eql(u8, raw, "~")) {
            path.* = try arena.dupe(u8, home orelse return error.HomeUnavailable);
        } else if (std.mem.startsWith(u8, raw, "~/")) {
            const root = home orelse return error.HomeUnavailable;
            path.* = try std.fs.path.join(arena, &.{ root, raw[2..] });
        } else continue;
        arena.free(raw);
    }
    return paths;
}

pub const Match = union(enum) {
    /// Its strings are still those of the list that was searched.
    found: Model,
    /// More than one model answers to the name.
    ambiguous,
    none,
};

/// Pick the model `wanted` names, ignoring case: an exact path, else
/// the one model whose file name (with or without `.gguf`) or display
/// name it is, else the one model it is a prefix of.
///
/// Ambiguity is a miss, not a guess. `--model Example` with two
/// Example builds in the cache must not silently bench whichever
/// sorted first — a capture that picked the wrong model looks exactly
/// like one that picked the right one.
fn match(models: []const Model, wanted: []const u8) Match {
    for (models) |model| {
        if (std.mem.eql(u8, model.path, wanted)) return .{ .found = model };
    }
    // Different quantizations can share a derived name, so an exact
    // name must belong to exactly one file.
    const exact = unique(models, wanted, exactName) catch return .ambiguous;
    if (exact) |index| {
        const model = models[index];
        if (namesFile(model, wanted)) return .{ .found = model };
        // A display name derivation shortened can stand for other files
        // too. `Demo-1B-Q4_0` shows as `Demo-1B` but `Demo-1B-Q4_0-blue`
        // keeps its tag, so only one file has the exact name `Demo-1B`
        // while every one of them answers to it.
        for (models, 0..) |other, i| {
            if (i == index) continue;
            if (continues(other.name, wanted) or continues(fileStem(other.path), wanted)) return .ambiguous;
        }
        return .{ .found = model };
    }
    const prefixed = unique(models, wanted, prefixName) catch return .ambiguous;
    return if (prefixed) |index| .{ .found = models[index] } else .none;
}

/// The models an ambiguous `wanted` could mean, one to a line, and how to pick
/// one: for `{f}` in a message. Borrows both.
///
/// Paths come from the filesystem and go to a terminal, so they are
/// filtered like any text the bench did not write. They are written
/// whole: a long path is still one the operator can copy.
pub fn candidates(models: []const Model, wanted: []const u8) std.fmt.Alt(Candidates, writeCandidates) {
    return .{ .data = .{ .models = models, .wanted = wanted } };
}

const Candidates = struct {
    models: []const Model,
    wanted: []const u8,
};

fn writeCandidates(self: Candidates, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (self.models) |model| {
        if (!answersTo(model, self.wanted)) continue;
        try writer.print("  {f}\n", .{tty.safe(model.path)});
    }
    try writer.writeAll("  Pass a listed path or a unique file name to choose one.\n");
}

/// Whether `model` is one of the candidates `match` weighs for `wanted`.
fn answersTo(model: Model, wanted: []const u8) bool {
    return exactName(model, wanted) or prefixName(model, wanted);
}

fn unique(
    models: []const Model,
    wanted: []const u8,
    pred: fn (Model, []const u8) bool,
) error{Ambiguous}!?usize {
    var found: ?usize = null;
    for (models, 0..) |model, index| {
        if (!pred(model, wanted)) continue;
        if (found != null) return error.Ambiguous;
        found = index;
    }
    return found;
}

fn exactName(model: Model, wanted: []const u8) bool {
    return std.ascii.eqlIgnoreCase(model.name, wanted) or namesFile(model, wanted);
}

/// The file's name in full, so nothing derivation dropped is missing.
fn namesFile(model: Model, wanted: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.basename(model.path), wanted) or
        std.ascii.eqlIgnoreCase(fileStem(model.path), wanted);
}

fn prefixName(model: Model, wanted: []const u8) bool {
    return startsWithIgnoreCase(model.name, wanted) or startsWithIgnoreCase(fileStem(model.path), wanted);
}

/// `text` goes on past `wanted` at a word boundary. A letter or digit
/// would extend the last word instead: `Demo-10B` does not continue
/// `Demo-1`.
fn continues(text: []const u8, wanted: []const u8) bool {
    return text.len > wanted.len and startsWithIgnoreCase(text, wanted) and
        !std.ascii.isAlphanumeric(text[wanted.len]);
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// The file name without its `.gguf` extension.
fn fileStem(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    return if (endsWithGguf(name)) name[0 .. name.len - ".gguf".len] else name;
}

/// Pick the model `wanted` selects: a path to a catalogued file, with
/// relative paths read from `dir`, else a name (`match`).
///
/// A GGUF path to a file outside the catalogue selects nothing. Read as
/// a file name, it would pick a catalogued file that only shares it.
pub fn select(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    models: []const Model,
    wanted: []const u8,
) error{ OutOfMemory, Canceled }!Match {
    if (try matchPath(gpa, io, dir, models, wanted)) |model| return .{ .found = model };
    if (endsWithGguf(wanted)) {
        if (dir.access(io, wanted, .{})) |_| return .none else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        }
    }
    return match(models, wanted);
}

/// Find the catalogued model that *is* the file `wanted` points at.
///
/// Byte-comparing paths is not enough: the catalogue stores the path it
/// walked, rooted at the workspace or the Hugging Face cache, so a
/// perfectly ordinary `--model models/foo.gguf` would miss.
/// Both sides are resolved, which also makes a symlink and its target
/// the same answer. Null when `wanted` is not a path to a catalogued
/// file.
fn matchPath(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    models: []const Model,
    wanted: []const u8,
) error{ OutOfMemory, Canceled }!?Model {
    const target = dir.realPathFileAlloc(io, wanted, gpa) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    defer gpa.free(target);
    for (models) |model| {
        const candidate = dir.realPathFileAlloc(io, model.path, gpa) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        defer gpa.free(candidate);
        if (std.mem.eql(u8, candidate, target)) return model;
    }
    return null;
}

/// A catalogue entry named as `scan` names it, from the path alone.
fn testModel(path: []const u8) Model {
    return .{
        .path = path,
        .name = proto.deriveModelName(path),
        .quant = proto.quantFromPath(path) orelse "F16",
        .architecture = "llama",
        .parameter_count = 1,
        .size_bytes = 1,
        .source = .workspace,
    };
}

fn expectFound(models: []const Model, wanted: []const u8, path: []const u8) !void {
    try expectPicked(match(models, wanted), wanted, path);
}

fn expectPicked(result: Match, wanted: []const u8, path: []const u8) !void {
    switch (result) {
        .found => |model| try std.testing.expectEqualStrings(path, model.path),
        else => |other| {
            std.debug.print("'{s}' gave {t}, expected {s}\n", .{ wanted, other, path });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectAmbiguous(models: []const Model, wanted: []const u8) !void {
    switch (match(models, wanted)) {
        .ambiguous => {},
        .found => |model| {
            std.debug.print("'{s}' picked {s}, expected a refusal\n", .{ wanted, model.path });
            return error.TestUnexpectedResult;
        },
        .none => {
            std.debug.print("'{s}' matched nothing, expected a refusal\n", .{wanted});
            return error.TestUnexpectedResult;
        },
    }
}

test "an ambiguous --model is a miss rather than a guess" {
    const models = [_]Model{
        .{ .path = "/m/a.gguf", .name = "Example-0.8B", .quant = "Q4_K_M", .architecture = "qwen35", .parameter_count = 1, .size_bytes = 1, .source = .workspace },
        .{ .path = "/m/b.gguf", .name = "Example-27B", .quant = "Q4_0", .architecture = "qwen35", .parameter_count = 1, .size_bytes = 1, .source = .workspace },
        .{ .path = "/m/c.gguf", .name = "Sample-8B", .quant = "Q4_0", .architecture = "qwen3", .parameter_count = 1, .size_bytes = 1, .source = .huggingface },
    };
    // Exact path wins outright.
    try expectFound(&models, "/m/c.gguf", "/m/c.gguf");
    // Exact name, any case.
    try expectFound(&models, "sample-8b", "/m/c.gguf");
    // A unique prefix resolves.
    try expectFound(&models, "Samp", "/m/c.gguf");
    // A prefix matching two builds picks neither.
    try expectAmbiguous(&models, "Example");
    try std.testing.expect(match(&models, "nothing") == .none);
}

test "two builds sharing a derived name are ambiguous, not first-wins" {
    // These synthetic quantizations both present as `Sample-0.6B`.
    const models = [_]Model{
        testModel("/m/Sample-0.6B-Q4_0.gguf"),
        testModel("/m/Sample-0.6B-Q8_0.gguf"),
    };
    try expectAmbiguous(&models, "Sample-0.6B");
    // The path or the file name is how you say which one you meant.
    try expectFound(&models, "/m/Sample-0.6B-Q8_0.gguf", "/m/Sample-0.6B-Q8_0.gguf");
    try expectFound(&models, "Sample-0.6B-Q8_0", "/m/Sample-0.6B-Q8_0.gguf");
    try expectFound(&models, "Sample-0.6B-Q4_0.gguf", "/m/Sample-0.6B-Q4_0.gguf");
}

test "a short name its variants share is refused in every catalogue order" {
    // Derivation strips the trailing tag from the plain file only, so
    // the plain file alone has the exact display name `Demo-1B`.
    const plain = "/m/Demo-1B-Q4_0.gguf";
    const blue = "/m/Demo-1B-Q4_0-blue.gguf";
    const green = "/m/Demo-1B-Q4_0-green.gguf";
    try std.testing.expectEqualStrings("Demo-1B", proto.deriveModelName(plain));
    try std.testing.expectEqualStrings("Demo-1B-Q4_0-blue", proto.deriveModelName(blue));

    const paths = [_][]const u8{ plain, blue, green };
    const orders = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (orders) |order| {
        var models: [3]Model = undefined;
        for (order, 0..) |path_index, i| models[i] = testModel(paths[path_index]);

        for ([_][]const u8{ "Demo-1B", "demo-1b", "DEMO-1B", "Demo", "Demo-1B-Q4", "Demo-1B-Q4_0-" }) |wanted| {
            try expectAmbiguous(&models, wanted);
        }
        // Each file, the plain one included, by its name in full.
        try expectFound(&models, "Demo-1B-Q4_0", plain);
        try expectFound(&models, "Demo-1B-Q4_0.gguf", plain);
        try expectFound(&models, "demo-1b-q4_0.GGUF", plain);
        try expectFound(&models, "Demo-1B-Q4_0-blue", blue);
        try expectFound(&models, "Demo-1B-Q4_0-green.gguf", green);
        try expectFound(&models, "demo-1b-q4_0-GREEN", green);
        try expectFound(&models, "Demo-1B-Q4_0-b", blue);
        for (paths) |path| try expectFound(&models, path, path);

        // Every candidate is listed for the operator to choose from.
        for (models) |model| try std.testing.expect(answersTo(model, "Demo-1B"));
    }

    // One variant is enough, and it need not share the quantization.
    for ([_][]const u8{ blue, "/m/Demo-1B-Q8_0-blue.gguf" }) |variant| {
        const pair = [_]Model{ testModel(plain), testModel(variant) };
        const swapped = [_]Model{ pair[1], pair[0] };
        try expectAmbiguous(&pair, "Demo-1B");
        try expectAmbiguous(&swapped, "Demo-1B");
        try expectFound(&pair, "Demo-1B-Q4_0", plain);
        try expectFound(&swapped, "Demo-1B-Q4_0", plain);
    }
    const pair = [_]Model{ testModel(plain), testModel(blue) };
    try expectAmbiguous(&pair, "Demo-1B-Q4");
}

test "a file named in full is chosen, unless it shares that name" {
    // `Demo-1B` is the whole of one file's name and the display name of
    // the other, so it still picks neither.
    const models = [_]Model{ testModel("/m/Demo-1B.gguf"), testModel("/m/Demo-1B-Q4_0.gguf") };
    try expectAmbiguous(&models, "Demo-1B");
    try expectFound(&models, "Demo-1B.gguf", "/m/Demo-1B.gguf");
    try expectFound(&models, "Demo-1B-Q4_0", "/m/Demo-1B-Q4_0.gguf");

    // A name that no derivation shortened stays a full name beside
    // longer files that continue it.
    const longer = [_]Model{ testModel("/m/Demo-1B.gguf"), testModel("/m/Demo-1B-blue.gguf") };
    try expectFound(&longer, "Demo-1B", "/m/Demo-1B.gguf");
    try expectFound(&longer, "Demo-1B-blue", "/m/Demo-1B-blue.gguf");

    // The same file name in two directories takes a path.
    const copies = [_]Model{ testModel("/a/Demo-1B-Q4_0.gguf"), testModel("/b/Demo-1B-Q4_0.gguf") };
    try expectAmbiguous(&copies, "Demo-1B-Q4_0.gguf");
    try expectAmbiguous(&copies, "Demo-1B-Q4_0");
    try expectAmbiguous(&copies, "Demo-1B");
    try expectFound(&copies, "/b/Demo-1B-Q4_0.gguf", "/b/Demo-1B-Q4_0.gguf");
}

test "candidates are listed whole and filtered, however long their paths" {
    const gpa = std.testing.allocator;
    // Longer than any fixed diagnostic buffer, with multibyte text at
    // both ends and a filename that carries an escape and a newline.
    var long: std.ArrayListUnmanaged(u8) = .empty;
    defer long.deinit(gpa);
    try long.appendSlice(gpa, "/m\u{00e9}");
    for (0..40) |_| try long.appendSlice(gpa, "/directory-\u{5b57}-0123456789-abcdefghijklmnopqrstuvwxyz");
    try long.appendSlice(gpa, "/Demo-1B-Q4_0-\u{00e9}.gguf");
    try std.testing.expect(long.items.len > 2048);
    const hostile = "/m/Demo-1B-Q4_0-\x1b[2J\nred.gguf";
    const models = [_]Model{
        testModel("/m/Demo-1B-Q4_0.gguf"),
        testModel(long.items),
        testModel(hostile),
        testModel("/m/Other-1B-Q8_0.gguf"),
    };
    try expectAmbiguous(&models, "Demo-1B");

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print("{f}", .{candidates(&models, "Demo-1B")});
    const text = out.written();
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);

    var lines = std.mem.splitScalar(u8, text, '\n');
    try std.testing.expectEqualStrings("  /m/Demo-1B-Q4_0.gguf", lines.next().?);
    const listed = lines.next().?;
    try std.testing.expectEqualStrings("  ", listed[0..2]);
    try std.testing.expectEqualStrings(long.items, listed[2..]);
    try std.testing.expectEqualStrings("  /m/Demo-1B-Q4_0-?[2J?red.gguf", lines.next().?);
    try std.testing.expectEqualStrings("  Pass a listed path or a unique file name to choose one.", lines.next().?);
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expect(lines.next() == null);
}

test "a lone model and unrelated names still resolve by short name" {
    const lone = [_]Model{testModel("/m/Demo-1B-Q4_0.gguf")};
    try expectFound(&lone, "Demo-1B", "/m/Demo-1B-Q4_0.gguf");
    try expectFound(&lone, "demo", "/m/Demo-1B-Q4_0.gguf");
    const lone_variant = [_]Model{testModel("/m/Demo-1B-Q4_0-blue.gguf")};
    try expectFound(&lone_variant, "Demo-1B", "/m/Demo-1B-Q4_0-blue.gguf");

    // `Demo-10B` does not continue `Demo-1B`, nor `Demo-1`.
    const sizes = [_]Model{
        testModel("/m/Demo-1B-Q4_0.gguf"),
        testModel("/m/Demo-10B-Q4_0.gguf"),
        testModel("/m/Other-1B-Q8_0.gguf"),
    };
    try expectFound(&sizes, "Demo-1B", "/m/Demo-1B-Q4_0.gguf");
    try expectFound(&sizes, "demo-10b", "/m/Demo-10B-Q4_0.gguf");
    try expectFound(&sizes, "Other-1B", "/m/Other-1B-Q8_0.gguf");
    try expectAmbiguous(&sizes, "Demo-1");
    try std.testing.expect(!answersTo(sizes[2], "Demo-1B"));
    const short = [_]Model{ testModel("/m/Demo-1-Q4_0.gguf"), testModel("/m/Demo-10B-Q4_0.gguf") };
    try expectFound(&short, "Demo-1", "/m/Demo-1-Q4_0.gguf");
}

test "a path selects its file; a GGUF path outside the catalogue selects nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "catalogue");
    try tmp.dir.writeFile(io, .{ .sub_path = "catalogue/Demo-1B-Q4_0.gguf", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "catalogue/Demo-1B-Q4_0-blue.gguf", .data = "" });
    try tmp.dir.symLink(io, "catalogue/Demo-1B-Q4_0-blue.gguf", "link.gguf", .{});
    const plain = try tmp.dir.realPathFileAlloc(io, "catalogue/Demo-1B-Q4_0.gguf", gpa);
    defer gpa.free(plain);
    const blue = try tmp.dir.realPathFileAlloc(io, "catalogue/Demo-1B-Q4_0-blue.gguf", gpa);
    defer gpa.free(blue);
    const models = [_]Model{ testModel(plain), testModel(blue) };

    // Relative paths and symlinks resolve to the catalogued file.
    try expectPicked(try select(gpa, io, tmp.dir, &models, "catalogue/Demo-1B-Q4_0.gguf"), "relative", plain);
    try expectPicked(try select(gpa, io, tmp.dir, &models, "link.gguf"), "symlink", blue);
    try std.testing.expect(try select(gpa, io, tmp.dir, &models, "Demo-1B") == .ambiguous);
    try expectPicked(try select(gpa, io, tmp.dir, &models, "Demo-1B-Q4_0.gguf"), "file name", plain);

    // A copy outside the catalogue is the file this path names.
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = "" });
    try std.testing.expect(try select(gpa, io, tmp.dir, &models, "Demo-1B-Q4_0.gguf") == .none);
    try expectPicked(try select(gpa, io, tmp.dir, &models, "Demo-1B-Q4_0"), "stem", plain);
}

pub fn writeTable(writer: *std.Io.Writer, models: []const Model) !void {
    try writer.writeAll("NAME                         QUANT    ARCH             PARAMS       SIZE       SOURCE\n");
    for (models) |model| {
        try writer.print("{f} {s: <8} {f} {d: >12} {Bi: >10.2}  {s}\n", .{
            tty.column(model.name, 28),
            model.quant,
            tty.column(model.architecture, 16),
            model.parameter_count,
            model.size_bytes,
            model.source.label(),
        });
        try writer.print("  {f}\n", .{tty.safe(model.path)});
    }
}

pub fn writeJson(writer: *std.Io.Writer, models: []const Model) !void {
    var escaper: tty.JsonEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{} };
    try json.beginArray();
    for (models) |model| {
        try tty.writeJson(&json, model);
    }
    try json.endArray();
    try writer.writeByte('\n');
}

test "a commented-out sample does not become the config" {
    const paths = try parseModelDirs(std.testing.allocator,
        \\# zzzbench paths — uncomment and edit:
        \\# model_dirs = ["/example/one", "/example/two"]
        \\model_dirs = [
        \\  "/real/models",  # the one that counts
        \\]
    , null);
    defer std.testing.allocator.free(paths);
    defer for (paths) |path| std.testing.allocator.free(path);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("/real/models", paths[0]);
}

test "a config with only a commented key reads as no configured dirs" {
    const paths = try parseModelDirs(std.testing.allocator,
        \\# model_dirs = ["/example"]
    , null);
    defer std.testing.allocator.free(paths);
    try std.testing.expectEqual(@as(usize, 0), paths.len);
}

test "config model_dirs expands home and accepts multiline arrays" {
    const paths = try parseModelDirs(std.testing.allocator,
        \\# zzzbench paths
        \\model_dirs = [
        \\  "~/models",
        \\  "/Volumes/models"
        \\]
    , "/Users/tester");
    defer std.testing.allocator.free(paths);
    defer for (paths) |path| std.testing.allocator.free(path);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/Users/tester/models", paths[0]);
    try std.testing.expectEqualStrings("/Volumes/models", paths[1]);
}

test "model JSON keeps scriptable metadata and the absolute path" {
    const models = [_]Model{.{
        .path = "/models/qwen.gguf",
        .name = "Qwen",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    }};
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeJson(&writer, &models);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"path\":\"/models/qwen.gguf\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"parameter_count\":600000000") != null);
}

test "a model whose path or header is not valid UTF-8 has strings for them in the JSON" {
    const models = [_]Model{.{
        .path = "/models/caf\xe9.gguf",
        .name = "caf\xe9",
        .quant = "Q\xff",
        .architecture = "a\xff",
        .parameter_count = 1,
        .size_bytes = 2,
        .source = .config,
    }};
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeJson(&writer, &models);
    try std.testing.expectEqualStrings(
        "[{\"path\":\"/models/caf\u{fffd}.gguf\",\"name\":\"caf\u{fffd}\",\"quant\":\"Q\u{fffd}\",\"architecture\":\"a\u{fffd}\"," ++
            "\"parameter_count\":1,\"size_bytes\":2,\"source\":\"config\"}]\n",
        writer.buffered(),
    );
}

fn expandModelDirs(gpa: std.mem.Allocator) !void {
    const paths = try parseModelDirs(gpa, "model_dirs = [\"~/one\", \"/two\", \"~\"]\n", "/home/tester");
    defer {
        for (paths) |path| gpa.free(path);
        gpa.free(paths);
    }
    try std.testing.expectEqualStrings("/home/tester/one", paths[0]);
    try std.testing.expectEqualStrings("/home/tester", paths[2]);
}

test "model_dirs that cannot be expanded are freed" {
    const failing_allocator = @import("failing_allocator.zig");
    try failing_allocator.checkEach(expandModelDirs, .{});
    // The first entry is read, and the second has no home to expand to.
    try std.testing.expectError(error.HomeUnavailable, parseModelDirs(
        std.testing.allocator,
        "model_dirs = [\"/one\", \"~/two\"]\n",
        null,
    ));
}

test "a model_dirs or config.toml past its limit is refused by name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    try tmp.dir.createDirPath(io, "zzzbench");
    const options: ScanOptions = .{ .workspace_path = root, .home = null, .config_home = root };
    const entry = "\"/nonexistent-zzzbench\",";
    var buf: [128]u8 = undefined;
    inline for (.{
        .{ "model_dirs = [" ++ entry ** 257 ++ "]\n", error.ConfigListTooLong, "model_dirs in config.toml: more than 256 entries" },
        .{ "model_dirs = \"/models\"\n", error.InvalidConfig, "model_dirs in config.toml: not a list of plain strings" },
        .{ "#" ** (1024 * 1024 + 1), error.ConfigTooLarge, "config.toml is larger than 1024 KiB" },
    }) |case| {
        const text, const failure, const message = case;
        try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/config.toml", .data = text });
        try std.testing.expectError(failure, scan(gpa, arena_state.allocator(), io, options));
        try std.testing.expectEqualStrings(message, describeError(&buf, failure));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/config.toml", .data = "model_dirs = [" ++ entry ** 256 ++ "]\n" });
    try std.testing.expectEqual(@as(usize, 0), (try scan(gpa, arena_state.allocator(), io, options)).len);
    try std.testing.expectEqualStrings("SystemResources", describeError(&buf, error.SystemResources));
    try std.testing.expectEqualStrings("config.toml cannot be read: access denied", describeError(&buf, error.ConfigAccessDenied));
}

/// The smallest GGUF: version 3, no tensors, no metadata.
const empty_gguf = "GGUF" ++ "\x03\x00\x00\x00" ++ "\x00" ** 16;

fn scanFixtures(gpa: std.mem.Allocator, root: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const models = try scan(gpa, arena_state.allocator(), std.testing.io, .{ .workspace_path = root, .home = root });
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("Demo-1B", models[0].name);
    try std.testing.expectEqualStrings("Q4_0", models[0].quant);
    try std.testing.expectEqual(@as(u64, empty_gguf.len), models[0].size_bytes);
    try std.testing.expectEqualStrings("Demo-2B", models[1].name);
    try std.testing.expectEqual(Source.config, models[1].source);
}

test "a scan that runs out of memory fails rather than list fewer models" {
    const failing_allocator = @import("failing_allocator.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fixtures/models");
    try tmp.dir.createDirPath(io, "more");
    try tmp.dir.createDirPath(io, ".config/zzzbench");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixtures/models/Demo-1B-Q4_0.gguf", .data = empty_gguf });
    // Files that are not models are skipped, as is a second link to one. That
    // is under the later root: within one, the first name the system lists wins.
    try tmp.dir.writeFile(io, .{ .sub_path = "fixtures/models/truncated.gguf", .data = empty_gguf[0 .. empty_gguf.len - 1] });
    try tmp.dir.symLink(io, "nowhere.gguf", "fixtures/models/dangling.gguf", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "more/Demo-2B-Q8_0.gguf", .data = empty_gguf });
    try tmp.dir.symLink(io, "../fixtures/models/Demo-1B-Q4_0.gguf", "more/again.gguf", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/zzzbench/config.toml", .data = "model_dirs = [\"~/more\"]\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try failing_allocator.checkEach(scanFixtures, .{root});
}

test "a scan this machine has no room to finish fails rather than list fewer models" {
    const failing_io = @import("failing_io.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fixtures/models");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixtures/models/Demo-1B-Q4_0.gguf", .data = empty_gguf });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: ScanOptions = .{ .workspace_path = root };

    inline for (.{ error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded }) |failure| {
        try std.testing.expectError(failure, scan(std.testing.allocator, arena, failing_io.realPath(failure), options));
    }
    // A file that is only unreadable is left out, as one that is no model.
    try std.testing.expectEqual(0, (try scan(std.testing.allocator, arena, failing_io.realPath(error.AccessDenied), options)).len);
}

test "a directory that may not be read is named, and the models beside it are listed" {
    const failing_io = @import("failing_io.zig");
    const stand_in = @import("stand_in.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fixtures/models/shared/private");
    try tmp.dir.writeFile(io, .{ .sub_path = "fixtures/models/shared/private/Demo-1B-Q4_0.gguf", .data = empty_gguf });
    try tmp.dir.writeFile(io, .{ .sub_path = "fixtures/models/shared/Demo-2B-Q4_0.gguf", .data = empty_gguf });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: ScanOptions = .{ .workspace_path = root };

    inline for (.{ .{ "private", "/shared/private", 1 }, .{ "models", "", 0 } }) |case| {
        const name, const under, const listed = case;
        var stderr: stand_in.Stderr = try .begin();
        defer stderr.deinit();
        const models = try scan(std.testing.allocator, arena, failing_io.openDirNamed(name, error.AccessDenied), options);
        const expected = try std.fmt.allocPrint(arena, "zzzbench: models in {s}/fixtures/models{s} are not listed: AccessDenied\n", .{ root, under });
        try std.testing.expectEqualStrings(expected, try stderr.take());
        try std.testing.expectEqual(@as(usize, listed), models.len);
    }

    // A scan that ends two directories down closes them.
    const descriptors = try stand_in.openDescriptors();
    try std.testing.expectError(error.SystemResources, scan(std.testing.allocator, arena, failing_io.openDirNamed("private", error.SystemResources), options));
    try std.testing.expectEqual(descriptors, try stand_in.openDescriptors());
}

fn selectByPath(gpa: std.mem.Allocator, dir: std.Io.Dir, models: []const Model) !void {
    try expectPicked(try select(gpa, std.testing.io, dir, models, "./Demo-1B-Q4_0.gguf"), "relative", models[0].path);
}

test "a path that cannot be resolved for want of memory is not an unknown model" {
    const failing_allocator = @import("failing_allocator.zig");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo-1B-Q4_0.gguf", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "Demo-1B-Q4_0.gguf", gpa);
    defer gpa.free(path);
    const models = [_]Model{testModel(path)};
    try failing_allocator.checkEach(selectByPath, .{ tmp.dir, @as([]const Model, &models) });
    const failing_io = @import("failing_io.zig");
    try std.testing.expectError(error.Canceled, select(gpa, failing_io.realPath(error.Canceled), tmp.dir, &models, "Demo-1B-Q4_0.gguf"));
    try std.testing.expectError(error.Canceled, select(gpa, failing_io.access(error.Canceled), tmp.dir, &models, "elsewhere.gguf"));
}

const Listed = struct { name: []const u8, path: []const u8, source: Source };

/// What `scan` lists, worked out the plainest way: every root in turn, a file
/// kept unless one before it resolves to the same path, then an insertion sort
/// by name and path. `arena` owns the result.
fn referenceList(arena: std.mem.Allocator, roots: []const struct { []const u8, Source }) ![]const Listed {
    const io = std.testing.io;
    var listed: std.ArrayListUnmanaged(Listed) = .empty;
    var resolved: std.ArrayListUnmanaged([]const u8) = .empty;
    for (roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(io, root[0], .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        next_file: while (try walker.next(io)) |entry| {
            if (!std.ascii.endsWithIgnoreCase(entry.basename, ".gguf")) continue;
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root[0], entry.path });
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch continue;
            if (!std.mem.eql(u8, text, empty_gguf)) continue;
            const canonical = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
            for (resolved.items) |other| if (std.mem.eql(u8, other, canonical)) continue :next_file;
            try resolved.append(arena, canonical);
            const model: Listed = .{ .name = proto.deriveModelName(path), .path = path, .source = root[1] };
            var at: usize = 0;
            while (at < listed.items.len) : (at += 1) {
                const other = listed.items[at];
                const order = std.ascii.orderIgnoreCase(model.name, other.name);
                if (order == .lt or (order == .eq and std.mem.order(u8, model.path, other.path) == .lt)) break;
            }
            try listed.insert(arena, at, model);
        }
    }
    return listed.items;
}

test "a file reached by many links is listed once, by the name first walked, in name order" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const hub = ".cache/huggingface/hub/models--example";
    for ([_][]const u8{ "fixtures/models/nested", hub ++ "/blobs", hub ++ "/snapshots/1", hub ++ "/snapshots/2", "more", ".config/zzzbench" }) |path| {
        try tmp.dir.createDirPath(io, path);
    }
    // Each blob is reached from both snapshots, every second one from a
    // configured directory too, and every third from the workspace first.
    var buf: [2][128]u8 = undefined;
    for (0..40) |i| {
        const blob = try std.fmt.bufPrint(&buf[0], hub ++ "/blobs/{x:0>12}", .{i * 0x9e3779b1});
        try tmp.dir.writeFile(io, .{ .sub_path = blob, .data = empty_gguf });
        const target = try tmp.dir.realPathFileAlloc(io, blob, arena);
        const name = if (i % 4 == 0) "demo" else "Demo";
        for ([_][]const u8{ "1", "2" }) |snapshot| {
            try tmp.dir.symLink(io, target, try std.fmt.bufPrint(&buf[1], hub ++ "/snapshots/{s}/{s}-{d}B-Q4_0.gguf", .{ snapshot, name, i }), .{});
        }
        if (i % 2 == 0) try tmp.dir.symLink(io, target, try std.fmt.bufPrint(&buf[1], "more/Again-{d}B-Q8_0.gguf", .{i}), .{});
        if (i % 3 == 0) try tmp.dir.symLink(io, target, try std.fmt.bufPrint(&buf[1], "fixtures/models/nested/Work-{d}B-F16.GGUF", .{i}), .{});
    }
    // Two files that share a name are two models.
    try tmp.dir.writeFile(io, .{ .sub_path = "more/Demo-1B-Q4_0.gguf", .data = empty_gguf });
    try tmp.dir.writeFile(io, .{ .sub_path = "more/not-a-model.gguf", .data = "GGUF" });
    try tmp.dir.symLink(io, "nowhere.gguf", "more/dangling.gguf", .{});
    try tmp.dir.symLink(io, "../fixtures", "more/directory.gguf", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/zzzbench/config.toml", .data = "model_dirs = [\"~/more\"]\n" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const models = try scan(gpa, arena, io, .{ .workspace_path = root, .home = root });
    const expected = try referenceList(arena, &.{
        .{ try std.fs.path.join(arena, &.{ root, "fixtures", "models" }), .workspace },
        .{ try std.fs.path.join(arena, &.{ root, ".cache", "huggingface", "hub" }), .huggingface },
        .{ try std.fs.path.join(arena, &.{ root, "more" }), .config },
    });
    try std.testing.expectEqual(@as(usize, 41), models.len);
    try std.testing.expectEqual(expected.len, models.len);
    for (expected, models) |want, model| {
        try std.testing.expectEqualStrings(want.path, model.path);
        try std.testing.expectEqualStrings(want.name, model.name);
        try std.testing.expectEqual(want.source, model.source);
    }
}

test "one blob linked from two roots is listed under the first root's name, not the blob's" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const hub = ".cache/huggingface/hub";
    for ([_][]const u8{ "fixtures/models", hub }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = hub ++ "/0123abcd", .data = empty_gguf });
    try tmp.dir.symLink(io, "../../" ++ hub ++ "/0123abcd", "fixtures/models/Sample-8B-Q4_0.gguf", .{});
    try tmp.dir.symLink(io, "0123abcd", hub ++ "/Other-1B-Q8_0.gguf", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const models = try scan(gpa, arena, io, .{ .workspace_path = root, .home = root });
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("Sample-8B", models[0].name);
    try std.testing.expectEqualStrings("Q4_0", models[0].quant);
    try std.testing.expectEqual(Source.workspace, models[0].source);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ root, "fixtures", "models", "Sample-8B-Q4_0.gguf" }),
        models[0].path,
    );
}

test "a file name cannot drive the terminal from a model listing, nor bend the table" {
    const model: Model = .{
        .path = "/models/Demo\x1b[2J\nDemo.gguf",
        .name = "Demo\x1b[2J\nDemo",
        .quant = "Q4_0",
        .architecture = "ll\u{9b}ama",
        .parameter_count = 1000,
        .size_bytes = 2048,
        .source = .config,
    };
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeTable(&writer, &.{model});
    try std.testing.expectEqualStrings(
        \\NAME                         QUANT    ARCH             PARAMS       SIZE       SOURCE
        \\Demo?[2J?Demo                Q4_0     ll?ama                   1000    2.00KiB  config
        \\  /models/Demo?[2J?Demo.gguf
        \\
    , writer.buffered());
    writer.end = 0;
    try writeJson(&writer, &.{model});
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"architecture\":\"ll\\u009bama\"") != null);
}
