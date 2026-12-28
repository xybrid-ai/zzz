//! Engine manifest discovery, precedence, and listing output.

const std = @import("std");
const manifest_mod = @import("engine_manifest.zig");
const tty = @import("tty.zig");

const Manifest = manifest_mod.Manifest;

const builtin_files = [_]struct { source: []const u8, text: []const u8 }{
    .{ .source = "builtin:zzz.toml", .text = @embedFile("engines/zzz.toml") },
    .{ .source = "builtin:llamacpp.toml", .text = @embedFile("engines/llamacpp.toml") },
    .{ .source = "builtin:llamacpp-depth.toml", .text = @embedFile("engines/llamacpp-depth.toml") },
};

pub const LoadOptions = struct {
    home: ?[]const u8 = null,
    config_home: ?[]const u8 = null,
    engine_dirs: []const []const u8 = &.{},
};

/// The built-in manifests, the user's, then those in `engine_dirs`, sorted by id;
/// of two with the same id the later one counts. The list, its strings and the
/// text of a `diagnostic` are `arena`'s. On an error the `diagnostic` names the
/// directory or the file it was met in, if it was in one.
pub fn load(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    options: LoadOptions,
    diagnostic: *manifest_mod.Diagnostic,
) ![]const Manifest {
    var manifests: std.ArrayListUnmanaged(Manifest) = .empty;
    const builtins = try loadBuiltins(arena, diagnostic);
    try manifests.appendSlice(arena, builtins);

    if (try defaultDirectory(gpa, options)) |path| {
        defer gpa.free(path);
        try loadDirectory(gpa, arena, io, path, false, &manifests, diagnostic);
    }
    for (options.engine_dirs) |path| {
        try loadDirectory(gpa, arena, io, path, true, &manifests, diagnostic);
    }
    sort(manifests.items);
    return manifests.toOwnedSlice(arena);
}

/// Say on stderr why `load` failed, with the `diagnostic` it filled in.
pub fn reportError(err: anyerror, diagnostic: manifest_mod.Diagnostic) void {
    if (err != error.InvalidManifest) {
        if (diagnostic.source.len == 0) return tty.diag("zzzbench: engine discovery failed: {s}\n", .{@errorName(err)});
        return tty.diag("zzzbench: cannot read engine manifests from {f}: {s}\n", .{ tty.safe(diagnostic.source), @errorName(err) });
    }
    const problem: std.fmt.Alt(manifest_mod.Diagnostic, writeManifestProblem) = .{ .data = diagnostic };
    tty.diag("zzzbench: invalid engine manifest {f}\n", .{problem});
}

/// `FILE:LINE: message (field)`, as far as each is known.
fn writeManifestProblem(diagnostic: manifest_mod.Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{f}", .{tty.safe(diagnostic.source)});
    if (diagnostic.line > 0) try writer.print(":{d}", .{diagnostic.line});
    try writer.print(": {s}", .{diagnostic.message()});
    if (diagnostic.field.len > 0) try writer.print(" ({f})", .{tty.safe(diagnostic.field)});
}

/// The manifests compiled in, `arena`'s as `load` returns them.
pub fn loadBuiltins(
    arena: std.mem.Allocator,
    diagnostic: *manifest_mod.Diagnostic,
) ![]const Manifest {
    var manifests: std.ArrayListUnmanaged(Manifest) = .empty;
    for (builtin_files) |file| {
        try manifests.append(
            arena,
            try manifest_mod.parse(arena, file.source, file.text, diagnostic),
        );
    }
    sort(manifests.items);
    return manifests.toOwnedSlice(arena);
}

/// The manifests in the directory at `path`, which has to be there if it is
/// `required`.
fn loadDirectory(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    required: bool,
    manifests: *std.ArrayListUnmanaged(Manifest),
    diagnostic: *manifest_mod.Diagnostic,
) !void {
    var directory = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return if (required) unreadable(arena, diagnostic, path, err) else {},
        else => return unreadable(arena, diagnostic, path, err),
    };
    defer directory.close(io);

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var iterator = directory.iterate();
    while (iterator.next(io) catch |err| return unreadable(arena, diagnostic, path, err)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
        const name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(name);
        try names.append(gpa, name);
    }
    std.mem.sort([]const u8, names.items, {}, lessThanText);

    for (names.items) |name| {
        const source = try std.fs.path.join(gpa, &.{ path, name });
        defer gpa.free(source);
        const text = std.Io.Dir.cwd().readFileAlloc(
            io,
            source,
            gpa,
            .limited(manifest_mod.manifest_bytes_max + 1),
        ) catch |err| switch (err) {
            error.StreamTooLong => {
                diagnostic.* = .{
                    .source = try arena.dupe(u8, source),
                    .line = 1,
                    .kind = .too_large,
                };
                return error.InvalidManifest;
            },
            else => return unreadable(arena, diagnostic, source, err),
        };
        defer gpa.free(text);
        const parsed = try manifest_mod.parse(arena, source, text, diagnostic);
        try put(arena, manifests, parsed);
    }
}

