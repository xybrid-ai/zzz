//! The hosts this Mac's OpenSSH knows by name: every alias in
//! `~/.ssh/config` and `/etc/ssh/ssh_config`, with the files they include,
//! offered as devices without a line of zzzbench config.
//!
//! Only names are read here — `Host` lines without a wildcard — the way
//! OpenSSH reads `Include` (globs, `~`, paths relative to `~/.ssh` or
//! `/etc/ssh`, at most 16 deep). What an alias means, its address and how it
//! is reached, comes from `ssh -G`: OpenSSH evaluates its own config, `Match`
//! blocks and all, and nothing is guessed. Nothing is contacted.
//!
//! Reading is bounded (`Limits`), and so is looking for what to read. A config
//! past a limit still lists what was read within it, and says once that hosts
//! are missing.

const std = @import("std");

const config_file = @import("../config_file.zig");
const device = @import("device.zig");
const process = @import("../process.zig");
const ssh_transport = @import("../ssh_transport.zig");
const tty = @import("../tty.zig");
const workers = @import("workers.zig");

/// One alias, as `ssh -G` resolves it, with the strings of the listing's arena.
pub const Host = struct {
    alias: []const u8,
    /// `user@hostname:port`; empty when `ssh -G` could not say.
    address: []const u8 = "",
    hostname: []const u8 = "",
    route: device.Route = .direct,
};

/// What stops a listing. Anything else wrong with a config file or an alias
/// only leaves that one out.
pub const Error = error{ OutOfMemory, Canceled };

/// OpenSSH's own include depth limit (`READCONF_MAX_DEPTH`).
const max_depth = 16;

/// Where reading stops, far past any config a person keeps: includes that
/// fan out, or a glob over the wrong directory, end here. Each limit leaves
/// out only what is past it.
const Limits = struct {
    /// Files read. Those past it are skipped.
    files: usize = 1024,
    /// Bytes of one file. A longer one is skipped whole: a host cut out of
    /// its middle could be half a name.
    file_bytes: usize = 1024 * 1024,
    /// Bytes read in all, those of a file given up on included. A file that
    /// does not fit in what is left is skipped.
    total_bytes: usize = 4 * 1024 * 1024,
    /// Paths one `Include` pattern stands for: the first in lexical order.
    glob_matches: usize = 512,
    /// Paths looked at to follow every `Include`: each step on the way, and
    /// everything in a directory a wildcard is matched against. The `Include`
    /// that needs more is skipped, and so is any after it.
    paths: usize = 16 * 1024,
    /// Aliases listed, each of them an `ssh -G`: the first in file order.
    aliases: usize = 1024,
};

const Limit = std.meta.FieldEnum(Limits);

/// `ssh -G` reads config only, but a `Match exec` line runs a command.
const resolve_timeout_ms = 2000;

/// Hosts that answer ssh but have no shell to bench on.
const code_forges = [_][]const u8{
    "github.com",           "ssh.github.com", "gitlab.com",        "altssh.gitlab.com",       "bitbucket.org",
    "altssh.bitbucket.org", "codeberg.org",   "ssh.dev.azure.com", "vs-ssh.visualstudio.com", "git.sr.ht",
    "gitea.com",            "huggingface.co", "hf.co",
};

/// The SSH config hosts to list: not already among `configured` (the
/// `ssh_hosts` of config.toml, listed and checked as before), not matching
/// `ssh_config_exclude` in config.toml, and not a code forge. The list and its
/// strings are `arena`'s.
pub fn hosts(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    config_home: ?[]const u8,
    configured: []const []const u8,
) Error![]const Host {
    const exclude = try excludePatterns(gpa, arena, io, home, config_home);
    // Nothing would be listed, so nothing can be missing from the list.
    if (contains(exclude, "*")) return &.{};
    var user_config_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user_config: ?[]const u8 = if (home) |h|
        std.fmt.bufPrint(&user_config_buf, "{s}/.ssh/config", .{h}) catch null
    else
        null;
    const aliases = try readAliases(gpa, arena, io, .{
        .home = home,
        .user_config = user_config,
        .configured = configured,
        .exclude = exclude,
    });
    if (aliases.exceeded) |limit| {
        var notice_buf: [256]u8 = undefined;
        if (incompleteNotice(&notice_buf, limit)) |notice| tty.diag("{s}", .{notice});
    }
    // Counted, never echoed: such a name may hold control bytes.
    if (aliases.refused > 0 and !refused_said.swap(true, .acq_rel)) tty.diag(
        "zzzbench: SSH config: skipped {d} host{s} — {s}\n",
        .{ aliases.refused, if (aliases.refused == 1) "" else "s", ssh_transport.host_rule },
    );
    const found = try arena.alloc(Host, aliases.names.len);
    for (aliases.names, found) |alias, *host| host.* = .{ .alias = alias };
    try resolveAll(gpa, arena, io, found);
    var listed: usize = 0;
    for (found) |host| {
        if (isForge(host.alias) or isForge(host.hostname)) continue;
        found[listed] = host;
        listed += 1;
    }
    return found[0..listed];
}

/// Set once a listing has said that it is incomplete, and once one has said
/// that it skipped hosts. The dashboard lists the hosts again each time its
/// device picker opens.
var incomplete_said: std.atomic.Value(bool) = .init(false);
var refused_said: std.atomic.Value(bool) = .init(false);

/// The line that says hosts are missing and why, in `buf`; null when an
/// earlier listing said so.
fn incompleteNotice(buf: []u8, limit: Limit) ?[]const u8 {
    if (incomplete_said.swap(true, .acq_rel)) return null;
    var writer: std.Io.Writer = .fixed(buf);
    writeIncomplete(&writer, limit, .{}) catch {};
    return writer.buffered();
}

fn writeIncomplete(writer: *std.Io.Writer, limit: Limit, limits: Limits) std.Io.Writer.Error!void {
    try writer.writeAll("zzzbench: not every SSH config host is listed: ");
    switch (limit) {
        .files => try writer.print("more than {d} files are included\n", .{limits.files}),
        .file_bytes => try writer.print("a file is larger than {d} KiB\n", .{limits.file_bytes / 1024}),
        .total_bytes => try writer.print("the files are larger than {d} KiB together\n", .{limits.total_bytes / 1024}),
        .glob_matches => try writer.print("an Include matches more than {d} files\n", .{limits.glob_matches}),
        .paths => try writer.print("following every Include takes more than {d} paths\n", .{limits.paths}),
        .aliases => try writer.print("there are more than {d} (ssh_config_exclude in config.toml hides some)\n", .{limits.aliases}),
    }
}

