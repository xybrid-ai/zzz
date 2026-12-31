//! Repository rules that neither the compiler nor `zig fmt` enforces.
//!
//! Zig compiles lazily, so a file nothing imports, or a test file no test
//! root lists, is silently skipped rather than reported. These tests make
//! both visible, hold the documents to the tree they describe, and keep the
//! conventions of CONTRIBUTING.md that a program can decide. `zig build test`
//! runs them from the repository root.
//!
//! The sources are read with the compiler's own parser and tokenizer, so a
//! comment, a string and a test are never taken for the code of the bench.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("tidy_options");

const Ast = std.zig.Ast;
const io = std.testing.io;

/// Where sources and public text live. Generated trees are skipped wherever
/// they appear, including inside `tests/consumer/`.
const scanned_dirs = [_][]const u8{ ".github", "docs", "runtime", "shared", "tests", "tools" };
const source_dirs = [_][]const u8{ "shared", "tools" };
const skipped_dirs = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg" };
const text_extensions = [_][]const u8{ ".zig", ".zon", ".md", ".yml", ".yaml", ".toml", ".json", ".sh", ".txt" };

test "the compiler matches the pinned .zigversion" {
    const pinned = try std.Io.Dir.cwd().readFileAlloc(io, ".zigversion", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(pinned);
    const want = std.mem.trim(u8, pinned, " \t\r\n");
    if (!std.mem.eql(u8, want, builtin.zig_version_string)) {
        std.debug.print("tidy: .zigversion pins Zig {s}; this compiler is {s}\n", .{ want, builtin.zig_version_string });
        return error.ZigVersionMismatch;
    }
}

test "every Zig file is reachable from a build root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var reached: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.appendSlice(arena, options.roots);
    while (queue.pop()) |path| {
        if ((try reached.getOrPut(arena, path)).found_existing) continue;
        try queue.appendSlice(arena, try relativeImports(arena, path, try readText(arena, path)));
    }

    var unreachable_count: usize = 0;
    for (try listFiles(arena, &source_dirs, &.{".zig"})) |path| {
        if (reached.contains(path)) continue;
        std.debug.print("tidy: {s} is not imported from any build root; import or delete it\n", .{path});
        unreachable_count += 1;
    }
    if (unreachable_count > 0) return error.UnreachableSource;
}

test "every file with tests is listed by a test root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A test block runs only when its file belongs to the tested module and
    // is referenced from the test root, so registration is one import away.
    var registered: std.StringHashMapUnmanaged(void) = .empty;
    for (options.test_roots) |root| {
        try registered.put(arena, root, {});
        for (try relativeImports(arena, root, try readText(arena, root))) |path| {
            try registered.put(arena, path, {});
        }
    }

    var unlisted: usize = 0;
    for (try listFiles(arena, &source_dirs, &.{".zig"})) |path| {
        if (registered.contains(path) or !hasTests(try arena.dupeZ(u8, try readText(arena, path)))) continue;
        std.debug.print("tidy: tests in {s} never run; add it to tools/zzzbench/tests.zig or a test root\n", .{path});
        unlisted += 1;
    }
    if (unlisted > 0) return error.UnlistedTests;
}

test "every engine manifest is built in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const registry = "tools/zzzbench/engine_registry.zig";
    const text = try readText(arena, registry);
    var report: Report = .{ .arena = arena };
    for (try listFiles(arena, &.{"tools/zzzbench/engines"}, &.{".toml"})) |path| {
        const embedded = try std.fmt.allocPrint(arena, "@embedFile(\"{s}\")", .{path["tools/zzzbench/".len..]});
        if (std.mem.indexOf(u8, text, embedded) == null) try report.add(path, 1, "nothing loads this manifest; add it to builtin_files in {s}", .{registry});
    }
    try report.expectEmpty();
}

test "tidy follows an import, and not one in a comment or a string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const imports = try relativeImports(arena_state.allocator(), "tools/app/ui/a.zig",
        \\// @import("comment.zig")
        \\const std = @import("std");
        \\const text = "@import(\"string.zig\")";
        \\const Store = @import("../store.zig").Store;
        \\const beside = @import("b.zig");
    );
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "tools/app/store.zig", "tools/app/ui/b.zig" }), imports);
}

test "documented build steps exist" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const command = "zig" ++ " build ";
    var missing: usize = 0;
    for (try textFiles(arena)) |path| {
        const text = try readText(arena, path);
        var cursor: usize = 0;
        while (std.mem.indexOfPos(u8, text, cursor, command)) |at| {
            const start = at + command.len;
            var end = start;
            while (end < text.len and isStepChar(text[end])) end += 1;
            cursor = end;
            // Options (`-D...`) and prose continue the default install step.
            const step = text[start..end];
            if (step.len == 0 or !std.ascii.isLower(step[0])) continue;
            if (isStep(step)) continue;
            std.debug.print("tidy: {s}:{d}: `zig build {s}` is not a build step; correct the command, or declare the step\n", .{ path, lineOf(text, at), step });
            missing += 1;
        }
    }
    if (missing > 0) return error.UnknownBuildStep;
}

fn isStep(name: []const u8) bool {
    for (options.steps) |step| {
        if (std.mem.eql(u8, step, name)) return true;
    }
    return false;
}

fn isStepChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn hasTests(source: [:0]const u8) bool {
    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) switch (tokenizer.next().tag) {
        .keyword_test => return true,
        .eof => return false,
        else => {},
    };
}

test "tidy sees a test whatever it is named by, and not one in a comment or a string" {
    for ([_][:0]const u8{ "test \"a\" {}", "test {}", "test greeting {}", "const A = struct { test {} };" }) |source| {
        try std.testing.expect(hasTests(source));
    }
    try std.testing.expect(!hasTests("// test {}\nconst text = \"test {}\";\nconst testing = 1;"));
}

/// Repository-relative paths of the `.zig` files `from` imports by path. An
/// import in a comment or in a string is none.
fn relativeImports(arena: std.mem.Allocator, from: []const u8, source: []const u8) ![]const []const u8 {
    const terminated = try arena.dupeZ(u8, source);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var imports: std.ArrayList([]const u8) = .empty;
    var previous: [2][]const u8 = @splat("");
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return imports.items;
        const text = source[token.loc.start..token.loc.end];
        if (token.tag == .string_literal and std.mem.eql(u8, previous[0], "@import") and std.mem.endsWith(u8, text, ".zig\"")) {
            const dir = std.fs.path.dirnamePosix(from) orelse ".";
            try imports.append(arena, try std.fs.path.resolvePosix(arena, &.{ dir, text[1 .. text.len - 1] }));
        }
        previous = .{ previous[1], text };
    }
}

fn textFiles(arena: std.mem.Allocator) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try files.appendSlice(arena, try listFiles(arena, &scanned_dirs, &text_extensions));

    var root = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var entries = root.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !isText(entry.name)) continue;
        try files.append(arena, try arena.dupe(u8, entry.name));
    }
    return files.items;
}

fn isText(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".zigversion")) return true;
    for (text_extensions) |extension| {
        if (std.mem.endsWith(u8, name, extension)) return true;
    }
    return false;
}

/// Files under `dirs` whose names end in one of `extensions`, as
/// repository-relative POSIX paths.
fn listFiles(arena: std.mem.Allocator, dirs: []const []const u8, extensions: []const []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (dirs) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer dir.close(io);
        var walker = try dir.walkSelectively(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            switch (entry.kind) {
                .directory => if (!isSkipped(entry.basename)) try walker.enter(io, entry),
                .file => for (extensions) |extension| {
                    if (!std.mem.endsWith(u8, entry.basename, extension)) continue;
                    try files.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.path }));
                    break;
                },
                else => {},
            }
        }
    }
    return files.items;
}

fn isSkipped(name: []const u8) bool {
    for (skipped_dirs) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

fn readText(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024));
}

fn lineOf(text: []const u8, offset: usize) usize {
    return std.mem.count(u8, text[0..offset], "\n") + 1;
}

