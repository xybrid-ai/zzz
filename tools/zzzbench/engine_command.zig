//! Resolve one validated manifest into direct argv and environment entries.

const std = @import("std");
const manifest_mod = @import("engine_manifest.zig");
const proto = @import("proto");

pub const ResolveOptions = struct {
    platform: manifest_mod.Platform,
    binary: ?[]const u8 = null,
    home: ?[]const u8 = null,
    model: []const u8,
    threads: u32 = 4,
    n_prompt: u32 = 16,
    n_generate: u32 = 32,
    prompt: []const u8 = "",
    kernel: []const u8 = "auto",
    workspace: ?[]const u8 = null,
};

/// One engine invocation. The arena given to `resolve` owns every slice and all
/// text, none of it shared with the manifest or the options.
pub const Command = struct {
    argv: []const []const u8,
    /// `KEY=VALUE`, as the request carries them.
    environment: []const []const u8,
};

/// Bytes the request puts before each argument and environment entry.
const length_bytes = @sizeOf(u16);

comptime {
    // An item that fits the payload also fits its length prefix, so items
    // need no limit of their own.
    std.debug.assert(manifest_mod.command_bytes_max - length_bytes <= std.math.maxInt(u16));
}

/// The command for one run, or `error.CommandTooLarge` when `proto.ExecRequest`
/// could not carry it. `manifest` must come from `manifest_mod.parse`.
pub fn resolve(
    arena: std.mem.Allocator,
    manifest: manifest_mod.Manifest,
    options: ResolveOptions,
) !Command {
    if (options.model.len == 0) return error.ModelRequired;
    // The binary is itself an argument, so one that outgrows these buffers
    // could not be sent either.
    var workspace_buf: [manifest_mod.command_bytes_max]u8 = undefined;
    var home_buf: [manifest_mod.command_bytes_max]u8 = undefined;
    // Only a manifest's path is a template.
    const workspace_bin = options.binary orelse try expandWorkspace(
        &workspace_buf,
        manifest.bin.get(options.platform) orelse return error.PlatformUnavailable,
        options.workspace,
    );
    const bin = if (options.platform == .host)
        try expandHome(&home_buf, workspace_bin, options.home)
    else
        workspace_bin;

    const use_prompt = options.prompt.len > 0;
    if (use_prompt and manifest.argv_prompt.len == 0) return error.UnsupportedPrompt;
    const use_kernel = options.kernel.len > 0 and
        !std.mem.eql(u8, options.kernel, "auto");
    if (use_kernel and manifest.argv_kernel.len == 0) return error.UnsupportedKernel;

    const argument_count = manifest.argv.len +
        (if (use_prompt) manifest.argv_prompt.len else 0) +
        (if (use_kernel) manifest.argv_kernel.len else 0);
    if (argument_count > manifest_mod.argument_count_max) return error.CommandTooLarge;
    const source_environment = manifest.environment.get(options.platform);
    if (source_environment.len > manifest_mod.environment_count_max) {
        return error.CommandTooLarge;
    }

    var expansion: Expansion = .{ .arena = arena, .bin = bin, .options = options };
    var arguments = try std.ArrayListUnmanaged([]const u8).initCapacity(
        arena,
        argument_count,
    );
    try expansion.appendArguments(&arguments, manifest.argv);
    if (use_prompt) try expansion.appendArguments(&arguments, manifest.argv_prompt);
    if (use_kernel) try expansion.appendArguments(&arguments, manifest.argv_kernel);

    const environment = try arena.alloc([]const u8, source_environment.len);
    for (source_environment, environment) |source, *entry| {
        entry.* = try expansion.item(source.key, source.value);
    }
    return .{ .argv = arguments.items, .environment = environment };
}