/// `ssh_config_exclude` in config.toml: globs on the alias. `["*"]` lists
/// no SSH config host at all.
fn excludePatterns(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    config_home: ?[]const u8,
) Error![]const []const u8 {
    const text = (config_file.read(gpa, io, home, config_home) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        // Reading `ssh_hosts` from the same file has already said so.
        else => return &.{},
    }) orelse return &.{};
    defer gpa.free(text);
    return config_file.stringArray(arena, text, "ssh_config_exclude") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| {
            tty.diag("zzzbench: config.toml: ssh_config_exclude ignored: {s}\n", .{config_file.describe(e)});
            return &.{};
        },
    };
}

fn excluded(patterns: []const []const u8, alias: []const u8) bool {
    for (patterns) |pattern| {
        if (globMatch(pattern, alias)) return true;
    }
    return false;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |other| {
        if (std.mem.eql(u8, other, name)) return true;
    }
    return false;
}

fn isForge(name: []const u8) bool {
    for (code_forges) |forge| {
        if (std.ascii.eqlIgnoreCase(name, forge)) return true;
    }
    return false;
}

/// What to read. Its strings are lent until `readAliases` returns.
const Sources = struct {
    home: ?[]const u8,
    /// `~/.ssh/config`; null reads only the system file.
    user_config: ?[]const u8,
    system_config: []const u8 = "/etc/ssh/ssh_config",
    /// Aliases listed elsewhere, and globs on those to hide: neither is
    /// listed, nor counts as an alias.
    configured: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    limits: Limits = .{},
};

/// The concrete aliases found; `readAliases` says whose they are.
const Aliases = struct {
    names: []const []const u8,
    /// The first limit something was left out for; null when nothing was.
    exceeded: ?Limit = null,
    /// Aliases that would have been listed, and that ssh would misread.
    refused: usize,
};

/// Every concrete alias, in file order, each once. The names are left to
/// `arena`; everything else read is freed before this returns.
fn readAliases(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, sources: Sources) Error!Aliases {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var reader: Reader = .{ .gpa = gpa, .arena = arena, .scratch = scratch.allocator(), .io = io, .sources = sources, .paths_left = sources.limits.paths };
    if (sources.user_config) |path| try reader.readFile(path, .user, 0);
    try reader.readFile(sources.system_config, .system, 0);
    return .{ .names = reader.aliases.items, .exceeded = reader.exceeded, .refused = reader.refused.count() };
}

const Scope = enum {
    user,
    system,

    /// Where an `Include` without an absolute path looks.
    fn base(self: Scope, home: ?[]const u8, buf: []u8) ?[]const u8 {
        return switch (self) {
            .user => if (home) |h| std.fmt.bufPrint(buf, "{s}/.ssh", .{h}) catch null else null,
            .system => "/etc/ssh",
        };
    }
};

const Reader = struct {
    /// Freed by whoever takes from it: file texts, paths, matches.
    gpa: std.mem.Allocator,
    /// Owns `aliases`, the result.
    arena: std.mem.Allocator,
    /// Owns what is remembered from file to file: `known`, `refused` and
    /// `nearest`.
    scratch: std.mem.Allocator,
    io: std.Io,
    sources: Sources,
    aliases: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The names in `aliases`, which owns them.
    known: std.StringHashMapUnmanaged(void) = .empty,
    /// The aliases that are no host, each once.
    refused: std.StringHashMapUnmanaged(void) = .empty,
    /// The least depth each file was read at, by its resolved path. A
    /// relative include in it depends on the scope, so each has its own.
    nearest: std.EnumArray(Scope, std.StringHashMapUnmanaged(usize)) = .initFill(.empty),
    files_read: usize = 0,
    bytes_read: usize = 0,
    /// Of `Limits.paths`.
    paths_left: usize,
    exceeded: ?Limit = null,

    /// Something was left out for `limit`. The first one is reported.
    fn exceed(self: *Reader, limit: Limit) void {
        if (self.exceeded == null) self.exceeded = limit;
    }

    fn readFile(self: *Reader, path: []const u8, scope: Scope, depth: usize) Error!void {
        if (depth > max_depth) return;
        const text = try self.readText(path, scope, depth) orelse return;
        defer self.gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try self.readLine(line, scope, depth);
    }

    /// The text of the file at `path`, owned by `gpa`; null when it has
    /// nothing to add or is past a limit. A missing or unreadable file is
    /// skipped, as OpenSSH skips one.
    fn readText(self: *Reader, path: []const u8, scope: Scope, depth: usize) Error!?[]u8 {
        const limits = self.sources.limits;
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer file.close(self.io);
        if (!try self.adds(file, path, scope, depth)) return null;
        if (self.files_read == limits.files) {
            self.exceed(.files);
            return null;
        }
        self.files_read += 1;
        const room = @min(limits.file_bytes, limits.total_bytes - self.bytes_read);
        var reader = file.reader(self.io, &.{});
        // A read that reaches its limit fails, so one more byte is allowed
        // for a file that fills its room exactly.
        const text = reader.interface.allocRemaining(self.gpa, .limited(room + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return if (reader.err.? == error.Canceled) error.Canceled else null,
            error.StreamTooLong => {
                self.bytes_read += room;
                self.exceed(if (room == limits.file_bytes) .file_bytes else .total_bytes);
                return null;
            },
        };
        self.bytes_read += text.len;
        return text;
    }

    /// Whether reading `file` at `depth` can add an alias. Once read at that
    /// depth or nearer the top it cannot: it listed its own, and followed
    /// its includes at least as deep. A file still being read is always
    /// nearer the top, so this also ends a cycle.
    fn adds(self: *Reader, file: std.Io.File, path: []const u8, scope: Scope, depth: usize) Error!bool {
        var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = if (file.realPath(self.io, &resolved_buf)) |len| resolved_buf[0..len] else |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Known by the name it was given, it is at worst read again.
            else => path,
        };
        const nearest = self.nearest.getPtr(scope);
        if (nearest.getPtr(resolved)) |least| {
            if (least.* <= depth) return false;
            least.* = depth;
        } else {
            try nearest.put(self.scratch, try self.scratch.dupe(u8, resolved), depth);
        }
        return true;
    }

    fn readLine(self: *Reader, raw: []const u8, scope: Scope, depth: usize) Error!void {
        const directive = parseLine(raw) orelse return;
        var args = Args{ .text = directive.args };
        if (std.ascii.eqlIgnoreCase(directive.keyword, "host")) {
            while (args.next()) |pattern| try self.addAlias(pattern);
        } else if (std.ascii.eqlIgnoreCase(directive.keyword, "include")) {
            while (args.next()) |arg| try self.include(arg, scope, depth);
        }
    }

    fn addAlias(self: *Reader, pattern: []const u8) Error!void {
        // A pattern names many hosts, or none: only literal names are hosts.
        if (std.mem.indexOfAny(u8, pattern, "*?") != null or pattern[0] == '!') return;
        // Not network hosts: systemd's `.host` and `machine/NAME` reach this
        // machine and its containers through a local socket.
        if (pattern[0] == '.' or std.mem.indexOfScalar(u8, pattern, '/') != null) return;
        if (self.known.contains(pattern) or self.refused.contains(pattern)) return;
        if (contains(self.sources.configured, pattern) or excluded(self.sources.exclude, pattern)) return;
        if (!ssh_transport.validHost(pattern)) return self.refused.put(self.scratch, try self.scratch.dupe(u8, pattern), {});
        if (self.aliases.items.len == self.sources.limits.aliases) return self.exceed(.aliases);
        const alias = try self.arena.dupe(u8, pattern);
        try self.aliases.append(self.arena, alias);
        try self.known.put(self.scratch, alias, {});
    }

    fn include(self: *Reader, arg: []const u8, scope: Scope, depth: usize) Error!void {
        var base_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = expandPath(self.gpa, arg, self.sources.home, scope.base(self.sources.home, &base_buf)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoHome => return,
        };
        defer self.gpa.free(path);
        var files = globPaths(self.gpa, self.io, path, self.sources.limits.glob_matches, &self.paths_left) catch |err| switch (err) {
            error.TooManyPaths => return self.exceed(.paths),
            error.OutOfMemory, error.Canceled => |e| return e,
        };
        defer files.deinit();
        if (files.dropped) self.exceed(.glob_matches);
        for (files.paths.items) |file| try self.readFile(file, scope, depth + 1);
    }
};