test "tidy requires exact environment table entries with descriptions" {
    const source =
        \\// environ.get("ZZZBENCH_COMMENT")
        \\const a = environ.get (
        \\    "ZZZBENCH_FOO"
        \\);
        \\const b = std.c.getenv("CUSTOM_SETTING");
        \\const key = "ZZZBENCH_INDIRECT";
        \\const c = env.get(key);
        \\const d = env.getAlloc(allocator, "XDG_STATE_HOME");
    ;
    const docs =
        \\Example: `ZZZBENCH_FOO`
        \\| `ZZZBENCH_FOO_EXTRA` | Not the same variable |
        \\| `CUSTOM_SETTING` | |
        \\| `ZZZBENCH_INDIRECT` | Used by the app |
        \\| `XDG_STATE_HOME` | State directory |
    ;
    try std.testing.expectEqual(@as(usize, 2), try undocumentedEnvironmentCount(std.testing.allocator, source, docs, null));
    try std.testing.expectEqual(@as(usize, 0), try undocumentedEnvironmentCount(std.testing.allocator, source, docs ++ "\n| `ZZZBENCH_FOO` | Feature setting |\n| `CUSTOM_SETTING` | Custom setting |\n", null));
}

test "configuration environment variables are documented" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readText(arena, "docs/installation.md");
    var violations: usize = 0;
    for (try applicationFiles(arena)) |path| {
        violations += try undocumentedEnvironmentCount(arena, try readText(arena, path), docs, path);
    }
    if (violations != 0) return error.UndocumentedEnvironmentVariable;
}

fn applicationFiles(arena: std.mem.Allocator) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (try listFiles(arena, &source_dirs, &.{".zig"})) |path| {
        // Tidy's own fixtures deliberately contain undocumented keys.
        if (!std.mem.eql(u8, path, "tools/tidy.zig")) try files.append(arena, path);
    }
    try files.appendSlice(arena, &.{ "build.zig", "build_support.zig", "build.zig.zon" });
    return files.items;
}

fn documentedEnvironment(docs: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, docs, '\n');
    while (lines.next()) |line| {
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, line, " \t\r"), '|');
        if (cells.first().len != 0) continue;
        const key = std.mem.trim(u8, cells.next() orelse continue, " \t");
        if (key.len != name.len + 2 or key[0] != '`' or key[key.len - 1] != '`') continue;
        if (!std.mem.eql(u8, key[1 .. key.len - 1], name)) continue;
        const description = std.mem.trim(u8, cells.next() orelse continue, " \t");
        if (description.len > 0) return true;
    }
    return false;
}

fn environmentName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return false;
    for (name) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

/// Recognize conventional environment receivers and fully qualified std APIs.
/// Other maps can use the same method names without defining configuration.
fn environmentReader(tokens: [5][]const u8) bool {
    if (!std.mem.eql(u8, tokens[3], ".")) return false;
    const receiver = tokens[2];
    const method = tokens[4];
    for ([_][]const u8{ "env", "environ", "environ_map" }) |name| {
        if (!std.mem.eql(u8, receiver, name)) continue;
        for ([_][]const u8{ "get", "getPosix", "getAlloc", "contains" }) |reader| {
            if (std.mem.eql(u8, method, reader)) return true;
        }
    }
    if (!std.mem.eql(u8, tokens[0], "std") or !std.mem.eql(u8, tokens[1], ".")) return false;
    if (std.mem.eql(u8, receiver, "c")) return std.mem.eql(u8, method, "getenv");
    if (!std.mem.eql(u8, receiver, "process")) return false;
    return std.mem.eql(u8, method, "getEnvVarOwned") or std.mem.eql(u8, method, "hasEnvVarConstant");
}

/// Prefix literals also catch keys passed via constants or helper functions.
/// This is a lexical guard, not data-flow analysis of computed variable names.
fn undocumentedEnvironmentCount(allocator: std.mem.Allocator, source: []const u8, docs: []const u8, path: ?[]const u8) !usize {
    const terminated = try allocator.dupeZ(u8, source);
    defer allocator.free(terminated);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var count: usize = 0;
    var previous: [5][]const u8 = @splat("");
    var in_reader = false;
    while (true) {
        const token = tokenizer.next();
        const text = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => break,
            .doc_comment, .container_doc_comment => continue,
            .l_paren => in_reader = environmentReader(previous),
            .r_paren, .semicolon, .l_brace, .r_brace => in_reader = false,
            .string_literal => {
                const name = try std.zig.string_literal.parseAlloc(allocator, text);
                defer allocator.free(name);
                const prefixed = std.mem.startsWith(u8, name, "ZZZBENCH_") or std.mem.startsWith(u8, name, "XDG_");
                if ((prefixed or in_reader) and environmentName(name) and !documentedEnvironment(docs, name)) {
                    count += 1;
                    if (path) |p| std.debug.print("tidy: {s}:{d}: document {s} with a description in docs/installation.md's environment table\n", .{ p, lineOf(source, token.loc.start), name });
                }
            },
            else => {},
        }
        std.mem.copyForwards([]const u8, previous[0..4], previous[1..5]);
        previous[4] = text;
    }
    return count;
}

test "tidy distinguishes environment receivers from ordinary lookups" {
    const source =
        \\const a = headers.get("CONTENT_TYPE");
        \\const b = registry.get("BACKEND");
        \\const c = cache.getAlloc(allocator, "CACHE_KEY");
        \\const d = parser.getPosix("FORMAT");
        \\const e = api.getenv("SERVICE_NAME");
    ;
    try std.testing.expectEqual(@as(usize, 0), try undocumentedEnvironmentCount(std.testing.allocator, source, "", null));
    const environment =
        \\const a = environ.get("FIRST_SETTING");
        \\const b = init.environ_map . get // reader
        \\    ("SECOND_SETTING");
        \\const c = init.minimal.environ.getPosix("THIRD_SETTING");
        \\const d = env.getAlloc(allocator, "FOURTH_SETTING");
        \\const e = std.c.getenv("FIFTH_SETTING");
        \\const f = std.process.getEnvVarOwned(allocator, "SIXTH_SETTING");
    ;
    try std.testing.expectEqual(@as(usize, 6), try undocumentedEnvironmentCount(std.testing.allocator, environment, "", null));
}

/// One Zig file, parsed once for all the checks that read it.
const Source = struct {
    path: []const u8,
    ast: Ast,

    fn parse(arena: std.mem.Allocator, path: []const u8, text: []const u8) !Source {
        const source: Source = .{ .path = path, .ast = try Ast.parse(arena, try arena.dupeZ(u8, text), .zig) };
        if (source.ast.errors.len == 0) return source;
        std.debug.print("{s}", .{try source.firstError(arena)});
        return error.SourceDoesNotParse;
    }

    /// The compiler reports one too, but only in a file it was given.
    fn firstError(self: *const Source, arena: std.mem.Allocator) ![]const u8 {
        const found = self.ast.errors[0];
        var line: std.Io.Writer.Allocating = .init(arena);
        try line.writer.print("tidy: {s}:{d}: ", .{ self.path, lineOf(self.ast.source, self.ast.tokenStart(found.token)) });
        try self.ast.renderError(found, &line.writer);
        try line.writer.writeAll("; correct it\n");
        return line.written();
    }

    /// The text of `node`, if it is a single token.
    fn word(self: *const Source, node: Ast.Node.Index) []const u8 {
        const token = self.ast.firstToken(node);
        return if (token == self.ast.lastToken(node)) self.ast.tokenSlice(token) else "";
    }

    /// The tokens that precede `token`, nearest first, are `expected`.
    fn follows(self: *const Source, token: Ast.TokenIndex, expected: []const []const u8) bool {
        if (token < expected.len) return false;
        for (expected, 1..) |text, back| {
            if (!std.mem.eql(u8, self.ast.tokenSlice(token - @as(u32, @intCast(back))), text)) return false;
        }
        return true;
    }
};