/// Expands templates into items the arena keeps. Each is built in a buffer no
/// larger than the payload has room for, and allocated only once it fits.
const Expansion = struct {
    arena: std.mem.Allocator,
    bin: []const u8,
    options: ResolveOptions,
    /// Room left in the request's payload.
    bytes_left: usize = manifest_mod.command_bytes_max,

    /// `arguments` has the capacity for all of `templates`.
    fn appendArguments(
        self: *Expansion,
        arguments: *std.ArrayListUnmanaged([]const u8),
        templates: []const []const u8,
    ) !void {
        for (templates) |template| arguments.appendAssumeCapacity(try self.item(null, template));
    }

    /// `template` expanded, after `KEY=` for an environment entry.
    fn item(self: *Expansion, key: ?[]const u8, template: []const u8) ![]const u8 {
        if (self.bytes_left < length_bytes) return error.CommandTooLarge;
        var buf: [manifest_mod.command_bytes_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(buf[0 .. self.bytes_left - length_bytes]);
        self.write(&writer, key, template) catch |err| switch (err) {
            error.WriteFailed => return error.CommandTooLarge,
            error.WorkspaceRequired => return error.WorkspaceRequired,
        };
        const text = writer.buffered();
        self.bytes_left -= length_bytes + text.len;
        return self.arena.dupe(u8, text);
    }

    fn write(self: *const Expansion, writer: *std.Io.Writer, key: ?[]const u8, template: []const u8) !void {
        if (key) |name| try writer.print("{s}=", .{name});
        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, template, index, '{')) |open| {
            // `manifest_mod.parse` refuses an unclosed brace and any other name.
            const close = std.mem.indexOfScalarPos(u8, template, open + 1, '}').?;
            const placeholder = std.meta.stringToEnum(manifest_mod.Placeholder, template[open + 1 .. close]).?;
            try writer.writeAll(template[index..open]);
            switch (placeholder) {
                .bin => try writer.writeAll(self.bin),
                .model => try writer.writeAll(self.options.model),
                .threads => try writer.print("{d}", .{self.options.threads}),
                .n_prompt => try writer.print("{d}", .{self.options.n_prompt}),
                .n_generate => try writer.print("{d}", .{self.options.n_generate}),
                .prompt => try writer.writeAll(self.options.prompt),
                .kernel => try writer.writeAll(self.options.kernel),
                .workspace => try writer.writeAll(self.options.workspace orelse return error.WorkspaceRequired),
            }
            index = close + 1;
        }
        try writer.writeAll(template[index..]);
    }
};

/// `path`, or its expansion in `buf`.
fn expandHome(buf: []u8, path: []const u8, home: ?[]const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~")) return home orelse error.HomeUnavailable;
    if (!std.mem.startsWith(u8, path, "~/")) return path;
    const root = home orelse return error.HomeUnavailable;
    return std.fmt.bufPrint(buf, "{f}", .{std.fs.path.fmtJoin(&.{ root, path[2..] })}) catch
        error.CommandTooLarge;
}

/// `path`, or its expansion in `buf`.
fn expandWorkspace(buf: []u8, path: []const u8, workspace: ?[]const u8) ![]const u8 {
    const marker = "{workspace}";
    if (std.mem.indexOf(u8, path, marker) == null) return path;
    const root = workspace orelse return error.WorkspaceRequired;
    const size = std.mem.replacementSize(u8, path, marker, root);
    if (size > buf.len) return error.CommandTooLarge;
    _ = std.mem.replace(u8, path, marker, root, buf);
    return buf[0..size];
}

test "command resolution expands policy values without a shell" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifest = try manifest_mod.parse(arena, "zzz.toml",
        \\schema = 1
        \\id = "zzz"
        \\label = "zzz"
        \\parser = "zzz-binary"
        \\fidelity = "streaming"
        \\bin.host = "~/bin/zzz"
        \\argv = ["{bin}", "bench-run", "{model}", "--protocol", "1", "--report-binary", "--threads", "{threads}"]
        \\argv_prompt = ["--prompt", "{prompt}", "--emit-text"]
        \\argv_kernel = ["--kernel", "{kernel}"]
    , &diagnostic);
    const command = try resolve(arena, manifest, .{
        .platform = .host,
        .home = "/Users/tester",
        .model = "/models/qwen.gguf",
        .threads = 8,
        .n_prompt = 128,
        .n_generate = 32,
        .prompt = "Hello world",
        .kernel = "sdot",
    });

    try std.testing.expectEqual(@as(usize, 13), command.argv.len);
    try std.testing.expectEqualStrings("/Users/tester/bin/zzz", command.argv[0]);
    try std.testing.expectEqualStrings("8", command.argv[7]);
    try std.testing.expectEqualStrings("Hello world", command.argv[9]);
    try std.testing.expectEqualStrings("sdot", command.argv[12]);
}