const Directive = struct { keyword: []const u8, args: []const u8 };

/// `Keyword args`, `Keyword=args` or `Keyword = args`; null for a blank or
/// comment line.
fn parseLine(raw: []const u8) ?Directive {
    const line = std.mem.trim(u8, raw, " \t\r");
    if (line.len == 0 or line[0] == '#') return null;
    const end = std.mem.indexOfAny(u8, line, " \t=") orelse line.len;
    var rest = std.mem.trimStart(u8, line[end..], " \t");
    if (rest.len > 0 and rest[0] == '=') rest = std.mem.trimStart(u8, rest[1..], " \t");
    return .{ .keyword = line[0..end], .args = rest };
}

/// OpenSSH's argument splitting: whitespace between words, quotes around a
/// word that has some, and a word starting with `#` ends the line.
const Args = struct {
    text: []const u8,
    pos: usize = 0,
    buf: [std.fs.max_path_bytes]u8 = undefined,

    /// The next word, valid until the next call. An empty one (`""`) and one
    /// longer than any path name neither a host nor a file, and are skipped.
    fn next(self: *Args) ?[]const u8 {
        while (true) {
            while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == '\t')) self.pos += 1;
            if (self.pos >= self.text.len or self.text[self.pos] == '#') return null;
            const len = self.unquote();
            if (len > 0 and len <= self.buf.len) return self.buf[0..len];
        }
    }

    /// Copy the word at `pos` to `buf`, as much of it as fits, without its
    /// quotes. Returns its whole length.
    fn unquote(self: *Args) usize {
        var len: usize = 0;
        var quote: ?u8 = null;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const c = self.text[self.pos];
            if (quote) |q| {
                if (c == q) {
                    quote = null;
                    continue;
                }
            } else {
                if (c == ' ' or c == '\t') break;
                if (c == '"' or c == '\'') {
                    quote = c;
                    continue;
                }
            }
            if (len < self.buf.len) self.buf[len] = c;
            len += 1;
        }
        return len;
    }
};

/// `~/x` under the home directory; a relative path under `base`. The caller
/// frees it.
fn expandPath(gpa: std.mem.Allocator, arg: []const u8, home: ?[]const u8, base: ?[]const u8) error{ OutOfMemory, NoHome }![]const u8 {
    if (std.mem.eql(u8, arg, "~")) return gpa.dupe(u8, home orelse return error.NoHome);
    if (std.mem.startsWith(u8, arg, "~/")) return std.fmt.allocPrint(gpa, "{s}/{s}", .{ home orelse return error.NoHome, arg[2..] });
    if (std.fs.path.isAbsolute(arg)) return gpa.dupe(u8, arg);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base orelse return error.NoHome, arg });
}

/// The lexically first `max` of the paths added, whatever order a directory
/// lists them in. Owns them.
const FirstPaths = struct {
    gpa: std.mem.Allocator,
    max: usize,
    paths: std.ArrayListUnmanaged([]const u8) = .empty,
    /// More than `max` were added.
    dropped: bool = false,

    fn deinit(self: *FirstPaths) void {
        for (self.paths.items) |path| self.gpa.free(path);
        self.paths.deinit(self.gpa);
    }

    /// Takes ownership of `path`, also when it fails.
    fn add(self: *FirstPaths, path: []const u8) error{OutOfMemory}!void {
        errdefer self.gpa.free(path);
        const at = std.sort.upperBound([]const u8, self.paths.items, path, order);
        if (self.paths.items.len < self.max) return self.paths.insert(self.gpa, at, path);
        self.dropped = true;
        if (at == self.max) return self.gpa.free(path);
        self.gpa.free(self.paths.pop().?);
        self.paths.insertAssumeCapacity(at, path);
    }

    fn order(a: []const u8, b: []const u8) std.math.Order {
        return std.mem.order(u8, a, b);
    }
};