/// What the checks found: a line for each finding that names the place and
/// says what to do there.
const Report = struct {
    arena: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    fn add(self: *Report, path: []const u8, line: usize, comptime fmt: []const u8, args: anytype) !void {
        try self.text.print(self.arena, "tidy: {s}:{d}: " ++ fmt ++ "\n", .{ path, line } ++ args);
    }

    fn addAt(self: *Report, source: *const Source, token: Ast.TokenIndex, comptime fmt: []const u8, args: anytype) !void {
        try self.add(source.path, lineOf(source.ast.source, source.ast.tokenStart(token)), fmt, args);
    }

    fn expectEmpty(self: *const Report) !void {
        if (self.text.items.len == 0) return;
        std.debug.print("{s}", .{self.text.items});
        return error.ConventionBroken;
    }
};

/// Every Zig file of the repository, and nothing generated.
fn parseSources(arena: std.mem.Allocator) ![]const Source {
    var sources: std.ArrayList(Source) = .empty;
    const paths = try listFiles(arena, &.{ "shared", "tests", "tools" }, &.{".zig"});
    for ([_][]const []const u8{ paths, &.{ "build.zig", "build_support.zig" } }) |group| {
        for (group) |path| try sources.append(arena, try .parse(arena, path, try readText(arena, path)));
    }
    return sources.items;
}

fn findSource(sources: []const Source, path: []const u8) ?*const Source {
    for (sources) |*source| if (std.mem.eql(u8, source.path, path)) return source;
    return null;
}

test "the sources keep the conventions a program can decide" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sources = try parseSources(arena);
    var report: Report = .{ .arena = arena };
    for (sources) |*source| {
        if (isApplication(source.path)) {
            try checkTerminal(&report, source);
            try checkExits(&report, source);
        }
        try checkNames(&report, source);
        try checkImports(&report, sources, source);
    }
    for (exported_interfaces) |path| {
        try checkLayouts(&report, findSource(sources, path) orelse return error.ExportedInterfaceMissing);
    }
    try checkVisibility(&report, sources);
    try report.expectEmpty();
}

/// The modules other packages import: `b.addModule` in `build_support.zig`.
const exported_interfaces = [_][]const u8{ "shared/proto.zig", "shared/engine_contract.zig" };

/// Compiled into the bench: `shared/` too, but not this file.
fn isApplication(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "tools/zzzbench/") or std.mem.startsWith(u8, path, "shared/");
}

/// The declarations that may reach stdout or stderr without `tty.zig`. None is
/// the bench talking to whoever runs it: the bench reads and filters the
/// stderr of ssh's askpass program and of a login's first step, the stdout of
/// the SSH check's worker is a protocol, and recap-bars is a program that
/// `zig run` starts.
const terminal_writers = [_][2][]const u8{
    .{ "tools/zzzbench/ssh_askpass.zig", "run" },
    .{ "tools/zzzbench/ssh_login.zig", "terminalTrampoline" },
    .{ "tools/zzzbench/ssh_check_worker.zig", "line" },
    .{ "shared/recap_bars.zig", "main" },
    .{ "shared/recap_bars.zig", "run" },
};

fn checkTerminal(report: *Report, source: *const Source) !void {
    if (std.mem.eql(u8, source.path, "tools/zzzbench/tty.zig")) return;
    const decls = source.ast.rootDecls();
    const units: Units = try .init(report.arena, source);
    for (source.ast.tokens.items(.tag), 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tag != .identifier or !reachesTerminal(source, token)) continue;
        const owner = rootDeclAt(source, token) orelse continue;
        if (units.for_tests.isSet(units.of[token])) continue;
        const name = declName(source, decls[owner]);
        for (terminal_writers) |writer| {
            if (std.mem.eql(u8, writer[0], source.path) and std.mem.eql(u8, writer[1], name)) break;
        } else try report.addAt(source, token, "{s} reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig", .{name});
    }
}

/// Whether the identifier `token` is a way to either stream: the descriptor's
/// name, the file, or a function of std that writes there. Asking whether the
/// descriptor is a terminal is not.
fn reachesTerminal(source: *const Source, token: Ast.TokenIndex) bool {
    const text = source.ast.tokenSlice(token);
    if (std.mem.eql(u8, text, "STDOUT_FILENO") or std.mem.eql(u8, text, "STDERR_FILENO")) {
        return !source.follows(token, &.{ ".", "posix", ".", "std", "(", "isatty" });
    }
    if (std.mem.eql(u8, text, "stdout") or std.mem.eql(u8, text, "stderr")) {
        if (token < 2 or source.ast.tokenTag(token + 1) != .l_paren or source.ast.tokenTag(token - 1) != .period) return false;
        return switch (source.ast.tokenTag(token - 2)) {
            // `File.stdout()`, but not a method of something else.
            .identifier => std.mem.eql(u8, source.ast.tokenSlice(token - 2), "File"),
            .r_paren, .r_bracket, .r_brace, .question_mark, .period_asterisk => false,
            // `.stdout()`, where a file is expected.
            else => true,
        };
    }
    if (std.mem.eql(u8, text, "log") or std.mem.eql(u8, text, "Progress")) {
        return source.follows(token, &.{ ".", "std" }) or source.follows(token, &.{ ".", ")", "\"std\"", "(", "@import" });
    }
    if (std.mem.eql(u8, text, "fatal")) return source.follows(token, &.{ ".", "process" });
    const writes = std.mem.eql(u8, text, "print") or std.mem.eql(u8, text, "lockStderr") or std.mem.startsWith(u8, text, "dump");
    return writes and source.follows(token, &.{ ".", "debug" });
}

/// The declarations that may end the process where they stand. Each runs before
/// the bench has opened anything, in a process that is ssh's askpass program or
/// a login's first step.
const process_enders = [_][2][]const u8{
    .{ "tools/zzzbench/ssh_askpass.zig", "run" },
    .{ "tools/zzzbench/ssh_login.zig", "terminalTrampoline" },
};

/// `std.process.exit` skips every `defer` on the way out, and with them the
/// end of the ssh sessions, which then stay behind on the operator's computer.
fn checkExits(report: *Report, source: *const Source) !void {
    const decls = source.ast.rootDecls();
    for (source.ast.tokens.items(.tag), 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tag != .identifier or !std.mem.eql(u8, source.ast.tokenSlice(token), "exit")) continue;
        if (!source.follows(token, &.{ ".", "process" })) continue;
        const name = declName(source, decls[rootDeclAt(source, token) orelse continue]);
        for (process_enders) |ender| {
            if (std.mem.eql(u8, ender[0], source.path) and std.mem.eql(u8, ender[1], name)) break;
        } else try report.addAt(source, token, "{s} ends the process without closing what is open; return a status to main", .{name});
    }
}

/// Which of the file's own declarations `token` is part of, by index.
fn rootDeclAt(source: *const Source, token: Ast.TokenIndex) ?usize {
    for (source.ast.rootDecls(), 0..) |decl, index| {
        if (source.ast.firstToken(decl) <= token and token <= source.ast.lastToken(decl)) return index;
    }
    return null;
}

