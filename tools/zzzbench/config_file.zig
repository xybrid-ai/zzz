//! `~/.config/zzzbench/config.toml` (or `$XDG_CONFIG_HOME/zzzbench/config.toml`).
//!
//! Only the shape docs/usage.md documents is read: top-level keys whose value
//! is an array of plain strings (`model_dirs`, `ssh_hosts`,
//! `ssh_config_exclude`). That keeps the bench free of a TOML dependency, and
//! anything outside the shape is refused rather than guessed at.

const std = @import("std");

/// Far past any config a person writes. Larger ones are refused, not cut: a
/// list missing its end would hide devices without a word.
const max_file_bytes = 1024 * 1024;
const max_array_values = 256;

/// What an error from this file says about config.toml, for a diagnostic that
/// has already named the file or the key. Static.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.ConfigTooLarge => std.fmt.comptimePrint("larger than {d} KiB", .{max_file_bytes / 1024}),
        error.ConfigAccessDenied => "access denied",
        error.ConfigListTooLong => std.fmt.comptimePrint("more than {d} entries", .{max_array_values}),
        error.InvalidConfig => "not a list of plain strings",
        else => @errorName(err),
    };
}

/// The config's text, or null when there is none. Caller owns the bytes.
pub fn read(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    config_home: ?[]const u8,
) !?[]u8 {
    const base = config_home orelse home orelse return null;
    const path = if (config_home != null)
        try std.fs.path.join(gpa, &.{ base, "zzzbench", "config.toml" })
    else
        try std.fs.path.join(gpa, &.{ base, ".config", "zzzbench", "config.toml" });
    defer gpa.free(path);
    // A read that reaches its limit fails, so one more byte is allowed for a
    // file of exactly the largest size.
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.AccessDenied, error.PermissionDenied => error.ConfigAccessDenied,
        error.StreamTooLong => error.ConfigTooLarge,
        else => |e| e,
    };
}

/// The values of `key = ["a", "b"]`. Caller owns the list and each value,
/// none of which borrows `text`. Empty when the key is absent,
/// `error.ConfigListTooLong` past `max_array_values`. Comments between
/// entries are legal TOML. A backslash is refused: escapes are not decoded,
/// and a path read with its escape left in would name a different file.
pub fn stringArray(allocator: std.mem.Allocator, text: []const u8, key: []const u8) ![][]const u8 {
    const key_at = findKey(text, key) orelse return &.{};
    const after_key = std.mem.trimStart(u8, text[key_at + key.len ..], " \t");
    if (after_key.len == 0 or after_key[0] != '=') return error.InvalidConfig;
    const value = std.mem.trimStart(u8, after_key[1..], " \t");
    if (value.len == 0 or value[0] != '[') return error.InvalidConfig;
    const body = value[1..];

    var values: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (values.items) |item| allocator.free(item);
        values.deinit(allocator);
    }
    // The array ends at the first `]` outside a string and a comment: a
    // path may hold one, and so may a comment between entries. Values are
    // comma-separated, a trailing comma allowed: `["a" "b"]` is not two
    // hosts but a typo, and is refused.
    var cursor: usize = 0;
    var after_value = false;
    while (true) {
        while (cursor < body.len and std.ascii.isWhitespace(body[cursor])) cursor += 1;
        if (cursor == body.len) return error.InvalidConfig;
        switch (body[cursor]) {
            ']' => break,
            '#' => cursor = std.mem.indexOfScalarPos(u8, body, cursor, '\n') orelse return error.InvalidConfig,
            ',' => {
                if (!after_value) return error.InvalidConfig;
                after_value = false;
                cursor += 1;
            },
            '"' => {
                if (after_value) return error.InvalidConfig;
                if (values.items.len == max_array_values) return error.ConfigListTooLong;
                after_value = true;
                cursor += 1;
                const end = std.mem.indexOfScalarPos(u8, body, cursor, '"') orelse return error.InvalidConfig;
                const raw = body[cursor..end];
                if (std.mem.indexOfScalar(u8, raw, '\\') != null) return error.InvalidConfig;
                const item = try allocator.dupe(u8, raw);
                values.append(allocator, item) catch |err| {
                    allocator.free(item);
                    return err;
                };
                cursor = end + 1;
            },
            else => return error.InvalidConfig,
        }
    }
    return try values.toOwnedSlice(allocator);
}

/// Offset of `key` where it actually starts an assignment. Commented lines
/// are skipped — a config that documents `# model_dirs = ["/example"]`
/// above the real one is valid TOML, and a plain substring search would
/// parse the example — and so is a longer key that merely starts with this
/// one (`ssh_hosts_old` is not `ssh_hosts`). Only the root table counts:
/// after a `[table]` header the same key names a different setting.
fn findKey(text: []const u8, key: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var offset: usize = 0;
    while (lines.next()) |line| {
        defer offset += line.len + 1;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (trimmed[0] == '[') return null;
        if (!std.mem.startsWith(u8, trimmed, key)) continue;
        const rest = trimmed[key.len..];
        if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t' and rest[0] != '=') continue;
        return offset + (line.len - trimmed.len);
    }
    return null;
}

fn freeAll(values: [][]const u8) void {
    for (values) |value| std.testing.allocator.free(value);
    std.testing.allocator.free(values);
}

test "string arrays skip commented samples and comments between entries" {
    const values = try stringArray(std.testing.allocator,
        \\# ssh_hosts = ["example"]
        \\ssh_hosts = [
        \\  "test-board",  # the Pi on the desk
        \\  "bench@192.0.2.10",
        \\]
    , "ssh_hosts");
    defer freeAll(values);
    try std.testing.expectEqual(@as(usize, 2), values.len);
    try std.testing.expectEqualStrings("test-board", values[0]);
    try std.testing.expectEqualStrings("bench@192.0.2.10", values[1]);
}