/// The files an absolute pattern names, as glob(3) gives them: `*`, `?` and
/// `[...]` in any component, never matching a leading dot unless the pattern
/// has one, and only what is there; a pattern without wildcards is itself. The
/// first `max` in lexical order are kept, and the caller frees them. Each path
/// looked at is taken off `left`; `error.TooManyPaths` when that runs out.
fn globPaths(gpa: std.mem.Allocator, io: std.Io, pattern: []const u8, max: usize, left: *usize) (Error || error{TooManyPaths})!FirstPaths {
    var found: FirstPaths = .{ .gpa = gpa, .max = max };
    errdefer found.deinit();
    if (!hasWildcard(pattern)) {
        try takePath(left);
        try found.add(try gpa.dupe(u8, pattern));
        return found;
    }
    try found.add(try gpa.dupe(u8, ""));
    var components = std.mem.tokenizeScalar(u8, pattern, '/');
    while (components.next()) |component| {
        // Whatever is found on the way may lead nowhere, so only the last
        // step has matches to count. `left` bounds the others.
        const last = components.peek() == null;
        var longer: FirstPaths = .{ .gpa = gpa, .max = if (last) max else std.math.maxInt(usize) };
        errdefer longer.deinit();
        for (found.paths.items) |prefix| {
            if (!hasWildcard(component)) {
                try takePath(left);
                const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, component });
                const there = !last or exists(io, path) catch |err| {
                    gpa.free(path);
                    return err;
                };
                if (there) try longer.add(path) else gpa.free(path);
                continue;
            }
            var dir = std.Io.Dir.openDirAbsolute(io, if (prefix.len == 0) "/" else prefix, .{ .iterate = true }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => null,
            }) |entry| {
                try takePath(left);
                if (entry.name[0] == '.' and component[0] != '.') continue;
                if (!globMatch(component, entry.name)) continue;
                try longer.add(try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, entry.name }));
            }
        }
        found.deinit();
        found = longer;
    }
    return found;
}

fn hasWildcard(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "*?[") != null;
}

fn takePath(left: *usize) error{TooManyPaths}!void {
    if (left.* == 0) return error.TooManyPaths;
    left.* -= 1;
}

fn exists(io: std.Io, path: []const u8) error{Canceled}!bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return true;
}

/// fnmatch(3) without flags: `*`, `?`, and `[...]` with ranges and `!` or `^`
/// negation.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += 1;
                    continue;
                },
                '[' => if (classMatch(pattern[p..], name[n])) |width| {
                    p += width;
                    n += 1;
                    continue;
                },
                else => if (pattern[p] == name[n]) {
                    p += 1;
                    n += 1;
                    continue;
                },
            }
        }
        const star = star_p orelse return false;
        p = star + 1;
        star_n += 1;
        n = star_n;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Whether `c` is in the class `pattern` starts with; the class's width when
/// it is, null when it is not (or the class never closes, when `[` is literal
/// and is matched as one).
fn classMatch(pattern: []const u8, c: u8) ?usize {
    var i: usize = 1;
    const negate = i < pattern.len and (pattern[i] == '!' or pattern[i] == '^');
    if (negate) i += 1;
    var matched = false;
    var first = true;
    while (i < pattern.len) : (first = false) {
        if (pattern[i] == ']' and !first) {
            return if (matched != negate) i + 1 else null;
        }
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            if (c >= pattern[i] and c <= pattern[i + 2]) matched = true;
            i += 3;
        } else {
            if (c == pattern[i]) matched = true;
            i += 1;
        }
    }
    return if (c == '[') 1 else null;
}

/// `ssh -G` for every host, several at a time (`workers`): a few
/// milliseconds each, and a `Match exec` that hangs costs one worker two
/// seconds, not the whole list.
fn resolveAll(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, list: []Host) Error!void {
    const client = ssh_transport.clientInfo();
    if (client.failure != null) return;
    const resolution: Resolution = .{ .gpa = gpa, .arena = arena, .io = io, .ssh_path = client.path, .list = list };
    try workers.forEach(io, list.len, resolution, Resolution.fill);
}

/// One `resolveAll`, as its workers share it: each writes only the host it
/// was given.
const Resolution = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    ssh_path: []const u8,
    list: []Host,

    fn fill(self: Resolution, index: usize) workers.Error!void {
        return resolve(self.gpa, self.arena, self.io, self.ssh_path, &self.list[index]);
    }
};

/// Fill in what `ssh -G` says of `host.alias`; nothing when it says nothing.
fn resolve(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, ssh_path: []const u8, host: *Host) Error!void {
    const output = process.capture(gpa, io, &.{ ssh_path, "-G", "--", host.alias }, resolve_timeout_ms, ssh_transport.guardedEnviron()) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return,
    };
    defer output.deinit(gpa);
    if (output.term != .exited or output.term.exited != 0) return;
    const resolved = parseResolved(output.stdout);
    host.hostname = try arena.dupe(u8, resolved.hostname);
    host.route = resolved.route;
    host.address = try std.fmt.allocPrint(arena, "{s}@{s}:{s}", .{ resolved.user, resolved.hostname, resolved.port });
}

const Resolved = struct {
    hostname: []const u8 = "",
    user: []const u8 = "",
    port: []const u8 = "22",
    route: device.Route = .direct,
};

/// `ssh -G` prints one lowercase `keyword value` per line.
fn parseResolved(stdout: []const u8) Resolved {
    var resolved: Resolved = .{};
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..space];
        const value = line[space + 1 ..];
        if (std.mem.eql(u8, key, "hostname")) resolved.hostname = value;
        if (std.mem.eql(u8, key, "user")) resolved.user = value;
        if (std.mem.eql(u8, key, "port")) resolved.port = value;
        const none = std.mem.eql(u8, value, "none");
        // A ProxyCommand may be anything, so it decides over a ProxyJump.
        if (std.mem.eql(u8, key, "proxycommand") and !none) resolved.route = .command;
        if (std.mem.eql(u8, key, "proxyjump") and !none and resolved.route == .direct) resolved.route = .jump;
    }
    return resolved;
}

test "aliases come from Host lines, never from patterns or negations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data =
        \\# Host commented
        \\Host pi example-?? *.example !bastion
        \\  HostName 192.0.2.11
        \\host=nas
        \\HOST  "quoted-box"  other # trailing words are a comment
        \\Match all
        \\  User someone
        \\Host -oProxyCommand=evil bad:name pi
        \\Host .host machine/.host
        \\Host *
        \\
    });
    const path = try tmp.dir.realPathFileAlloc(io, "config", arena.allocator());
    const listed = try readAliases(std.testing.allocator, arena.allocator(), io, .{ .home = null, .user_config = path, .system_config = "/nonexistent-zzzbench" });
    const aliases = listed.names;
    try std.testing.expectEqual(@as(usize, 4), aliases.len);
    try std.testing.expectEqualStrings("pi", aliases[0]);
    try std.testing.expectEqualStrings("nas", aliases[1]);
    try std.testing.expectEqualStrings("quoted-box", aliases[2]);
    try std.testing.expectEqualStrings("other", aliases[3]);
    try std.testing.expectEqual(@as(usize, 2), listed.refused);
}