/// A file in the parts that are for tests or not: its own declarations, and
/// each function and test inside one.
const Units = struct {
    /// For each token, the innermost part it is in; `none` outside of any.
    of: []const u32,
    /// The tests, what names `std.testing`, what is in or names one of these,
    /// and a declaration that is private and named by nothing else. A test
    /// beside the functions of a container says nothing about them.
    for_tests: std.DynamicBitSetUnmanaged,

    const none = std.math.maxInt(u32);

    fn init(arena: std.mem.Allocator, source: *const Source) !Units {
        const Unit = struct {
            node: Ast.Node.Index,
            first: Ast.TokenIndex,
            last: Ast.TokenIndex,
            is_root: bool,

            fn startsBefore(_: void, a: @This(), b: @This()) bool {
                return if (a.first == b.first) a.last > b.last else a.first < b.first;
            }
        };
        const ast = &source.ast;
        var units: std.ArrayList(Unit) = .empty;
        for (0..ast.nodes.len) |index| {
            const node: Ast.Node.Index = @enumFromInt(index);
            const is_root = std.mem.indexOfScalar(Ast.Node.Index, ast.rootDecls(), node) != null;
            if (!is_root and ast.nodeTag(node) != .fn_decl and ast.nodeTag(node) != .test_decl) continue;
            try units.append(arena, .{ .node = node, .first = ast.firstToken(node), .last = ast.lastToken(node), .is_root = is_root });
        }
        std.mem.sort(Unit, units.items, {}, Unit.startsBefore);

        // What is inside another comes after it, and takes its tokens over.
        const of = try arena.alloc(u32, ast.tokens.len);
        @memset(of, none);
        const parents = try arena.alloc(u32, units.items.len);
        var by_name: std.StringHashMapUnmanaged(u32) = .empty;
        for (units.items, parents, 0..) |unit, *parent, index| {
            parent.* = of[unit.first];
            @memset(of[unit.first .. unit.last + 1], @intCast(index));
            if (unit.is_root) if (declNameToken(source, unit.node)) |token| try by_name.put(arena, ast.tokenSlice(token), @intCast(index));
        }

        var for_tests: std.DynamicBitSetUnmanaged = try .initEmpty(arena, units.items.len);
        var uses: std.ArrayList(struct { user: u32, used: u32 }) = .empty;
        for (units.items, 0..) |unit, index| if (ast.nodeTag(unit.node) == .test_decl) for_tests.set(index);
        for (of, 0..) |user, index| {
            const token: Ast.TokenIndex = @intCast(index);
            if (user == none or ast.tokenTag(token) != .identifier) continue;
            const name = ast.tokenSlice(token);
            if (std.mem.eql(u8, name, "testing")) for_tests.set(user);
            if (token > 0 and ast.tokenTag(token - 1) == .period) continue;
            const used = by_name.get(name) orelse continue;
            // Not its own name.
            if (token < units.items[used].first or token > units.items[used].last) try uses.append(arena, .{ .user = user, .used = used });
        }

        const Users = struct { all: usize = 0, others: usize = 0 };
        const users = try arena.alloc(Users, units.items.len);
        var marked: usize = 0;
        while (marked != for_tests.count()) {
            marked = for_tests.count();
            @memset(users, .{});
            for (uses.items) |use| {
                if (for_tests.isSet(use.used)) for_tests.set(use.user);
                users[use.used].all += 1;
                if (!for_tests.isSet(use.user)) users[use.used].others += 1;
            }
            for (units.items, parents, users, 0..) |unit, parent, used_by, index| {
                const private = unit.is_root and ast.tokenTag(unit.first) != .keyword_pub;
                if (private and used_by.all > 0 and used_by.others == 0) for_tests.set(index);
                if (parent != none and for_tests.isSet(parent)) for_tests.set(index);
            }
        }
        return .{ .of = of, .for_tests = for_tests };
    }
};

/// The name `decl` declares; empty for a test, a field or a comptime block.
fn declName(source: *const Source, decl: Ast.Node.Index) []const u8 {
    return source.ast.tokenSlice(declNameToken(source, decl) orelse return "");
}

fn declNameToken(source: *const Source, decl: Ast.Node.Index) ?Ast.TokenIndex {
    var buf: [1]Ast.Node.Index = undefined;
    if (source.ast.fullFnProto(&buf, decl)) |proto| return proto.name_token;
    return if (source.ast.fullVarDecl(decl)) |variable| variable.ast.mut_token + 1 else null;
}

fn checkNames(report: *Report, source: *const Source) !void {
    for (0..source.ast.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        switch (source.ast.nodeTag(node)) {
            .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                var buf: [1]Ast.Node.Index = undefined;
                const proto = source.ast.fullFnProto(&buf, node).?;
                const token = proto.name_token orelse continue;
                // Its name is the C library's to choose.
                if (proto.extern_export_inline_token) |linkage| if (source.ast.tokenTag(linkage) == .keyword_extern) continue;
                const name = source.ast.tokenSlice(token);
                const returned = if (proto.ast.return_type.unwrap()) |type_node| source.word(type_node) else "";
                if (std.mem.eql(u8, returned, "type")) {
                    if (!isPascalCase(name)) try report.addAt(source, token, "function {s} returns a type; name it in PascalCase", .{name});
                } else if (!isCamelCase(name)) {
                    try report.addAt(source, token, "name the function {s} in camelCase", .{name});
                }
            },
            .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {
                const variable = source.ast.fullVarDecl(node).?;
                const value = variable.ast.init_node.unwrap() orelse continue;
                const token = variable.ast.mut_token + 1;
                const name = source.ast.tokenSlice(token);
                if (isType(source, value) and !isPascalCase(name)) {
                    try report.addAt(source, token, "name the type {s} in PascalCase", .{name});
                }
            },
            else => {},
        }
    }
}

/// Whether `node` can only be a type. A struct without fields may be a
/// namespace, which is named as a value is.
fn isType(source: *const Source, node: Ast.Node.Index) bool {
    return switch (source.ast.nodeTag(node)) {
        .error_set_decl, .merge_error_sets, .optional_type, .array_type, .array_type_sentinel => true,
        .ptr_type, .ptr_type_aligned, .ptr_type_bit_range, .ptr_type_sentinel => true,
        .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => true,
        else => isContainer(source, node) and !isFieldlessStruct(source, node),
    };
}

fn isContainer(source: *const Source, node: Ast.Node.Index) bool {
    var buf: [2]Ast.Node.Index = undefined;
    return source.ast.fullContainerDecl(&buf, node) != null;
}

fn isFieldlessStruct(source: *const Source, node: Ast.Node.Index) bool {
    var buf: [2]Ast.Node.Index = undefined;
    const container = source.ast.fullContainerDecl(&buf, node) orelse return false;
    if (source.ast.tokenTag(container.ast.main_token) != .keyword_struct) return false;
    for (container.ast.members) |member| if (source.ast.nodeTag(member).isContainerField()) return false;
    return true;
}

/// A quoted name, `@"..."`, is somebody else's.
fn isCamelCase(name: []const u8) bool {
    return name[0] == '@' or (std.ascii.isLower(name[0]) and std.mem.indexOfScalar(u8, name, '_') == null);
}

fn isPascalCase(name: []const u8) bool {
    return name[0] == '@' or (std.ascii.isUpper(name[0]) and std.mem.indexOfScalar(u8, name, '_') == null);
}

/// A function or value is read through the name of its file, which says where
/// it comes from. Modules that are not files of this repository are left
/// alone: std, tuiz, and the build options, which are values. So is what a
/// function keeps for its own use, once the file has a name.
fn checkImports(report: *Report, sources: []const Source, source: *const Source) !void {
    const ast = &source.ast;
    var members: std.DynamicBitSetUnmanaged = try .initEmpty(report.arena, ast.nodes.len);
    for (ast.rootDecls()) |decl| members.set(@intFromEnum(decl));
    for (0..ast.nodes.len) |index| {
        var buf: [2]Ast.Node.Index = undefined;
        const container = ast.fullContainerDecl(&buf, @enumFromInt(index)) orelse continue;
        for (container.ast.members) |member| members.set(@intFromEnum(member));
    }
    for (0..ast.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const variable = ast.fullVarDecl(node) orelse continue;
        const value = bareValue(source, variable.ast.init_node.unwrap() orelse continue);
        if (ast.nodeTag(value) != .field_access) continue;
        const member = ast.tokenSlice(ast.nodeData(value).node_and_token[1]);
        if (isPascalCase(member)) continue;
        var origin = value;
        var depth: usize = 0;
        while (ast.nodeTag(origin) == .field_access) : (depth += 1) origin = ast.nodeData(origin).node_and_token[0];
        const module = importedModule(source, origin) orelse module: {
            // `pub` offers another file's declaration as this one's own.
            if (variable.visib_token != null) continue;
            if (!members.isSet(index)) continue;
            const file = rootDeclNamed(source, source.word(origin)) orelse continue;
            const imported = (ast.fullVarDecl(file) orelse continue).ast.init_node.unwrap() orelse continue;
            break :module importedModule(source, imported) orelse continue;
        };
        const target = try importedSource(report.arena, sources, source, module) orelse continue;
        if (depth == 1 and isNamespace(target, member)) continue;
        try report.addAt(source, variable.ast.mut_token + 1, "{s} is pulled out of {s}; import the file and name {s} through it", .{ member, target.path, member });
    }
}