/// `err`, once `diagnostic` names the `source` it was met in.
fn unreadable(arena: std.mem.Allocator, diagnostic: *manifest_mod.Diagnostic, source: []const u8, err: anyerror) anyerror {
    diagnostic.* = .{ .source = try arena.dupe(u8, source) };
    return err;
}

fn defaultDirectory(
    gpa: std.mem.Allocator,
    options: LoadOptions,
) !?[]const u8 {
    if (options.config_home) |root| {
        return try std.fs.path.join(gpa, &.{ root, "zzzbench", "engines" });
    }
    if (options.home) |root| {
        return try std.fs.path.join(gpa, &.{ root, ".config", "zzzbench", "engines" });
    }
    return null;
}

fn put(
    arena: std.mem.Allocator,
    manifests: *std.ArrayListUnmanaged(Manifest),
    manifest: Manifest,
) !void {
    for (manifests.items) |*existing| {
        if (!std.mem.eql(u8, existing.id, manifest.id)) continue;
        existing.* = manifest;
        return;
    }
    try manifests.append(arena, manifest);
}

fn sort(manifests: []Manifest) void {
    std.mem.sort(Manifest, manifests, {}, struct {
        fn lessThan(_: void, left: Manifest, right: Manifest) bool {
            return std.mem.lessThan(u8, left.id, right.id);
        }
    }.lessThan);
}

fn lessThanText(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

pub fn writeTable(writer: *std.Io.Writer, manifests: []const Manifest) !void {
    // Columns sized for the longest built-in id and label, so a table
    // with every adapter loaded still lines up.
    try writer.writeAll(
        "ID              LABEL             PARSER              MODE       HOST  ANDROID  LINUX  SOURCE\n",
    );
    for (manifests) |manifest| {
        try writer.print("{s: <15} {f} {s: <19} {s: <10} {s: <5} {s: <8} {s: <6} {f}\n", .{
            manifest.id,
            tty.column(manifest.label, 17),
            manifest.parser.label(),
            @tagName(manifest.fidelity),
            yesNo(manifest.available(.host)),
            yesNo(manifest.available(.android)),
            yesNo(manifest.available(.linux)),
            tty.safe(manifest.source),
        });
    }
}

pub fn writeJson(writer: *std.Io.Writer, manifests: []const Manifest) !void {
    const Listing = struct {
        id: []const u8,
        label: []const u8,
        parser: []const u8,
        fidelity: []const u8,
        host: bool,
        android: bool,
        linux: bool,
        source: []const u8,
    };
    var escaper: tty.JsonEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{} };
    try json.beginArray();
    for (manifests) |manifest| {
        try tty.writeJson(&json, Listing{
            .id = manifest.id,
            .label = manifest.label,
            .parser = manifest.parser.label(),
            .fidelity = @tagName(manifest.fidelity),
            .host = manifest.available(.host),
            .android = manifest.available(.android),
            .linux = manifest.available(.linux),
            .source = manifest.source,
        });
    }
    try json.endArray();
    try writer.writeByte('\n');
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

test "embedded manifests load in deterministic id order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};

    const manifests = try loadBuiltins(arena_state.allocator(), &diagnostic);
    try std.testing.expectEqual(builtin_files.len, manifests.len);
    try std.testing.expectEqualStrings("llamacpp", manifests[0].id);
    try std.testing.expectEqualStrings("llamacpp-depth", manifests[1].id);
    try std.testing.expectEqualStrings("zzz", manifests[2].id);
    try std.testing.expectEqualStrings("builtin:llamacpp.toml", manifests[0].source);
    try std.testing.expect(manifests[0].available(.android));
    try std.testing.expect(manifests[2].available(.host));
}