test "hosts of the SSH config that cannot be one are counted on stderr, once" {
    const Stderr = @import("../stand_in.zig").Stderr;
    var config = try TestConfig.init();
    defer config.deinit();
    try config.tmp.dir.createDirPath(std.testing.io, ".ssh");
    try config.tmp.dir.createDirPath(std.testing.io, ".config/zzzbench");
    try config.write(".ssh/config", "Host zzzbench-test-pi @pi work@ @pi pi\u{9b}2J\n");
    try config.write(".config/zzzbench/config.toml", "ssh_config_exclude = [\"zzzbench-test-*\", \"work*\"]\n");
    refused_said.store(false, .release);
    defer refused_said.store(false, .release);
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    const arena = config.arena_state.allocator();
    for (0..2) |_| _ = try hosts(std.testing.allocator, arena, std.testing.io, config.root, null, &.{});
    try std.testing.expectEqualStrings(
        "zzzbench: SSH config: skipped 2 hosts — a host may not be empty, start with '-', start or end with '@', or hold ':', whitespace, control characters or invalid UTF-8\n",
        try stderr.take(),
    );
}

test "includes follow globs, ~ and relative paths, and stop at cycles and depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".ssh/config.d");
    try tmp.dir.createDirPath(io, ".orbstack/ssh");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config", .data =
        \\Include config.d/*
        \\Include ~/.orbstack/ssh/config /nonexistent-zzzbench/missing
        \\Host top
        \\Include config
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config.d/20-example", .data = "Host example\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config.d/10-pi", .data = "Host pi\nInclude 10-pi\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config.d/.hidden", .data = "Host hidden\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".orbstack/ssh/config", .data = "Host orb\n  ProxyCommand /bin/false\n" });
    const user = try std.fmt.allocPrint(a, "{s}/.ssh/config", .{home});
    const listed = try readAliases(std.testing.allocator, a, io, .{ .home = home, .user_config = user, .system_config = "/nonexistent-zzzbench" });
    const aliases = listed.names;
    try std.testing.expectEqual(@as(usize, 4), aliases.len);
    // Glob results in lexical order, then the next include, then the file.
    try std.testing.expectEqualStrings("pi", aliases[0]);
    try std.testing.expectEqualStrings("example", aliases[1]);
    try std.testing.expectEqualStrings("orb", aliases[2]);
    try std.testing.expectEqualStrings("top", aliases[3]);
}

test "no config at all is no hosts, not an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const listed = try readAliases(std.testing.allocator, arena.allocator(), std.testing.io, .{
        .home = "/nonexistent-zzzbench",
        .user_config = "/nonexistent-zzzbench/.ssh/config",
        .system_config = "/nonexistent-zzzbench/ssh_config",
    });
    try std.testing.expectEqual(@as(usize, 0), listed.names.len);
}

test "lines split like OpenSSH's: equals signs, quotes, trailing comments" {
    const directive = parseLine("  IdentityFile = \"/Users/example/My Keys/id\" # mine\r").?;
    try std.testing.expectEqualStrings("IdentityFile", directive.keyword);
    var args = Args{ .text = directive.args };
    try std.testing.expectEqualStrings("/Users/example/My Keys/id", args.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), args.next());
    try std.testing.expectEqual(@as(?Directive, null), parseLine("   # only a comment"));
    try std.testing.expectEqual(@as(?Directive, null), parseLine("\t\r"));
    try std.testing.expectEqualStrings("Host", parseLine("Host=pi").?.keyword);
}

test "globs match like fnmatch" {
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(globMatch("work-*", "work-pi"));
    try std.testing.expect(!globMatch("work-*", "home-pi"));
    try std.testing.expect(globMatch("example-??", "example-01"));
    try std.testing.expect(!globMatch("example-??", "example-1"));
    try std.testing.expect(globMatch("[0-9]*-pi", "10-pi"));
    try std.testing.expect(!globMatch("[!0-9]*", "10-pi"));
    try std.testing.expect(globMatch("*.conf", "100-macos.conf"));
    try std.testing.expect(globMatch("a*b*c", "aXbYc"));
    try std.testing.expect(!globMatch("a*b*c", "aXbY"));
    try std.testing.expect(globMatch("[", "["));
}

test "ssh -G says where an alias goes and how it is reached" {
    const direct = parseResolved("user ubuntu\nhostname 203.0.113.7\nport 22\nproxycommand none\n");
    try std.testing.expectEqualStrings("203.0.113.7", direct.hostname);
    try std.testing.expectEqualStrings("ubuntu", direct.user);
    try std.testing.expectEqual(device.Route.direct, direct.route);
    try std.testing.expectEqual(device.Route.jump, parseResolved("hostname pi\nproxyjump bastion\n").route);
    const orb = parseResolved("hostname 127.0.0.1\nport 2222\nproxycommand '/opt/example/proxy' %h %p\n");
    try std.testing.expectEqual(device.Route.command, orb.route);
    try std.testing.expectEqualStrings("2222", orb.port);
    try std.testing.expectEqual(device.Route.command, parseResolved("proxyjump a\nproxycommand b\n").route);
}

test "code forges and excluded aliases are not listed" {
    try std.testing.expect(isForge("github.com"));
    try std.testing.expect(isForge("GitLab.com"));
    try std.testing.expect(!isForge("pi"));
    try std.testing.expect(excluded(&.{ "work-*", "nas" }, "work-db"));
    try std.testing.expect(excluded(&.{"*"}, "pi"));
    try std.testing.expect(!excluded(&.{ "work-*", "nas" }, "pi"));
}

fn listHosts(gpa: std.mem.Allocator, home: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const listed = try hosts(gpa, arena_state.allocator(), std.testing.io, home, null, &.{"nas"});
    // This machine's own /etc/ssh/ssh_config is read too: look for names.
    var found: usize = 0;
    for (listed) |host| {
        if (std.mem.startsWith(u8, host.alias, "zzzbench-test-")) found += 1;
        try std.testing.expect(!std.mem.eql(u8, host.alias, "zzzbench-test-hidden"));
    }
    try std.testing.expectEqual(@as(usize, 2), found);
}

test "a config that cannot be read for want of memory neither hides hosts nor shows excluded ones" {
    const failing_allocator = @import("../failing_allocator.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".ssh/config.d");
    try tmp.dir.createDirPath(io, ".config/zzzbench");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config", .data = "Include config.d/*\nHost zzzbench-test-pi zzzbench-test-hidden nas\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config.d/10-board", .data = "Host zzzbench-test-board\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/zzzbench/config.toml", .data = "ssh_config_exclude = [\"*-hidden\"]\n" });
    const home = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    try failing_allocator.checkEach(listHosts, .{home});
}

fn resolveExample(arena: std.mem.Allocator) !void {
    const failing_io = @import("../failing_io.zig");
    const io = failing_io.spawnAfter(&.{"printf 'user pi\\nhostname 192.0.2.11\\nport 2222\\n'"}, error.AccessDenied);
    var host: Host = .{ .alias = "example-pi" };
    try resolve(std.testing.allocator, arena, io, "/usr/bin/ssh", &host);
    try std.testing.expectEqualStrings("192.0.2.11", host.hostname);
    try std.testing.expectEqualStrings("pi@192.0.2.11:2222", host.address);
}

test "resolving an alias that runs out of memory fails; one ssh cannot resolve keeps its name" {
    const failing_allocator = @import("../failing_allocator.zig");
    try failing_allocator.checkEachInArena(resolveExample, .{});
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    var list = [_]Host{ .{ .alias = "example-pi" }, .{ .alias = "test-board" } };
    try std.testing.expectError(error.OutOfMemory, resolveAll(gpa, arena, failing_io.spawn(error.OutOfMemory), &list));
    try resolveAll(gpa, arena, failing_io.spawn(error.AccessDenied), &list);
    try std.testing.expectEqualStrings("example-pi", list[0].alias);
    try std.testing.expectEqualStrings("", list[0].address);
}

test "aliases are resolved eight at a time and stay in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const names = [_][]const u8{ "pi-0", "pi-1", "pi-2", "pi-3", "pi-4", "pi-5", "pi-6", "pi-7", "pi-8", "pi-9", "pi-10", "pi-11" };
    var list: [names.len]Host = undefined;
    for (names, &list) |name, *host| host.* = .{ .alias = name };
    var crowd: workers.TestCrowd = .{ .io = std.testing.io, .expected = names.len };
    const io = crowd.launching("printf 'user bench\\nhostname %s.example\\nport 22\\n' \"$1\"");
    try resolveAll(std.testing.allocator, arena_state.allocator(), io, &list);
    try std.testing.expectEqual(@as(usize, 8), crowd.most_present);
    for (names, list) |name, host| {
        try std.testing.expectEqualStrings(name, host.alias);
        try std.testing.expectEqualStrings(name, host.hostname[0 .. host.hostname.len - ".example".len]);
    }
}

test "a cancelled read is not a missing config" {
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var paths_left: usize = 1000;
    try std.testing.expectError(error.Canceled, readAliases(std.testing.allocator, arena_state.allocator(), failing_io.openFile(error.Canceled), .{
        .home = null,
        .user_config = "/nonexistent-zzzbench/config",
    }));
    try std.testing.expectError(error.Canceled, globPaths(std.testing.allocator, failing_io.openDir(error.Canceled), "/nonexistent-zzzbench/*", 8, &paths_left));
    try std.testing.expectError(error.Canceled, globPaths(std.testing.allocator, failing_io.access(error.Canceled), "/*/nonexistent-zzzbench", 8, &paths_left));
    // A directory that cannot be opened matches nothing.
    var none = try globPaths(std.testing.allocator, failing_io.openDir(error.AccessDenied), "/nonexistent-zzzbench/*", 8, &paths_left);
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.paths.items.len);
}