/// `node` without the parentheses around it, or an `&`.
fn bareValue(source: *const Source, node: Ast.Node.Index) Ast.Node.Index {
    var value = node;
    while (true) value = switch (source.ast.nodeTag(value)) {
        .grouped_expression => source.ast.nodeData(value).node_and_token[0],
        .address_of => source.ast.nodeData(value).node,
        else => return value,
    };
}

/// The name in quotes, when `node` is an `@import`.
fn importedModule(source: *const Source, node: Ast.Node.Index) ?[]const u8 {
    if (!std.mem.eql(u8, source.ast.tokenSlice(source.ast.nodeMainToken(node)), "@import")) return null;
    var buf: [2]Ast.Node.Index = undefined;
    const params = source.ast.builtinCallParams(&buf, node) orelse return null;
    return if (params.len == 1) std.mem.trim(u8, source.word(params[0]), "\"") else null;
}

fn importedSource(arena: std.mem.Allocator, sources: []const Source, from: *const Source, module: []const u8) !?*const Source {
    const path = if (std.mem.endsWith(u8, module, ".zig"))
        try std.fs.path.resolvePosix(arena, &.{ std.fs.path.dirnamePosix(from.path) orelse ".", module })
    else
        try std.fmt.allocPrint(arena, "shared/{s}.zig", .{module});
    return findSource(sources, path);
}

fn rootDeclNamed(source: *const Source, name: []const u8) ?Ast.Node.Index {
    for (source.ast.rootDecls()) |decl| if (std.mem.eql(u8, declName(source, decl), name)) return decl;
    return null;
}

fn isNamespace(source: *const Source, name: []const u8) bool {
    const decl = rootDeclNamed(source, name) orelse return false;
    const value = (source.ast.fullVarDecl(decl) orelse return false).ast.init_node.unwrap() orelse return false;
    return importedModule(source, value) != null or isFieldlessStruct(source, value);
}

/// Both sides of an exported interface are built apart, so a layout that
/// moves has to stop the build of the side it moves on.
fn checkLayouts(report: *Report, source: *const Source) !void {
    var pinned: std.StringHashMapUnmanaged(void) = .empty;
    for (source.ast.rootDecls()) |decl| {
        if (source.ast.nodeTag(decl) != .@"comptime") continue;
        for (source.ast.firstToken(decl)..source.ast.lastToken(decl)) |index| {
            if (try pinnedAt(report.arena, source, @intCast(index))) |name| try pinned.put(report.arena, name, {});
        }
    }
    for (0..source.ast.nodes.len) |index| {
        const node: Ast.Node.Index = @enumFromInt(index);
        const token = source.ast.nodeMainToken(node);
        if (!isContainer(source, node) or token == 0 or source.ast.tokenTag(token - 1) != .keyword_extern) continue;
        const name = try containerName(report.arena, source, node) orelse {
            try report.addAt(source, token, "give this extern {s} a name in the file, and pin its size", .{source.ast.tokenSlice(token)});
            continue;
        };
        if (pinned.contains(name)) continue;
        try report.addAt(source, token, "pin the size of {s}: comptime {{ std.debug.assert(@sizeOf({s}) == N); }}", .{ name, name });
    }
}

/// `Name`, where `token` is the `@sizeOf` of `assert(@sizeOf(Name) == N)` and
/// `N` is a number, or the name of one in this file. Anything else could be
/// the compiler's own size again, which every layout has.
fn pinnedAt(arena: std.mem.Allocator, source: *const Source, token: Ast.TokenIndex) !?[]const u8 {
    if (!std.mem.eql(u8, source.ast.tokenSlice(token), "@sizeOf") or !source.follows(token, &.{ "(", "assert" })) return null;
    var next = token + 2;
    const name = try textUntil(arena, source, &next, .r_paren);
    if (source.ast.tokenTag(next + 1) != .equal_equal) return null;
    next += 2;
    if (source.ast.tokenTag(next) == .number_literal) return if (source.ast.tokenTag(next + 1) == .r_paren) name else null;
    const size = try textUntil(arena, source, &next, .r_paren);
    return if (isNumber(source, source.ast.rootDecls(), size)) name else null;
}

/// The tokens from `next` on, joined, up to the first with the tag `end`, where
/// `next` is left.
fn textUntil(arena: std.mem.Allocator, source: *const Source, next: *Ast.TokenIndex, end: std.zig.Token.Tag) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    while (source.ast.tokenTag(next.*) != end) : (next.* += 1) try text.appendSlice(arena, source.ast.tokenSlice(next.*));
    return text.items;
}

/// Whether `path`, as in `Frame.header_bytes`, is declared among `members` as a
/// number.
fn isNumber(source: *const Source, members: []const Ast.Node.Index, path: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    for (members) |member| {
        if (!std.mem.eql(u8, declName(source, member), path[0..dot])) continue;
        const value = (source.ast.fullVarDecl(member) orelse return false).ast.init_node.unwrap() orelse return false;
        if (dot == path.len) return source.ast.nodeTag(value) == .number_literal;
        var buf: [2]Ast.Node.Index = undefined;
        const container = source.ast.fullContainerDecl(&buf, value) orelse return false;
        return isNumber(source, container.ast.members, path[dot + 1 ..]);
    }
    return false;
}

/// `Outer.Inner`, as the file itself would write it; null for a container that
/// is not a declaration of the file or of another container.
fn containerName(arena: std.mem.Allocator, source: *const Source, node: Ast.Node.Index) !?[]const u8 {
    return containerNameAmong(arena, source, source.ast.rootDecls(), node);
}

fn containerNameAmong(arena: std.mem.Allocator, source: *const Source, members: []const Ast.Node.Index, node: Ast.Node.Index) !?[]const u8 {
    for (members) |member| {
        const value = (source.ast.fullVarDecl(member) orelse continue).ast.init_node.unwrap() orelse continue;
        if (value == node) return declName(source, member);
        var buf: [2]Ast.Node.Index = undefined;
        const outer = source.ast.fullContainerDecl(&buf, value) orelse continue;
        const inner = try containerNameAmong(arena, source, outer.ast.members, node) orelse continue;
        return try std.fmt.allocPrint(arena, "{s}.{s}", .{ declName(source, member), inner });
    }
    return null;
}

/// Declarations nothing has to name: std and the compiler look for them, in the
/// root of a program or in a type they are given, and only when they are `pub`.
/// Without it a type is printed or parsed the usual way, and nobody is told.
const looked_up_names = [_][]const u8{
    "main",   "build",         "panic",     "std_options",
    "format", "jsonStringify", "jsonParse", "jsonParseFromValue",
    "hash",   "eql",           "lessThan",  "swap",
};

/// A function or value is `pub` for another file that uses it. Judged by name:
/// one whose name some other file uses for something else is not noticed.
/// Types are left alone, since a public signature may carry one nobody names.
fn checkVisibility(report: *Report, sources: []const Source) !void {
    // Where each name is used; null for more than one file.
    var users: std.StringHashMapUnmanaged(?*const Source) = .empty;
    for (sources) |*source| for (source.ast.tokens.items(.tag), 0..) |tag, index| {
        if (tag != .identifier) continue;
        const entry = try users.getOrPut(report.arena, source.ast.tokenSlice(@intCast(index)));
        if (!entry.found_existing) entry.value_ptr.* = source else if (entry.value_ptr.* != source) entry.value_ptr.* = null;
    };
    for (sources) |*source| {
        for (exported_interfaces) |path| {
            if (std.mem.eql(u8, source.path, path)) break;
        } else for (0..source.ast.nodes.len) |index| {
            const node: Ast.Node.Index = @enumFromInt(index);
            // Its prototype is a node of its own.
            if (source.ast.nodeTag(node) == .fn_decl) continue;
            const token = declNameToken(source, node) orelse continue;
            if (source.ast.tokenTag(source.ast.firstToken(node)) != .keyword_pub) continue;
            const name = source.ast.tokenSlice(token);
            if (isPascalCase(name) or users.get(name).? == null) continue;
            for (looked_up_names) |looked_up| {
                if (std.mem.eql(u8, looked_up, name)) break;
            } else try report.addAt(source, token, "no other file uses {s}; drop its `pub`", .{name});
        }
    }
}