test "resolution rejects a policy that the manifest cannot express" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifest = try manifest_mod.parse(arena, "summary.toml",
        \\schema = 1
        \\id = "summary"
        \\label = "Summary"
        \\parser = "json-object"
        \\fidelity = "summary"
        \\bin.android = "/data/local/tmp/summary"
        \\metrics.prefill = "prefill_tps"
        \\metrics.decode = "decode_tps"
        \\argv = ["{bin}", "{model}"]
    , &diagnostic);

    try std.testing.expectError(error.UnsupportedPrompt, resolve(arena, manifest, .{
        .platform = .android,
        .model = "/data/local/tmp/model.gguf",
        .prompt = "Hello",
    }));
    try std.testing.expectError(error.PlatformUnavailable, resolve(arena, manifest, .{
        .platform = .host,
        .model = "/models/model.gguf",
    }));
}

test "workspace paths resolve without becoming shell text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: manifest_mod.Diagnostic = .{};
    const manifest = try manifest_mod.parse(arena, "zzz.toml",
        \\schema = 1
        \\id = "zzz"
        \\label = "zzz"
        \\parser = "zzz-binary"
        \\fidelity = "streaming"
        \\bin.android = "{workspace}/zzz"
        \\argv = ["{bin}", "bench-run", "{model}", "--protocol", "1", "--report-binary"]
    , &diagnostic);
    const command = try resolve(arena, manifest, .{
        .platform = .android,
        .workspace = "/data/local/tmp/zzz-a1b2",
        .model = "/data/local/tmp/zzz-a1b2/model.gguf",
    });
    try std.testing.expectEqualStrings(
        "/data/local/tmp/zzz-a1b2/zzz",
        command.argv[0],
    );
}

test "a binary path takes the workspace wherever it names it, and a path given in its place is taken as it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseFixture(arena, "bin.host = \"{workspace}/bin/{workspace}/zzz\"\nargv = [\"{bin}\"]");
    for ([_]struct { binary: ?[]const u8, argument: []const u8 }{
        .{ .binary = null, .argument = "w/bin/w/zzz" },
        .{ .binary = "/srv/{workspace}/zzz", .argument = "/srv/{workspace}/zzz" },
    }) |case| {
        const command = try resolve(arena, manifest, .{
            .platform = .host,
            .binary = case.binary,
            .workspace = "w",
            .model = "m",
        });
        try std.testing.expectEqualStrings(case.argument, command.argv[0]);
    }
}

const command_fixture =
    \\schema = 1
    \\id = "fixture"
    \\label = "Fixture"
    \\parser = "zzz-binary"
    \\fidelity = "streaming"
    \\
;

fn parseFixture(arena: std.mem.Allocator, comptime fields: []const u8) !manifest_mod.Manifest {
    var diagnostic: manifest_mod.Diagnostic = .{};
    return manifest_mod.parse(arena, "fixture.toml", command_fixture ++ fields, &diagnostic);
}

/// The request that carries `command`, as the probe reads it.
fn encodeRequest(arena: std.mem.Allocator, command: Command) ![]const u8 {
    const frame = try arena.alloc(u8, proto.max_frame_bytes);
    return proto.ExecRequest.encode(frame, .{
        .run_id = 1,
        .timeout_ms = 1,
        .argv = command.argv,
        .env = command.environment,
    });
}

fn expectCommand(
    command: Command,
    argv: []const []const u8,
    environment: []const []const u8,
) !void {
    try std.testing.expectEqualDeep(argv, command.argv);
    try std.testing.expectEqualDeep(environment, command.environment);
}