test "a key is matched whole, not as a prefix of a longer one" {
    const text =
        \\ssh_hosts_old = ["retired"]
        \\ssh_hosts = ["current"]
    ;
    const values = try stringArray(std.testing.allocator, text, "ssh_hosts");
    defer freeAll(values);
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqualStrings("current", values[0]);
    const none = try stringArray(std.testing.allocator, "ssh_hosts_old = [\"retired\"]\n", "ssh_hosts");
    defer freeAll(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a bracket inside a value or a comment does not end the array" {
    const values = try stringArray(std.testing.allocator,
        \\ssh_hosts = ["pi", # old host [example]
        \\  "pi2"]
        \\model_dirs = ["/models/[old]", "/models/new"]
    , "ssh_hosts");
    defer freeAll(values);
    try std.testing.expectEqual(@as(usize, 2), values.len);
    try std.testing.expectEqualStrings("pi2", values[1]);
    const dirs = try stringArray(std.testing.allocator, "model_dirs = [\"/models/[old]\", \"/models/new\"]\n", "model_dirs");
    defer freeAll(dirs);
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings("/models/[old]", dirs[0]);
}

test "only root-table keys are read; a table's key of the same name is not" {
    const text =
        \\ssh_hosts = ["root"]
        \\[profile]
        \\model_dirs = ["/profile/models"]
    ;
    const hosts = try stringArray(std.testing.allocator, text, "ssh_hosts");
    defer freeAll(hosts);
    try std.testing.expectEqualStrings("root", hosts[0]);
    const dirs = try stringArray(std.testing.allocator, text, "model_dirs");
    defer freeAll(dirs);
    try std.testing.expectEqual(@as(usize, 0), dirs.len);
}

test "entries need commas between them; a trailing one is fine" {
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [\"production\" \"staging\"]\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [\"a\",, \"b\"]\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [, \"a\"]\n", "ssh_hosts"));
    const values = try stringArray(std.testing.allocator, "ssh_hosts = [\n  \"a\",\n  \"b\",\n]\n", "ssh_hosts");
    defer freeAll(values);
    try std.testing.expectEqual(@as(usize, 2), values.len);
}

test "values the reader cannot represent are refused" {
    // Unclosed, or not an array at all once the string is read past.
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [\"pi\"\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = \"[pi]\"\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts junk = [\"pi\"]\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = \"pi\"\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [pi]\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [\"a\\\\b\"]\n", "ssh_hosts"));
    try std.testing.expectError(error.InvalidConfig, stringArray(std.testing.allocator, "ssh_hosts = [\"a\", \"b\n", "ssh_hosts"));
}

test "a config or list at its limit is read; one past it is refused by name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "zzzbench");
    const config_home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(config_home);
    const text = try gpa.alloc(u8, max_file_bytes + 1);
    defer gpa.free(text);
    @memset(text, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/config.toml", .data = text[0..max_file_bytes] });
    const whole = (try read(gpa, io, null, config_home)).?;
    defer gpa.free(whole);
    try std.testing.expectEqual(text.len - 1, whole.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/config.toml", .data = text });
    try std.testing.expectError(error.ConfigTooLarge, read(gpa, io, null, config_home));

    const entry = "\"pi\",";
    const values = try stringArray(gpa, "ssh_hosts = [" ++ entry ** max_array_values ++ "]\n", "ssh_hosts");
    defer freeAll(values);
    try std.testing.expectEqual(@as(usize, max_array_values), values.len);
    try std.testing.expectError(error.ConfigListTooLong, stringArray(gpa, "ssh_hosts = [" ++ entry ** (max_array_values + 1) ++ "]\n", "ssh_hosts"));

    try std.testing.expectEqualStrings("larger than 1024 KiB", describe(error.ConfigTooLarge));
    try std.testing.expectEqualStrings("more than 256 entries", describe(error.ConfigListTooLong));
    try std.testing.expectEqualStrings("not a list of plain strings", describe(error.InvalidConfig));
    try std.testing.expectEqualStrings("IsDir", describe(error.IsDir));
}

test "a config that may not be read is not an absent one" {
    const failing_io = @import("failing_io.zig");
    const gpa = std.testing.allocator;
    inline for (.{ error.AccessDenied, error.PermissionDenied }) |failure| {
        try std.testing.expectError(error.ConfigAccessDenied, read(gpa, failing_io.openFile(failure), "/home/bench", null));
    }
    try std.testing.expectEqual(null, try read(gpa, failing_io.openFile(error.FileNotFound), "/home/bench", null));
    try std.testing.expectEqualStrings("access denied", describe(error.ConfigAccessDenied));
}

fn readHosts(gpa: std.mem.Allocator, config_home: []const u8) !void {
    const text = (try read(gpa, std.testing.io, null, config_home)).?;
    defer gpa.free(text);
    const values = try stringArray(gpa, text, "ssh_hosts");
    defer {
        for (values) |value| gpa.free(value);
        gpa.free(values);
    }
    try std.testing.expectEqual(@as(usize, 3), values.len);
    try std.testing.expectEqualStrings("three", values[2]);
}

test "a config that cannot be read for want of memory is neither absent nor invalid" {
    const failing_allocator = @import("failing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "zzzbench");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zzzbench/config.toml",
        .data = "ssh_hosts = [\"one\", \"two\", \"three\"]\n",
    });
    const config_home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(config_home);
    try failing_allocator.checkEach(readHosts, .{config_home});
}