test "every repository path the documents name exists, and the source map is whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const files = try repositoryFiles(arena);
    var report: Report = .{ .arena = arena };
    for (files) |path| {
        // Markdown the application writes names what it wrote beside it.
        if (!std.mem.endsWith(u8, path, ".md") or std.mem.indexOf(u8, path, "/testdata/") != null) continue;
        try checkPaths(&report, files, path, try readText(arena, path));
    }
    try checkSourceMap(&report, files, "docs/architecture.md", try readText(arena, "docs/architecture.md"));
    try report.expectEmpty();
}

/// Everything there but what is generated, whatever it is.
fn repositoryFiles(arena: std.mem.Allocator) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try files.appendSlice(arena, try listFiles(arena, &(scanned_dirs ++ .{ ".agents", "assets" }), &.{""}));
    var root = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var entries = root.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory and !isSkipped(entry.name)) try files.append(arena, try arena.dupe(u8, entry.name));
    }
    return files.items;
}

/// The code spans and link targets of a Markdown text, in order. Fenced blocks
/// are left out: what is in them is a command or a sample.
const Mentions = struct {
    text: []const u8,
    cursor: usize = 0,

    const Mention = struct { text: []const u8, at: usize, is_link: bool };

    fn next(self: *Mentions) ?Mention {
        while (std.mem.indexOfAnyPos(u8, self.text, self.cursor, "`]")) |at| {
            if (self.text[at] == ']') {
                self.cursor = at + 1;
                if (!std.mem.startsWith(u8, self.text[at..], "](")) continue;
                const end = std.mem.indexOfAnyPos(u8, self.text, at, ")\n") orelse return null;
                self.cursor = end;
                return .{ .text = self.text[at + 2 .. end], .at = at, .is_link = true };
            }
            const opening = std.mem.indexOfNonePos(u8, self.text, at, "`") orelse return null;
            const fence = self.text[at..opening];
            const paragraph_end = std.mem.indexOfPos(u8, self.text, at, "\n\n") orelse self.text.len;
            const closing = std.mem.indexOfPos(u8, self.text, opening, fence) orelse return null;
            self.cursor = closing + fence.len;
            if (fence.len >= 3) continue;
            // An odd backtick is only a backtick.
            if (closing > paragraph_end) self.cursor = opening else return .{ .text = self.text[opening..closing], .at = at, .is_link = false };
        }
        return null;
    }
};

fn checkPaths(report: *Report, files: []const []const u8, document: []const u8, text: []const u8) !void {
    const dir = std.fs.path.dirnamePosix(document) orelse ".";
    var mentions: Mentions = .{ .text = text };
    while (mentions.next()) |mention| {
        const line = lineOf(text, mention.at);
        if (mention.is_link) {
            const target = linkedPath(mention.text);
            if (target.len == 0) continue;
            if (exists(files, try std.fs.path.resolvePosix(report.arena, &.{ dir, target }))) continue;
            try report.add(document, line, "the link to {s} leads nowhere; correct it", .{target});
        } else {
            if (!isRepositoryPath(files, mention.text)) continue;
            const beside = try std.fs.path.resolvePosix(report.arena, &.{ dir, mention.text });
            if (exists(files, mention.text) or exists(files, beside) or endsAnyFile(files, mention.text)) continue;
            try report.add(document, line, "there is no {s}; correct the path", .{mention.text});
        }
    }
}

/// The path in what a link has between its parentheses, without a title, the
/// `<` and `>` it may stand in, or a heading; empty when it leads elsewhere.
fn linkedPath(link: []const u8) []const u8 {
    const text = std.mem.trim(u8, link, " ");
    const target = if (std.mem.startsWith(u8, text, "<"))
        text[1 .. std.mem.indexOfScalar(u8, text, '>') orelse text.len]
    else
        text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
    // Before a colon in its first part is a scheme, such as `https` or `mailto`.
    const part = target[0 .. std.mem.indexOfAny(u8, target, "/#") orelse target.len];
    if (std.mem.indexOfScalar(u8, part, ':') != null) return "";
    return target[0 .. std.mem.indexOfScalar(u8, target, '#') orelse target.len];
}

/// Whether a code span means a place in this repository: it starts at one of
/// its directories, or has the extension of a source file. Anything else may
/// be a path on somebody's machine, or no path.
fn isRepositoryPath(files: []const []const u8, text: []const u8) bool {
    if (std.mem.indexOfAny(u8, text, " \n<>{}$~") != null) return false;
    for ([_][]const u8{ ".zig", ".zon", ".golden" }) |extension| {
        if (text.len > extension.len and std.mem.endsWith(u8, text, extension)) return true;
    }
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return false;
    return exists(files, text[0..slash]);
}

/// `path` is one of `files`, a directory with some of them in it, or a pattern
/// for one of those.
fn exists(files: []const []const u8, path: []const u8) bool {
    const place = std.mem.trimEnd(u8, path, "/");
    for (files) |file| if (covers(place, file)) return true;
    return false;
}

fn endsAnyFile(files: []const []const u8, end: []const u8) bool {
    for (files) |file| {
        if (std.mem.endsWith(u8, file, end) and file.len > end.len and file[file.len - end.len - 1] == '/') return true;
    }
    return false;
}

/// Whether `path` names `file` or a directory above it. A `*` in it stands for
/// any part of one name.
fn covers(path: []const u8, file: []const u8) bool {
    if (path.len == 0) return file.len == 0 or file[0] == '/';
    if (path[0] != '*') return file.len > 0 and file[0] == path[0] and covers(path[1..], file[1..]);
    const name_end = std.mem.indexOfScalar(u8, file, '/') orelse file.len;
    for (0..name_end + 1) |taken| if (covers(path[1..], file[taken..])) return true;
    return false;
}

const source_map_title = "## Source Map\n";

/// The first cell of each row holds the places it is about. One that starts at
/// a directory of the repository is written whole, and those after it that do
/// not are beside it.
fn checkSourceMap(report: *Report, files: []const []const u8, document: []const u8, text: []const u8) !void {
    const start = std.mem.indexOf(u8, text, source_map_title) orelse return error.SourceMapMissing;
    var entries: std.ArrayList([]const u8) = .empty;
    var line = lineOf(text, start);
    var lines = std.mem.splitScalar(u8, text[start + source_map_title.len ..], '\n');
    while (lines.next()) |row| {
        line += 1;
        if (std.mem.startsWith(u8, row, "#")) break;
        if (!std.mem.startsWith(u8, row, "|")) continue;
        const cell_end = std.mem.indexOfScalarPos(u8, row, 1, '|') orelse continue;
        var mentions: Mentions = .{ .text = row[1..cell_end] };
        var beside: []const u8 = ".";
        while (mentions.next()) |mention| {
            const whole = std.mem.indexOfScalar(u8, mention.text, '/') != null and isRepositoryPath(files, mention.text);
            const path = try std.fs.path.resolvePosix(report.arena, &.{ if (whole) "." else beside, mention.text });
            if (whole) beside = std.fs.path.dirnamePosix(path) orelse ".";
            if (!exists(files, path)) try report.add(document, line, "the source map names {s}, which is not there; correct the row", .{path});
            try entries.append(report.arena, path);
        }
    }
    for (files) |file| {
        if (!std.mem.startsWith(u8, file, "tools/zzzbench/") or std.fs.path.basenamePosix(file)[0] == '.') continue;
        for (entries.items) |entry| {
            if (covers(entry, file)) break;
        } else try report.add(document, lineOf(text, start), "the source map does not cover {s}; add it to a row", .{file});
    }
}