test "built-in manifests resolve to their documented commands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: manifest_mod.Diagnostic = .{};

    const host: ResolveOptions = .{
        .platform = .host,
        .home = "/Users/tester",
        .model = "/models/example.gguf",
        .threads = 6,
        .n_prompt = 512,
        .n_generate = 128,
        .workspace = "/src/zzz",
    };
    var android = host;
    android.platform = .android;
    android.model = "/data/local/tmp/zzz-a1b2/example.gguf";
    android.workspace = "/data/local/tmp/zzz-a1b2";
    var linux = host;
    linux.platform = .linux;
    linux.model = "/srv/bench/example.gguf";
    linux.workspace = "/srv/bench";

    const zzz = try manifest_mod.parse(arena, "zzz.toml", @embedFile("engines/zzz.toml"), &diagnostic);
    try expectCommand(try resolve(arena, zzz, host), &.{
        "/src/zzz/zig-out/bin/zzz", "bench-run",       "/models/example.gguf",
        "--protocol",               "1",               "--report-binary",
        "--threads",                "6",               "--prefill-tokens",
        "512",                      "--decode-tokens", "128",
        "--prefill-warmup",
    }, &.{});
    try expectCommand(try resolve(arena, zzz, android), &.{
        "/data/local/tmp/zzz-a1b2/zzz", "bench-run",       "/data/local/tmp/zzz-a1b2/example.gguf",
        "--protocol",                   "1",               "--report-binary",
        "--threads",                    "6",               "--prefill-tokens",
        "512",                          "--decode-tokens", "128",
        "--prefill-warmup",
    }, &.{});
    linux.prompt = "Two words, {model} and $HOME";
    linux.kernel = "sdot";
    try expectCommand(try resolve(arena, zzz, linux), &.{
        "/srv/bench/zzz",   "bench-run",       "/srv/bench/example.gguf",
        "--protocol",       "1",               "--report-binary",
        "--threads",        "6",               "--prefill-tokens",
        "512",              "--decode-tokens", "128",
        "--prefill-warmup", "--prompt",        "Two words, {model} and $HOME",
        "--emit-text",      "--kernel",        "sdot",
    }, &.{});
    linux.prompt = "";
    linux.kernel = "auto";

    const llamacpp = try manifest_mod.parse(arena, "llamacpp.toml", @embedFile("engines/llamacpp.toml"), &diagnostic);
    try expectCommand(try resolve(arena, llamacpp, host), &.{
        "/Users/tester/llama.cpp/build/bin/llama-bench", "-m",  "/models/example.gguf",
        "-p",                                            "512", "-n",
        "128",                                           "-t",  "6",
        "-r",                                            "1",   "-o",
        "json",
    }, &.{});
    try expectCommand(try resolve(arena, llamacpp, android), &.{
        "/data/local/tmp/llamacpp/bin/llama-bench", "-m",  "/data/local/tmp/zzz-a1b2/example.gguf",
        "-p",                                       "512", "-n",
        "128",                                      "-t",  "6",
        "-r",                                       "1",   "-o",
        "json",
    }, &.{"LD_LIBRARY_PATH=/data/local/tmp/llamacpp/lib"});
    try expectCommand(try resolve(arena, llamacpp, linux), &.{
        "/srv/bench/llamacpp/bin/llama-bench", "-m",  "/srv/bench/example.gguf",
        "-p",                                  "512", "-n",
        "128",                                 "-t",  "6",
        "-r",                                  "1",   "-o",
        "json",
    }, &.{"LD_LIBRARY_PATH=/srv/bench/llamacpp/bin"});

    const depth = try manifest_mod.parse(arena, "llamacpp-depth.toml", @embedFile("engines/llamacpp-depth.toml"), &diagnostic);
    try expectCommand(try resolve(arena, depth, host), &.{
        "/Users/tester/llama.cpp/build/bin/llama-bench", "-m",  "/models/example.gguf",
        "-p",                                            "512", "-n",
        "128",                                           "-t",  "6",
        "-d",                                            "512", "-r",
        "1",                                             "-o",  "json",
    }, &.{});
    try expectCommand(try resolve(arena, depth, android), &.{
        "/data/local/tmp/llamacpp/bin/llama-bench", "-m",  "/data/local/tmp/zzz-a1b2/example.gguf",
        "-p",                                       "512", "-n",
        "128",                                      "-t",  "6",
        "-d",                                       "512", "-r",
        "1",                                        "-o",  "json",
    }, &.{"LD_LIBRARY_PATH=/data/local/tmp/llamacpp/lib"});
    try expectCommand(try resolve(arena, depth, linux), &.{
        "/srv/bench/llamacpp/bin/llama-bench", "-m",  "/srv/bench/example.gguf",
        "-p",                                  "512", "-n",
        "128",                                 "-t",  "6",
        "-d",                                  "512", "-r",
        "1",                                   "-o",  "json",
    }, &.{"LD_LIBRARY_PATH=/srv/bench/llamacpp/bin"});
}

test "every placeholder expands wherever it stands in a template" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseFixture(arena,
        \\bin.linux = "{workspace}/fixture"
        \\env.linux = { FIXTURE_ALL = "{bin}:{threads}:{kernel}", FIXTURE_EMPTY = "" }
        \\argv = ["{bin}", "{model}{model}", "a{threads}b{n_prompt}c{n_generate}d", "", "{prompt}={kernel}", "{workspace}/x"]
    );
    try expectCommand(try resolve(arena, manifest, .{
        .platform = .linux,
        .model = "m",
        .threads = 1,
        .n_prompt = 0,
        .n_generate = std.math.maxInt(u32),
        .workspace = "/w",
    }), &.{ "/w/fixture", "mm", "a1b0c4294967295d", "", "=auto", "/w/x" }, &.{
        "FIXTURE_ALL=/w/fixture:1:auto",
        "FIXTURE_EMPTY=",
    });
}