/// A directory of SSH config files, standing for `~/.ssh`.
const TestConfig = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8 = "",

    fn init() !TestConfig {
        var config: TestConfig = .{ .tmp = std.testing.tmpDir(.{}), .arena_state = .init(std.testing.allocator) };
        errdefer config.deinit();
        try config.tmp.dir.createDirPath(std.testing.io, "d");
        config.root = try config.tmp.dir.realPathFileAlloc(std.testing.io, ".", config.arena_state.allocator());
        return config;
    }

    fn deinit(self: *TestConfig) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn print(self: *TestConfig, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena_state.allocator(), fmt, args);
    }

    fn write(self: *TestConfig, name: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    }

    /// The aliases read from `config`, whose relative includes are made
    /// absolute with `{root}`.
    fn read(self: *TestConfig, io: std.Io, limits: Limits) !Aliases {
        return readAliases(std.testing.allocator, self.arena_state.allocator(), io, .{
            .home = null,
            .user_config = try self.print("{s}/config", .{self.root}),
            .system_config = "/nonexistent-zzzbench",
            .limits = limits,
        });
    }

    fn expect(self: *TestConfig, limits: Limits, exceeded: ?Limit, names: []const []const u8) !void {
        const listed = try self.read(std.testing.io, limits);
        try std.testing.expectEqual(names.len, listed.names.len);
        for (names, listed.names) |want, got| try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(exceeded, listed.exceeded);
    }
};

/// `std.testing.io`, counting the files it is asked to open.
const Opens = struct {
    var count: usize = 0;
    var vtable: std.Io.VTable = undefined;

    fn open(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        count += 1;
        return std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
    }

    fn io() std.Io {
        count = 0;
        vtable = std.testing.io.vtable.*;
        vtable.dirOpenFile = open;
        return .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    }
};

test "includes that fan out at every level cost one read of each file" {
    var config = try TestConfig.init();
    defer config.deinit();
    // Two files a level, each including both of the next: 32 files, and
    // 65536 ways down to the last ones.
    for (1..17) |level| for ([_][]const u8{ "a", "b" }) |side| {
        try config.write(try config.print("{s}{d}", .{ side, level }), if (level == 16)
            try config.print("Host {s}16\n", .{side})
        else
            try config.print("Include {s}/a{d} {s}/b{d}\nHost {s}{d}\n", .{ config.root, level + 1, config.root, level + 1, side, level }));
    };
    try config.write("config", try config.print("Include {s}/a1 {s}/b1\nHost top\n", .{ config.root, config.root }));
    const listed = try config.read(Opens.io(), .{});
    try std.testing.expect(Opens.count < 100);
    try std.testing.expectEqual(@as(?Limit, null), listed.exceeded);
    // Down the first way to the bottom, then back up.
    try std.testing.expectEqual(@as(usize, 33), listed.names.len);
    for ([_][]const u8{ "a16", "b16", "a15", "b15", "a14" }, listed.names[0..5]) |want, got| try std.testing.expectEqualStrings(want, got);
    for ([_][]const u8{ "a1", "b1", "top" }, listed.names[30..]) |want, got| try std.testing.expectEqualStrings(want, got);
    try config.expect(.{ .files = 33 }, null, listed.names);
}