fn expectFindings(expected: []const u8, comptime check: anytype, files: []const [2][]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: std.ArrayList(Source) = .empty;
    for (files) |file| try sources.append(arena, try .parse(arena, file[0], file[1]));
    var report: Report = .{ .arena = arena };
    if (@TypeOf(check) == @TypeOf(checkVisibility)) {
        try check(&report, sources.items);
    } else if (@TypeOf(check) == @TypeOf(checkImports)) {
        for (sources.items) |*source| try check(&report, sources.items, source);
    } else {
        for (sources.items) |*source| try check(&report, source);
    }
    try std.testing.expectEqualStrings(expected, report.text.items);
}

test "tidy finds what reaches the terminal by itself, and leaves tests alone" {
    try expectFindings("", checkTerminal, &.{.{
        "tools/zzzbench/a.zig",
        \\// std.debug.print("a comment", .{});
        \\const usage = "std.debug.print";
        \\fn ask(child: *Child) bool {
        \\    _ = child.stdout();
        \\    return std.c.isatty(std.posix.STDERR_FILENO) != 0;
        \\}
        \\fn expectOne(text: []const u8) !void {
        \\    std.debug.print("{s}\n", .{text});
        \\    return error.TestUnexpectedResult;
        \\}
        \\fn expectTwo() !void {
        \\    errdefer std.debug.print("two\n", .{});
        \\    try std.testing.expect(false);
        \\}
        \\test "one" {
        \\    std.debug.print("in a test\n", .{});
        \\    try expectOne("");
        \\}
    }});
    try expectFindings("", checkTerminal, &.{.{ "tools/zzzbench/ssh_askpass.zig", "pub fn run() void {\n    std.debug.print(\"\", .{});\n}" }});
    try expectFindings(
        \\tidy: tools/zzzbench/a.zig:2: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:3: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:4: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:5: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:8: warn reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\
    , checkTerminal, &.{.{
        "tools/zzzbench/a.zig",
        \\pub fn say(io: std.Io) !void {
        \\    try std.Io.File.stdout().writeStreamingAll(io, "a");
        \\    var writer = streaming(.stderr(), io);
        \\    _ = std.c.write(std.posix.STDOUT_FILENO, "b", 1);
        \\    std.log.err("c", .{});
        \\}
        \\// Used by a test, and by `say`'s callers too.
        \\pub const warn = std.debug.print;
        \\test "one" {
        \\    warn("", .{});
        \\}
    }});
    try expectFindings(
        \\tidy: tools/zzzbench/a.zig:2: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:3: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\tidy: tools/zzzbench/a.zig:4: say reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\
    , checkTerminal, &.{.{
        "tools/zzzbench/a.zig",
        \\pub fn say(io: std.Io) noreturn {
        \\    @import("std").log.err("a", .{});
        \\    _ = std.Progress.start(io, .{});
        \\    std.process.fatal("b", .{});
        \\}
    }});
}

test "tidy finds what ends the process past its defers" {
    try expectFindings("", checkExits, &.{
        .{ "tools/zzzbench/ssh_askpass.zig", "pub fn run() noreturn {\n    std.process.exit(1);\n}" },
        .{
            "tools/zzzbench/a.zig",
            \\// std.process.exit(1);
            \\fn leave(self: *Screen) void {
            \\    self.exit();
            \\}
        },
    });
    try expectFindings(
        \\tidy: tools/zzzbench/a.zig:2: open ends the process without closing what is open; return a status to main
        \\
    , checkExits, &.{.{ "tools/zzzbench/a.zig", "fn open() void {\n    connect() catch std.process.exit(2);\n}" }});
}

test "tidy tells the tests of a container from its functions" {
    try expectFindings(
        \\tidy: tools/zzzbench/a.zig:4: Box reaches stdout or stderr by itself; go through tools/zzzbench/tty.zig
        \\
    , checkTerminal, &.{.{
        "tools/zzzbench/a.zig",
        \\pub const Box = struct {
        \\    limit: u8,
        \\    fn say() void {
        \\        std.debug.print("a", .{});
        \\    }
        \\    fn expectLimit(self: Box) !void {
        \\        errdefer std.debug.print("b", .{});
        \\        try std.testing.expectEqual(1, self.limit);
        \\    }
        \\    test "nested" {
        \\        std.debug.print("c", .{});
        \\    }
        \\};
        \\const io = std.testing.io;
        \\const Fixture = struct {
        \\    fn show() void {
        \\        std.debug.print("d", .{});
        \\    }
        \\};
        \\test "one" {
        \\    Fixture.show();
        \\}
    }});
}

test "tidy tells functions, types and namespaces apart by name" {
    try expectFindings("", checkNames, &.{.{
        "a.zig",
        \\extern "c" fn proc_name(pid: c_int) c_int;
        \\const layout = struct {
        \\    const dir = "a";
        \\};
        \\const Pair = struct { left: u8 };
        \\const Refused = error{Refused};
        \\const max_items = 4;
        \\const Callback = *const fn (context: *anyopaque) void;
        \\fn List(comptime T: type) type {
        \\    return []const T;
        \\}
        \\fn listAll() void {}
    }});
    try expectFindings(
        \\tidy: a.zig:1: name the function list_all in camelCase
        \\tidy: a.zig:2: name the function ListAll in camelCase
        \\tidy: a.zig:3: function list returns a type; name it in PascalCase
        \\tidy: a.zig:6: name the type pair in PascalCase
        \\tidy: a.zig:7: name the type Refused_ in PascalCase
        \\tidy: a.zig:8: name the type kind in PascalCase
        \\
    , checkNames, &.{.{
        "a.zig",
        \\fn list_all() void {}
        \\fn ListAll() void {}
        \\fn list(comptime T: type) type {
        \\    return []const T;
        \\}
        \\const pair = struct { left: u8 };
        \\const Refused_ = error{Refused};
        \\const kind = enum { one, two };
    }});
}

test "tidy lets an import bring in a namespace or a type, and nothing else" {
    const store = .{
        "tools/zzzbench/store.zig",
        \\pub const paths = @import("paths.zig");
        \\pub const layout = struct {
        \\    pub const dir = "a";
        \\};
        \\pub const marker = "a";
        \\pub const Store = struct { size: u8 };
        \\pub fn open() void {}
    };
    try expectFindings("", checkImports, &.{
        store,
        .{
            "tools/zzzbench/ui/a.zig",
            \\const std = @import("std");
            \\const testing = std.testing;
            \\const exe = @import("test_options").exe;
            \\const store = @import("../store.zig");
            \\const Store = @import("../store.zig").Store;
            \\const layout = @import("../store.zig").layout;
            \\const paths = store.paths;
            \\pub const marker = store.marker;
            \\fn size() usize {
            \\    const marked = store.marker;
            \\    return marked.len;
            \\}
        },
    });
    try expectFindings(
        \\tidy: tools/zzzbench/ui/a.zig:2: marker is pulled out of tools/zzzbench/store.zig; import the file and name marker through it
        \\tidy: tools/zzzbench/ui/a.zig:3: open is pulled out of tools/zzzbench/store.zig; import the file and name open through it
        \\tidy: tools/zzzbench/ui/a.zig:4: now is pulled out of shared/clock.zig; import the file and name now through it
        \\tidy: tools/zzzbench/ui/a.zig:6: marker is pulled out of tools/zzzbench/store.zig; import the file and name marker through it
        \\tidy: tools/zzzbench/ui/a.zig:8: marker is pulled out of tools/zzzbench/store.zig; import the file and name marker through it
        \\tidy: tools/zzzbench/ui/a.zig:9: marker is pulled out of tools/zzzbench/store.zig; import the file and name marker through it
        \\
    , checkImports, &.{
        store, .{ "shared/clock.zig", "pub fn now() void {}" },
        .{
            "tools/zzzbench/ui/a.zig",
            \\const store = @import("../store.zig");
            \\const marker = store.marker;
            \\const open = @import("../store.zig").open;
            \\const now = @import("clock").now;
            \\const Nested = struct {
            \\    const nested = store.marker;
            \\};
            \\const pointer = &store.marker;
            \\const grouped = (store.marker);
        },
    });
}