test "a command that outgrows the request is refused before it is allocated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseFixture(arena,
        \\bin.host = "~/{workspace}/fixture"
        \\env.host = { FIXTURE_PATH = "{workspace}{workspace}{workspace}{workspace}" }
        \\argv = ["{bin}", "{model}{model}{model}{model}"]
        \\argv_prompt = ["{prompt}{prompt}{prompt}{prompt}"]
    );
    const long = try arena.alloc(u8, 64 * 1024);
    @memset(long, 'x');
    const cases = [_]ResolveOptions{
        .{ .platform = .host, .binary = "/b", .workspace = "w", .model = long },
        .{ .platform = .host, .binary = "/b", .workspace = "w", .model = "m", .prompt = long },
        .{ .platform = .host, .binary = "/b", .workspace = long, .model = "m" },
        .{ .platform = .host, .binary = long, .workspace = "w", .model = "m" },
        .{ .platform = .host, .home = "/h", .workspace = long, .model = "m" },
        .{ .platform = .host, .home = long, .workspace = "w", .model = "m" },
    };
    for (cases, 0..) |options, index| {
        errdefer std.debug.print("in case {d}\n", .{index});
        var counting: std.testing.FailingAllocator = .init(arena, .{});
        try std.testing.expectError(error.CommandTooLarge, resolve(counting.allocator(), manifest, options));
        const item_slices = 4 * @sizeOf([]const u8);
        try std.testing.expect(counting.allocated_bytes <= item_slices + proto.ExecRequest.max_payload);
    }
}

test "a command resolves up to the exact size a request can carry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseFixture(arena,
        \\bin.host = "~/fixture"
        \\env.host = { FIXTURE_LIB = "{workspace}/lib", FIXTURE_THREADS = "{threads}" }
        \\argv = ["{bin}", "-m", "{model}", "-n", "{n_generate}"]
        \\argv_prompt = ["{prompt}"]
    );
    const small: ResolveOptions = .{
        .platform = .host,
        .binary = "/b",
        .model = "m",
        .prompt = "p",
        .workspace = "/w",
    };
    const small_request = try encodeRequest(arena, try resolve(arena, manifest, small));
    const small_bytes = std.mem.readInt(u32, small_request[8..12], .little);
    const spare_bytes = proto.ExecRequest.max_payload - small_bytes;
    const padding = try arena.alloc(u8, spare_bytes + 1);
    @memset(padding, 'x');

    inline for (.{
        .{ "binary", "/b" }, .{ "model", "m" }, .{ "prompt", "p" }, .{ "workspace", "/w" },
    }) |case| {
        const field, const value = case;
        errdefer std.debug.print("while {s} fills the request\n", .{field});
        var options = small;
        @field(options, field) = try std.mem.concat(arena, u8, &.{ value, padding[1..] });
        const command = try resolve(arena, manifest, options);
        const request = try encodeRequest(arena, command);
        try std.testing.expectEqual(proto.ExecRequest.header_bytes + proto.ExecRequest.max_payload, request.len);
        var decoded: proto.ExecRequest.Decoded = undefined;
        try proto.ExecRequest.decode(request, &decoded);
        try std.testing.expectEqualDeep(command.argv, decoded.argv());

        @field(options, field) = try std.mem.concat(arena, u8, &.{ value, padding });
        try std.testing.expectError(error.CommandTooLarge, resolve(arena, manifest, options));

        const longer = try arena.dupe([]const u8, command.argv);
        longer[1] = "-mm";
        try std.testing.expectError(error.InvalidExecRequest, encodeRequest(arena, .{
            .argv = longer,
            .environment = command.environment,
        }));
    }
}