test "a file included twice lists its aliases once, where they came first" {
    var config = try TestConfig.init();
    defer config.deinit();
    try config.write("shared", "Host pi nas\n");
    try config.tmp.dir.symLink(std.testing.io, "shared", "link", .{});
    try config.write("config", try config.print("Host first nas\nInclude {s}/shared {s}/./link {s}/shared\nHost pi last\n", .{ config.root, config.root, config.root }));
    try config.expect(.{ .files = 2 }, null, &.{ "first", "nas", "pi", "last" });
}

test "a file first met at the depth limit is followed when met again nearer the top" {
    var config = try TestConfig.init();
    defer config.deinit();
    for (1..17) |depth| try config.write(try config.print("d{d}", .{depth}), try config.print("Host at-{d}\nInclude {s}/d{d}\n", .{ depth, config.root, depth + 1 }));
    try config.write("d17", "Host too-deep\n");
    try config.write("config", try config.print("Include {s}/d1\n", .{config.root}));
    const cut = try config.read(std.testing.io, .{});
    try std.testing.expectEqual(@as(usize, 16), cut.names.len);
    try std.testing.expectEqualStrings("at-16", cut.names[15]);
    try config.write("config", try config.print("Include {s}/d1 {s}/d16\n", .{ config.root, config.root }));
    const whole = try config.read(std.testing.io, .{});
    try std.testing.expectEqual(@as(usize, 17), whole.names.len);
    try std.testing.expectEqualStrings("too-deep", whole.names[16]);
}

test "at its file limit a listing is whole; one file more is left out, and named as why" {
    var config = try TestConfig.init();
    defer config.deinit();
    try config.write("d/1", "Host one\n");
    try config.write("d/2", "Host two\n");
    try config.write("d/3", "Host three\n");
    try config.write("config", try config.print("Include {s}/d/1 {s}/d/2 {s}/d/3 {s}/d/1\nHost last\n", .{ config.root, config.root, config.root, config.root }));
    try config.expect(.{ .files = 4 }, null, &.{ "one", "two", "three", "last" });
    try config.expect(.{ .files = 3 }, .files, &.{ "one", "two", "last" });
}

test "at its byte limits a listing is whole; a file one byte past them is left out" {
    var config = try TestConfig.init();
    defer config.deinit();
    const main_text = try config.print("Include {s}/d/1 {s}/d/2\nHost last\n", .{ config.root, config.root });
    try config.write("config", main_text);
    // Longer than `main_text`, whose length depends on where this checkout is.
    const name = try config.arena_state.allocator().alloc(u8, main_text.len);
    @memset(name, 'g');
    const long = try config.print("Host {s}\n", .{name});
    try config.write("d/1", long);
    try config.write("d/2", "Host two\n");
    try config.expect(.{ .file_bytes = long.len }, null, &.{ name, "two", "last" });
    try config.write("d/1", try config.print("{s}\n{s}", .{ "#" ** 512, long }));
    try config.expect(.{ .file_bytes = 513 + long.len }, null, &.{ name, "two", "last" });
    try config.expect(.{ .file_bytes = 512 + long.len }, .file_bytes, &.{ "two", "last" });

    try config.write("d/1", long);
    const total = main_text.len + long.len + "Host two\n".len;
    try config.expect(.{ .total_bytes = total }, null, &.{ name, "two", "last" });
    try config.expect(.{ .total_bytes = total - 1 }, .total_bytes, &.{ name, "last" });

    // A file given up on was read as far as it was allowed.
    const given_up = main_text.len + (long.len - 1) + "Host two\n".len;
    try config.expect(.{ .file_bytes = long.len - 1, .total_bytes = given_up }, .file_bytes, &.{ "two", "last" });
    try config.expect(.{ .file_bytes = long.len - 1, .total_bytes = given_up - 1 }, .file_bytes, &.{"last"});
}

test "at its match limit an include is whole; past it the first names are read" {
    var config = try TestConfig.init();
    defer config.deinit();
    // Created in an order that is neither lexical nor its reverse.
    for ([_][]const u8{ "30", "10", "50", "20", "40" }) |name| {
        try config.write(try config.print("d/{s}", .{name}), try config.print("Host h{s}\n", .{name}));
    }
    try config.write("config", try config.print("Include {s}/d/*\nHost last\n", .{config.root}));
    try config.expect(.{ .glob_matches = 5 }, null, &.{ "h10", "h20", "h30", "h40", "h50", "last" });
    try config.expect(.{ .glob_matches = 4 }, .glob_matches, &.{ "h10", "h20", "h30", "h40", "last" });
    try config.expect(.{ .glob_matches = 1 }, .glob_matches, &.{ "h10", "last" });
}

test "an include counts the files it leads to, not the directories on the way" {
    var config = try TestConfig.init();
    defer config.deinit();
    for (1..7) |i| try config.tmp.dir.createDirPath(std.testing.io, try config.print("d/{d}", .{i}));
    try config.write("d/not-a-directory", "Host never\n");
    try config.write("d/6/ssh_config", "Host six\n");
    try config.write("config", try config.print("Include {s}/d/*/ssh_config\nHost last\n", .{config.root}));
    try config.expect(.{ .glob_matches = 1 }, null, &.{ "six", "last" });
    try config.write("d/2/ssh_config", "Host two\n");
    try config.expect(.{ .glob_matches = 2 }, null, &.{ "two", "six", "last" });
    try config.expect(.{ .glob_matches = 1 }, .glob_matches, &.{ "two", "last" });
}

test "at its path limit a listing is whole; the include that runs past it is left out, and those after it" {
    var config = try TestConfig.init();
    defer config.deinit();
    for ([_][]const u8{ "1", "2", "3" }) |name| try config.write(try config.print("d/{s}", .{name}), try config.print("Host h{s}\n", .{name}));
    try config.write("other", "Host other\n");
    try config.write("config", try config.print("Include {s}/d/[12] {s}/other\nHost last\n", .{ config.root, config.root }));
    // The way down to `d`, all that is in it, matching or not, and `other`.
    var way: usize = 1;
    var components = std.mem.tokenizeScalar(u8, config.root, '/');
    while (components.next()) |_| way += 1;
    const paths = way + 3 + 1;
    try config.expect(.{ .paths = paths }, null, &.{ "h1", "h2", "other", "last" });
    try config.expect(.{ .paths = paths - 1 }, .paths, &.{ "h1", "h2", "last" });
    try config.expect(.{ .paths = paths - 2 }, .paths, &.{"last"});
}