test "tidy wants the size of every extern struct pinned to a number of its own" {
    try expectFindings("", checkLayouts, &.{.{
        "a.zig",
        \\pub const Frame = extern struct {
        \\    bins: [2]Bin,
        \\    pub const Bin = extern struct { ticks: u64 };
        \\};
        \\const Header = extern struct {
        \\    ticks: u64,
        \\    const bytes: usize = 8;
        \\};
        \\const Text = struct { bytes: []const u8 };
        \\comptime {
        \\    std.debug.assert(@sizeOf(Frame) == 16);
        \\    std.debug.assert(@sizeOf(Frame.Bin) == 8);
        \\    std.debug.assert(@sizeOf(Header) == Header.bytes);
        \\}
    }});
    try expectFindings(
        \\tidy: a.zig:3: pin the size of Frame.Bin: comptime { std.debug.assert(@sizeOf(Frame.Bin) == N); }
        \\tidy: a.zig:1: pin the size of Frame: comptime { std.debug.assert(@sizeOf(Frame) == N); }
        \\tidy: a.zig:5: pin the size of Late: comptime { std.debug.assert(@sizeOf(Late) == N); }
        \\tidy: a.zig:7: give this extern struct a name in the file, and pin its size
        \\tidy: a.zig:9: pin the size of Named: comptime { std.debug.assert(@sizeOf(Named) == N); }
        \\tidy: a.zig:11: pin the size of Mentioned: comptime { std.debug.assert(@sizeOf(Mentioned) == N); }
        \\
    , checkLayouts, &.{.{
        "a.zig",
        \\pub const Frame = extern struct {
        \\    bins: [2]Bin,
        \\    pub const Bin = extern struct { ticks: u64 };
        \\};
        \\const Late = extern struct { ticks: u64 };
        \\fn Pair(comptime T: type) type {
        \\    return extern struct { left: T };
        \\}
        \\const Named = extern struct { ticks: u64 };
        \\const own_size = @sizeOf(Named);
        \\const Mentioned = extern struct { ticks: u64 };
        \\comptime {
        \\    std.debug.assert(64 >= @sizeOf(Frame));
        \\    std.debug.assert(@sizeOf(Frame.Bin) == @sizeOf(u64));
        \\    std.debug.assert(@sizeOf(Named) == own_size);
        \\    _ = @sizeOf(Mentioned) == 999;
        \\}
        \\test "too late" {
        \\    try std.testing.expect(@sizeOf(Late) == 8);
        \\}
    }});
}

test "tidy finds a pub that no other file uses" {
    try expectFindings(
        \\tidy: a.zig:3: no other file uses closed; drop its `pub`
        \\tidy: a.zig:5: no other file uses limit; drop its `pub`
        \\
    , checkVisibility, &.{
        .{
            "a.zig",
            \\pub const Door = struct {
            \\    pub fn open() void {}
            \\    pub fn closed() void {}
            \\};
            \\pub const limit = 4;
            \\pub fn main() void {}
            \\pub const std_options: std.Options = .{};
            \\const Rate = struct {
            \\    pub fn jsonStringify() void {}
            \\    pub fn hash() void {}
            \\};
            \\fn private() void {}
        },
        .{
            "b.zig",
            \\// closed, limit
            \\const a = @import("a.zig");
            \\const opened = a.Door.open();
        },
        .{ "shared/proto.zig", "pub const magic = 1;" },
    });
}

test "tidy says where a source does not parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken: Source = .{ .path = "a.zig", .ast = try Ast.parse(arena, "const a = 1;\nconst b = ;\n", .zig) };
    try std.testing.expectEqualStrings("tidy: a.zig:2: expected expression, found ';'; correct it\n", try broken.firstError(arena));
}

test "tidy checks the paths a document names, and no others" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_][]const u8{ "docs/a.md", "docs/b.md", "tools/app/main.zig", "tools/app/ssh_login.zig", "build.zig", ".zigversion" };
    var report: Report = .{ .arena = arena };
    try checkPaths(&report, &files, "docs/a.md",
        \\`tools/`, `tools/app/main.zig`, `app/main.zig`, `main.zig`, `tools/app/ssh_*.zig`, `docs/`,
        \\[b](b.md#title), [here](#title), [build](../build.zig), [out](https://example.com/tools/none.zig),
        \\[title](b.md "The other"), [angle](<b.md#a title>), [hidden](../.zigversion), [mail](mailto:none@example.com),
        \\`~/tools/none.zig`, `bin/app`, `zig build`, `plan.json`, `.zig`, ``a ` b``
        \\
        \\```sh
        \\cat `tools/none.zig` [none](none.md)
        \\```
    );
    try std.testing.expectEqualStrings("", report.text.items);
    try checkPaths(&report, &files, "docs/a.md",
        \\An odd ` is only that.
        \\
        \\`tools/app/none.zig`, `docs/none`,
        \\`none.zig`, `tools/app/tcp_*.zig`, [none](none.md), [root](build.zig#title)
        \\[none](none.md "The other"), [none](<none.md>)
    );
    try std.testing.expectEqualStrings(
        \\tidy: docs/a.md:3: there is no tools/app/none.zig; correct the path
        \\tidy: docs/a.md:3: there is no docs/none; correct the path
        \\tidy: docs/a.md:4: there is no none.zig; correct the path
        \\tidy: docs/a.md:4: there is no tools/app/tcp_*.zig; correct the path
        \\tidy: docs/a.md:4: the link to none.md leads nowhere; correct it
        \\tidy: docs/a.md:4: the link to build.zig leads nowhere; correct it
        \\tidy: docs/a.md:5: the link to none.md leads nowhere; correct it
        \\tidy: docs/a.md:5: the link to none.md leads nowhere; correct it
        \\
    , report.text.items);
}

test "tidy wants the source map to cover the application, and to name only what is there" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = [_][]const u8{
        "shared/proto.zig",
        "tools/zzzbench/.hidden",
        "tools/zzzbench/keys.zig",
        "tools/zzzbench/main.zig",
        "tools/zzzbench/ssh_check.zig",
        "tools/zzzbench/ssh_scripts/child.sh",
        "tools/zzzbench/ui/output.zig",
    };
    const whole =
        \\# Architecture
        \\## Source Map
        \\| Location | Responsibility |
        \\|---|---|
        \\| `tools/zzzbench/ui/`, `main.zig`, `keys.zig` | `none.zig` |
        \\| `tools/zzzbench/ssh_*.zig`, `ssh_scripts/` | |
        \\| `shared/proto.zig` | |
        \\## After It
        \\| `tools/zzzbench/none.zig` | |
    ;
    var report: Report = .{ .arena = arena };
    try checkSourceMap(&report, &files, "a.md", whole);
    try std.testing.expectEqualStrings("", report.text.items);
    try checkSourceMap(&report, &files, "a.md",
        \\# Architecture
        \\## Source Map
        \\| `tools/zzzbench/main.zig`, `output.zig` | `tools/zzzbench/keys.zig` |
        \\| `tools/zzzbench/ssh_*.zig`, `ui/` | |
    );
    try std.testing.expectEqualStrings(
        \\tidy: a.md:3: the source map names tools/zzzbench/output.zig, which is not there; correct the row
        \\tidy: a.md:2: the source map does not cover tools/zzzbench/keys.zig; add it to a row
        \\tidy: a.md:2: the source map does not cover tools/zzzbench/ssh_scripts/child.sh; add it to a row
        \\
    , report.text.items);
}