test "one argument may fill the request whichever way its path is found" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseFixture(arena,
        \\bin.host = "~/bin/{workspace}/x"
        \\argv = ["{bin}"]
    );
    // The two bytes of the length prefix leave this much for the item.
    const item_bytes_max = 8190;
    const path = try arena.alloc(u8, item_bytes_max + 1);
    @memset(path, 'x');
    const cases = [_]struct { ResolveOptions, ResolveOptions }{
        .{
            .{ .platform = .host, .model = "m", .binary = path[1..] },
            .{ .platform = .host, .model = "m", .binary = path },
        },
        .{
            .{ .platform = .host, .model = "m", .home = "/h", .workspace = path["/h/bin//x".len + 1 ..] },
            .{ .platform = .host, .model = "m", .home = "/h", .workspace = path["/h/bin//x".len..] },
        },
        .{
            .{ .platform = .host, .model = "m", .workspace = "w", .home = path["/bin/w/x".len + 1 ..] },
            .{ .platform = .host, .model = "m", .workspace = "w", .home = path["/bin/w/x".len..] },
        },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("in case {d}\n", .{index});
        const fits, const one_over = case;
        const command = try resolve(arena, manifest, fits);
        try std.testing.expectEqual(item_bytes_max, command.argv[0].len);
        _ = try encodeRequest(arena, command);
        try std.testing.expectError(error.CommandTooLarge, resolve(arena, manifest, one_over));
    }
    try std.testing.expectError(error.InvalidExecRequest, encodeRequest(arena, .{
        .argv = &.{path},
        .environment = &.{},
    }));

    // An empty argument after it still needs room for its own prefix.
    const followed = try parseFixture(arena,
        \\bin.host = "/b"
        \\argv = ["{bin}", ""]
    );
    var options: ResolveOptions = .{ .platform = .host, .model = "m", .binary = path[0 .. item_bytes_max - 2] };
    _ = try encodeRequest(arena, try resolve(arena, followed, options));
    for ([_]usize{ item_bytes_max - 1, item_bytes_max }) |len| {
        options.binary = path[0..len];
        try std.testing.expectError(error.CommandTooLarge, resolve(arena, followed, options));
    }
}

test "a command resolves up to the argument and environment counts a request can carry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var manifest = try parseFixture(arena, "bin.host = \"/b\"\n" ++
        "argv = [\"{bin}\"" ++ ", \"x\"" ** 30 ++ "]\n" ++
        "argv_prompt = [\"{prompt}\"]\n" ++
        "argv_kernel = [\"{kernel}\"]\n");
    var environment: [17]manifest_mod.EnvironmentEntry = undefined;
    for (&environment, 'A'..) |*entry, letter| {
        entry.* = .{ .key = try arena.dupe(u8, &.{@intCast(letter)}), .value = "1" };
    }
    manifest.environment.host = environment[0..16];

    var options: ResolveOptions = .{ .platform = .host, .model = "m", .prompt = "p" };
    const command = try resolve(arena, manifest, options);
    try std.testing.expectEqual(@as(usize, 32), command.argv.len);
    try std.testing.expectEqual(@as(usize, 16), command.environment.len);
    var decoded: proto.ExecRequest.Decoded = undefined;
    try proto.ExecRequest.decode(try encodeRequest(arena, command), &decoded);
    try std.testing.expectEqual(32, decoded.argv_count);
    try std.testing.expectEqual(16, decoded.env_count);
    try std.testing.expectEqualStrings("P=1", decoded.env()[15]);

    options.kernel = "sdot";
    try std.testing.expectError(error.CommandTooLarge, resolve(arena, manifest, options));
    options.kernel = "auto";
    manifest.environment.host = &environment;
    try std.testing.expectError(error.CommandTooLarge, resolve(arena, manifest, options));

    const arguments: [33][]const u8 = @splat("x");
    const entries: [17][]const u8 = @splat("A=1");
    try std.testing.expectError(error.InvalidExecRequest, encodeRequest(arena, .{
        .argv = &arguments,
        .environment = &.{},
    }));
    try std.testing.expectError(error.InvalidExecRequest, encodeRequest(arena, .{
        .argv = command.argv,
        .environment = &entries,
    }));
}

fn resolveEveryPart(arena: std.mem.Allocator, manifest: manifest_mod.Manifest) !void {
    const command = try resolve(arena, manifest, .{
        .platform = .host,
        .home = "/h",
        .workspace = "w",
        .model = "m",
        .prompt = "p",
        .kernel = "sdot",
    });
    try expectCommand(command, &.{ "/h/w/fixture", "4", "p", "sdot" }, &.{
        "FIXTURE_DIR=w",
    });
}

test "a command that cannot be resolved for want of memory is not too large" {
    const failing_allocator = @import("failing_allocator.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const manifest = try parseFixture(arena_state.allocator(),
        \\bin.host = "~/{workspace}/fixture"
        \\env.host = { FIXTURE_DIR = "{workspace}" }
        \\argv = ["{bin}", "{threads}"]
        \\argv_prompt = ["{prompt}"]
        \\argv_kernel = ["{kernel}"]
    );
    try failing_allocator.checkEachInArena(resolveEveryPart, .{manifest});
}