test "a later manifest replaces an earlier id without changing sort order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: manifest_mod.Diagnostic = .{};

    const override = try manifest_mod.parse(arena, "/override/zzz.toml",
        \\schema = 1
        \\id = "zzz"
        \\label = "zzz local"
        \\parser = "zzz-binary"
        \\fidelity = "streaming"
        \\bin.host = "/tmp/zzz"
        \\argv = ["{bin}", "bench-run", "{model}", "--protocol", "1", "--report-binary"]
    , &diagnostic);
    var manifests: std.ArrayListUnmanaged(Manifest) = .empty;
    try manifests.appendSlice(arena, try loadBuiltins(arena, &diagnostic));
    try put(arena, &manifests, override);
    sort(manifests.items);

    // An override replaces its id in place; it never adds a row.
    try std.testing.expectEqual(builtin_files.len, manifests.items.len);
    try std.testing.expectEqualStrings("llamacpp", manifests.items[0].id);
    // `zzz` sorts last among the builtins, and an override keeps that
    // position rather than jumping the list.
    try std.testing.expectEqualStrings("zzz local", manifests.items[manifests.items.len - 1].label);
    try std.testing.expectEqualStrings("/override/zzz.toml", manifests.items[manifests.items.len - 1].source);
}

test "a manifest's label and path cannot drive the terminal from a listing, nor bend the table" {
    const text = "schema = 1\nid = \"extra\"\nlabel = \"\u{9b}2JExtra\\nzzz\"\n" ++
        \\parser = "zzz-binary"
        \\fidelity = "streaming"
        \\bin.host = "/tmp/extra"
        \\argv = ["{bin}", "{model}"]
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifest = try manifest_mod.parse(arena_state.allocator(), "/engines/\x1b[31mextra.toml", text, &diagnostic);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeTable(&writer, &.{manifest});
    try std.testing.expectEqualStrings(
        \\ID              LABEL             PARSER              MODE       HOST  ANDROID  LINUX  SOURCE
        \\extra           ?2JExtra?zzz      zzz-binary          streaming  yes   no       no     /engines/?[31mextra.toml
        \\
    , writer.buffered());
    writer.end = 0;
    try writeJson(&writer, &.{manifest});
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"label\":\"\\u009b2JExtra\\nzzz\"") != null);
}

test "a manifest that is not valid UTF-8 has strings in the JSON listing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifest = try manifest_mod.parse(arena_state.allocator(), "/engines/caf\xe9.toml", "schema = 1\n" ++
        "id = \"extra\"\nlabel = \"Caf\xe9\"\nparser = \"llama-bench-json\"\nfidelity = \"summary\"\n" ++
        "bin.host = \"/bench/extra\"\nargv = [\"{bin}\"]\n", &diagnostic);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeJson(&writer, &.{manifest});
    try std.testing.expectEqualStrings(
        "[{\"id\":\"extra\",\"label\":\"Caf\u{fffd}\",\"parser\":\"llama-bench-json\",\"fidelity\":\"summary\"," ++
            "\"host\":true,\"android\":false,\"linux\":false,\"source\":\"/engines/caf\u{fffd}.toml\"}]\n",
        writer.buffered(),
    );
}

test "JSON listing exposes parser platform availability and source" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifests = try loadBuiltins(arena_state.allocator(), &diagnostic);
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try writeJson(&writer, manifests);
    const output = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "\"id\":\"llamacpp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"parser\":\"zzz-binary\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"android\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"source\":\"builtin:zzz.toml\"") != null);
}

test "an explicit directory loads files in name order and overrides builtins" {
    var temporary_directory = std.testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    try temporary_directory.dir.writeFile(std.testing.io, .{
        .sub_path = "20-zzz.toml",
        .data =
        \\schema = 1
        \\id = "zzz"
        \\label = "zzz override"
        \\parser = "zzz-binary"
        \\fidelity = "streaming"
        \\bin.host = "/tmp/zzz"
        \\argv = ["{bin}", "bench-run", "{model}", "--protocol", "1", "--report-binary"]
        ,
    });
    try temporary_directory.dir.writeFile(std.testing.io, .{
        .sub_path = "10-extra.toml",
        .data =
        \\schema = 1
        \\id = "extra"
        \\label = "Extra"
        \\parser = "json-object"
        \\fidelity = "summary"
        \\bin.host = "/tmp/extra"
        \\metrics.prefill = "prefill"
        \\metrics.decode = "decode"
        \\argv = ["{bin}", "{model}"]
        ,
    });
    const path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{temporary_directory.sub_path},
    );
    defer std.testing.allocator.free(path);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifests = try load(
        std.testing.allocator,
        arena_state.allocator(),
        std.testing.io,
        .{ .engine_dirs = &.{path} },
        &diagnostic,
    );
    try std.testing.expectEqual(builtin_files.len + 1, manifests.len);
    try std.testing.expectEqualStrings("extra", manifests[0].id);
    try std.testing.expectEqualStrings("llamacpp", manifests[1].id);
    try std.testing.expectEqualStrings("zzz override", manifests[manifests.len - 1].label);
}