test "repeated includes of the same directory stop at the path limit" {
    var config = try TestConfig.init();
    defer config.deinit();
    for (0..10) |i| try config.write(try config.print("d/{d}", .{i}), try config.print("Host h{d}\n", .{i}));
    var text: std.ArrayListUnmanaged(u8) = .empty;
    const line = try config.print("Include {s}/d/*\n", .{config.root});
    for (0..200) |_| try text.appendSlice(config.arena_state.allocator(), line);
    try config.write("config", text.items);
    const listed = try config.read(Opens.io(), .{ .paths = 100 });
    try std.testing.expectEqual(@as(usize, 10), listed.names.len);
    try std.testing.expectEqual(@as(?Limit, .paths), listed.exceeded);
    try std.testing.expect(Opens.count <= 100);
}

test "at its alias limit a listing is whole; one alias more is left out" {
    var config = try TestConfig.init();
    defer config.deinit();
    try config.write("config", "Host one two one\nHost three two\n");
    try config.expect(.{ .aliases = 3 }, null, &.{ "one", "two", "three" });
    try config.expect(.{ .aliases = 2 }, .aliases, &.{ "one", "two" });
    // Hidden aliases take no room.
    const listed = try readAliases(std.testing.allocator, config.arena_state.allocator(), std.testing.io, .{
        .home = null,
        .user_config = try config.print("{s}/config", .{config.root}),
        .system_config = "/nonexistent-zzzbench",
        .configured = &.{"one"},
        .exclude = &.{"tw*"},
        .limits = .{ .aliases = 1 },
    });
    try std.testing.expectEqual(@as(?Limit, null), listed.exceeded);
    try std.testing.expectEqual(@as(usize, 1), listed.names.len);
    try std.testing.expectEqualStrings("three", listed.names[0]);
}

test "a config past the default alias limit still lists that many hosts" {
    var config = try TestConfig.init();
    defer config.deinit();
    const count = (Limits{}).aliases + 1;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (0..count) |i| try text.appendSlice(config.arena_state.allocator(), try config.print("Host pi-{d}\n", .{i}));
    try config.tmp.dir.createDirPath(std.testing.io, ".ssh");
    try config.write(".ssh/config", text.items);
    const listed = try readAliases(std.testing.allocator, config.arena_state.allocator(), std.testing.io, .{
        .home = config.root,
        .user_config = try config.print("{s}/.ssh/config", .{config.root}),
        .system_config = "/nonexistent-zzzbench",
    });
    try std.testing.expectEqual(@as(?Limit, .aliases), listed.exceeded);
    try std.testing.expectEqual(count - 1, listed.names.len);
    try std.testing.expectEqualStrings("pi-1023", listed.names[count - 2]);

    // Whoever asks for the hosts has it said that some are missing.
    incomplete_said.store(false, .release);
    defer incomplete_said.store(false, .release);
    const found = try hosts(std.testing.allocator, config.arena_state.allocator(), std.testing.io, config.root, null, &.{});
    try std.testing.expectEqual(count - 1, found.len);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), incompleteNotice(&buf, .aliases));
}

test "hiding every SSH config host reads no SSH config" {
    var config = try TestConfig.init();
    defer config.deinit();
    try config.tmp.dir.createDirPath(std.testing.io, "zzzbench");
    try config.write("zzzbench/config.toml", "ssh_config_exclude = [\"*\"]\n");
    const listed = try hosts(std.testing.allocator, config.arena_state.allocator(), Opens.io(), config.root, config.root, &.{});
    try std.testing.expectEqual(@as(usize, 0), listed.len);
    // config.toml, and no other.
    try std.testing.expectEqual(@as(usize, 1), Opens.count);
}

test "an incomplete listing says which limit was met, once" {
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const lines = [_]struct { Limit, []const u8 }{
        .{ .files, "zzzbench: not every SSH config host is listed: more than 1024 files are included\n" },
        .{ .file_bytes, "zzzbench: not every SSH config host is listed: a file is larger than 1024 KiB\n" },
        .{ .total_bytes, "zzzbench: not every SSH config host is listed: the files are larger than 4096 KiB together\n" },
        .{ .glob_matches, "zzzbench: not every SSH config host is listed: an Include matches more than 512 files\n" },
        .{ .paths, "zzzbench: not every SSH config host is listed: following every Include takes more than 16384 paths\n" },
        .{ .aliases, "zzzbench: not every SSH config host is listed: there are more than 1024 (ssh_config_exclude in config.toml hides some)\n" },
    };
    for (lines) |line| {
        writer = .fixed(&buf);
        try writeIncomplete(&writer, line[0], .{});
        try std.testing.expectEqualStrings(line[1], writer.buffered());
    }
    incomplete_said.store(false, .release);
    defer incomplete_said.store(false, .release);
    try std.testing.expectEqualStrings(lines[0][1], incompleteNotice(&buf, .files).?);
    try std.testing.expectEqual(@as(?[]const u8, null), incompleteNotice(&buf, .files));
}

test "a line of nothing but empty quoted words ends, and an overlong word names nothing" {
    const text = "\"\" '' " ** 100_000 ++ "pi";
    var args = Args{ .text = text };
    try std.testing.expectEqualStrings("pi", args.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), args.next());

    const longest = "x" ** std.fs.max_path_bytes;
    var long = Args{ .text = longest ++ " " ++ longest ++ "y nas" };
    try std.testing.expectEqualStrings(longest, long.next().?);
    try std.testing.expectEqualStrings("nas", long.next().?);
}

fn readFanOut(gpa: std.mem.Allocator, user_config: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const listed = try readAliases(gpa, arena_state.allocator(), std.testing.io, .{
        .home = null,
        .user_config = user_config,
        .system_config = "/nonexistent-zzzbench",
        .limits = .{ .glob_matches = 2 },
    });
    try std.testing.expectEqual(@as(?Limit, .glob_matches), listed.exceeded);
    try std.testing.expectEqual(@as(usize, 3), listed.names.len);
    try std.testing.expectEqualStrings("last", listed.names[2]);
}

test "running out of memory while following includes frees what was read and lists nothing" {
    const failing_allocator = @import("../failing_allocator.zig");
    var config = try TestConfig.init();
    defer config.deinit();
    for ([_][]const u8{ "3", "1", "2" }) |name| {
        try config.tmp.dir.createDirPath(std.testing.io, try config.print("d/{s}", .{name}));
        try config.write(try config.print("d/{s}/ssh", .{name}), try config.print("Host h{s}\n", .{name}));
    }
    try config.write("config", try config.print("Include {s}/?/*/ssh\nHost last\n", .{config.root}));
    try failing_allocator.checkEach(readFanOut, .{try config.print("{s}/config", .{config.root})});
}