test "a failed file keeps its source and field diagnostic alive" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.writeFile(std.testing.io, .{
        .sub_path = "invalid-engine.toml",
        .data = @embedFile("testdata/invalid-engine.toml"),
    });
    const path = try directory.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);

    try std.testing.expectError(error.InvalidManifest, load(
        std.testing.allocator,
        arena_state.allocator(),
        std.testing.io,
        .{ .engine_dirs = &.{path} },
        &diagnostic,
    ));
    try std.testing.expectEqual(manifest_mod.Kind.unknown_field, diagnostic.kind);
    try std.testing.expectEqual(@as(u32, 7), diagnostic.line);
    try std.testing.expectEqualStrings("surprise", diagnostic.field);
    try std.testing.expect(std.mem.endsWith(
        u8,
        diagnostic.source,
        "invalid-engine.toml",
    ));
}

test "a directory or manifest that cannot be read is named; only the user's default one may be missing" {
    const failing_io = @import("failing_io.zig");
    const Stderr = @import("stand_in.zig").Stderr;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "extra.toml", .data = "" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const default: LoadOptions = .{ .config_home = "/config" };
    const Case = struct { io: std.Io, options: LoadOptions, failure: anyerror, said: []const u8 };
    for ([_]Case{
        .{
            .io = std.testing.io,
            .options = .{ .engine_dirs = &.{"/no-such\x1b[2J"} },
            .failure = error.FileNotFound,
            .said = "zzzbench: cannot read engine manifests from /no-such?[2J: FileNotFound\n",
        },
        .{
            .io = failing_io.openDir(error.AccessDenied),
            .options = default,
            .failure = error.AccessDenied,
            .said = "zzzbench: cannot read engine manifests from /config/zzzbench/engines: AccessDenied\n",
        },
        .{
            .io = failing_io.openFile(error.AccessDenied),
            .options = .{ .engine_dirs = &.{dir} },
            .failure = error.AccessDenied,
            .said = try std.fmt.allocPrint(arena, "zzzbench: cannot read engine manifests from {s}/extra.toml: AccessDenied\n", .{dir}),
        },
    }) |case| {
        var diagnostic: manifest_mod.Diagnostic = .{};
        try std.testing.expectError(case.failure, load(gpa, arena, case.io, case.options, &diagnostic));
        var stderr: Stderr = try .begin();
        defer stderr.deinit();
        reportError(case.failure, diagnostic);
        try std.testing.expectEqualStrings(case.said, try stderr.take());
    }
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifests = try load(gpa, arena, failing_io.openDir(error.FileNotFound), default, &diagnostic);
    try std.testing.expectEqual(builtin_files.len, manifests.len);
}

fn loadFrom(gpa: std.mem.Allocator, path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifests = try load(gpa, arena_state.allocator(), std.testing.io, .{ .engine_dirs = &.{path} }, &diagnostic);
    try std.testing.expectEqual(builtin_files.len + 2, manifests.len);
    try std.testing.expectEqualStrings("extra-one", manifests[0].id);
    try std.testing.expectEqualStrings("extra-two", manifests[1].id);
}

test "a directory that cannot be listed for want of memory frees the names it read" {
    const failing_allocator = @import("failing_allocator.zig");
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    inline for (.{ "one", "two" }) |name| {
        try directory.dir.writeFile(std.testing.io, .{
            .sub_path = name ++ ".toml",
            .data = "schema = 1\nid = \"extra-" ++ name ++ "\"\n" ++
                \\label = "Extra"
                \\parser = "json-object"
                \\fidelity = "summary"
                \\bin.host = "/tmp/extra"
                \\metrics.prefill = "prefill"
                \\metrics.decode = "decode"
                \\argv = ["{bin}", "{model}"]
            ,
        });
    }
    const path = try directory.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try failing_allocator.checkEach(loadFrom, .{path});
}
