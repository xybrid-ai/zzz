//! The hosts this Mac's OpenSSH knows by name: every alias in
//! `~/.ssh/config` and `/etc/ssh/ssh_config`, with the files they include,
//! offered as devices without a line of zzzbench config.
//!
//! Only names are read here — `Host` lines without a wildcard — the way
//! OpenSSH reads `Include` (globs, `~`, paths relative to `~/.ssh` or
//! `/etc/ssh`, at most 16 deep). What an alias means, its address and how it
//! is reached, comes from `ssh -G`: OpenSSH evaluates its own config, `Match`
//! blocks and all, and nothing is guessed. Nothing is contacted.

const std = @import("std");

const config_file = @import("../config_file.zig");
const device = @import("device.zig");
const ssh_client = @import("../ssh_client.zig");
const process = @import("../process.zig");
const ssh_transport = @import("../ssh_transport.zig");
const workers = @import("workers.zig");

/// One alias, as `ssh -G` resolves it.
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
const max_file_bytes = 1024 * 1024;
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
/// `ssh_config_exclude` in config.toml, and not a code forge.
pub fn hosts(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    config_home: ?[]const u8,
    configured: []const []const u8,
) Error![]const Host {
    const exclude = try excludePatterns(gpa, arena, io, home, config_home);
    var user_config_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user_config: ?[]const u8 = if (home) |h|
        std.fmt.bufPrint(&user_config_buf, "{s}/.ssh/config", .{h}) catch null
    else
        null;
    const aliases = try readAliases(arena, io, .{ .home = home, .user_config = user_config });
    var kept: std.ArrayListUnmanaged(Host) = .empty;
    for (aliases) |alias| {
        if (contains(configured, alias) or excluded(exclude, alias)) continue;
        try kept.append(arena, .{ .alias = alias });
    }
    try resolveAll(gpa, arena, io, kept.items);
    var listed: usize = 0;
    for (kept.items) |host| {
        if (isForge(host.alias) or isForge(host.hostname)) continue;
        kept.items[listed] = host;
        listed += 1;
    }
    return kept.items[0..listed];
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
            std.debug.print("zzzbench: config.toml: ssh_config_exclude is not a list of strings ({s})\n", .{@errorName(e)});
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

pub const Sources = struct {
    home: ?[]const u8,
    /// `~/.ssh/config`; null reads only the system file.
    user_config: ?[]const u8,
    system_config: []const u8 = "/etc/ssh/ssh_config",
};

/// Every concrete alias, in file order, each once.
pub fn readAliases(arena: std.mem.Allocator, io: std.Io, sources: Sources) Error![]const []const u8 {
    var reader: Reader = .{ .arena = arena, .io = io, .home = sources.home };
    if (sources.user_config) |path| try reader.readFile(path, .user, 0);
    try reader.readFile(sources.system_config, .system, 0);
    return reader.aliases.items;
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
    arena: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    aliases: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Files being read, outermost first: an include of one of them is a cycle.
    stack: [max_depth + 1][]const u8 = undefined,
    stack_len: usize = 0,

    fn readFile(self: *Reader, path: []const u8, scope: Scope, depth: usize) Error!void {
        if (depth > max_depth) return;
        for (self.stack[0..self.stack_len]) |open| {
            if (std.mem.eql(u8, open, path)) return;
        }
        // A missing or unreadable file is skipped, as OpenSSH skips one.
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return,
        };
        self.stack[self.stack_len] = path;
        self.stack_len += 1;
        defer self.stack_len -= 1;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try self.readLine(line, scope, depth);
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
        if (!ssh_transport.validHost(pattern)) return;
        if (contains(self.aliases.items, pattern)) return;
        try self.aliases.append(self.arena, try self.arena.dupe(u8, pattern));
    }

    fn include(self: *Reader, arg: []const u8, scope: Scope, depth: usize) Error!void {
        var base_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = expandPath(self.arena, arg, self.home, scope.base(self.home, &base_buf)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const files = try globPaths(self.arena, self.io, path);
        for (files) |file| try self.readFile(file, scope, depth + 1);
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

    fn next(self: *Args) ?[]const u8 {
        while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == '\t')) self.pos += 1;
        if (self.pos >= self.text.len or self.text[self.pos] == '#') return null;
        var len: usize = 0;
        var quote: ?u8 = null;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const c = self.text[self.pos];
            if (quote) |q| {
                if (c == q) quote = null else if (len < self.buf.len) {
                    self.buf[len] = c;
                    len += 1;
                }
                continue;
            }
            if (c == ' ' or c == '\t') break;
            if (c == '"' or c == '\'') {
                quote = c;
                continue;
            }
            if (len < self.buf.len) {
                self.buf[len] = c;
                len += 1;
            }
        }
        if (len == 0) return self.next();
        return self.buf[0..len];
    }
};

/// `~/x` under the home directory; a relative path under `base`.
fn expandPath(arena: std.mem.Allocator, arg: []const u8, home: ?[]const u8, base: ?[]const u8) ![]const u8 {
    if (std.mem.eql(u8, arg, "~")) return arena.dupe(u8, home orelse return error.NoHome);
    if (std.mem.startsWith(u8, arg, "~/")) return std.fmt.allocPrint(arena, "{s}/{s}", .{ home orelse return error.NoHome, arg[2..] });
    if (std.fs.path.isAbsolute(arg)) return arena.dupe(u8, arg);
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ base orelse return error.NoHome, arg });
}

/// The files an absolute pattern names, in lexical order, as glob(3) gives
/// them: `*`, `?` and `[...]` in any component, never matching a leading
/// dot unless the pattern has one. A path without wildcards is itself.
fn globPaths(arena: std.mem.Allocator, io: std.Io, pattern: []const u8) Error![]const []const u8 {
    if (std.mem.indexOfAny(u8, pattern, "*?[") == null) {
        const one = try arena.alloc([]const u8, 1);
        one[0] = pattern;
        return one;
    }
    var found: std.ArrayListUnmanaged([]const u8) = .empty;
    var prefixes: std.ArrayListUnmanaged([]const u8) = .empty;
    try prefixes.append(arena, "");
    var components = std.mem.tokenizeScalar(u8, pattern, '/');
    while (components.next()) |component| {
        const last = components.peek() == null;
        var next_prefixes: std.ArrayListUnmanaged([]const u8) = .empty;
        for (prefixes.items) |prefix| {
            if (std.mem.indexOfAny(u8, component, "*?[") == null) {
                try next_prefixes.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, component }));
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
                if (entry.name[0] == '.' and component[0] != '.') continue;
                if (!globMatch(component, entry.name)) continue;
                try next_prefixes.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.name }));
            }
        }
        if (last) {
            try found.appendSlice(arena, next_prefixes.items);
        }
        prefixes = next_prefixes;
    }
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// fnmatch(3) without flags: `*`, `?`, and `[...]` with ranges and `!` or `^`
/// negation.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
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
    const aliases = try readAliases(arena.allocator(), io, .{ .home = null, .user_config = path, .system_config = "/nonexistent-zzzbench" });
    try std.testing.expectEqual(@as(usize, 4), aliases.len);
    try std.testing.expectEqualStrings("pi", aliases[0]);
    try std.testing.expectEqualStrings("nas", aliases[1]);
    try std.testing.expectEqualStrings("quoted-box", aliases[2]);
    try std.testing.expectEqualStrings("other", aliases[3]);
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
    const aliases = try readAliases(a, io, .{ .home = home, .user_config = user, .system_config = "/nonexistent-zzzbench" });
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
    const aliases = try readAliases(arena.allocator(), std.testing.io, .{
        .home = "/nonexistent-zzzbench",
        .user_config = "/nonexistent-zzzbench/.ssh/config",
        .system_config = "/nonexistent-zzzbench/ssh_config",
    });
    try std.testing.expectEqual(@as(usize, 0), aliases.len);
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
    try std.testing.expectError(error.Canceled, readAliases(arena_state.allocator(), failing_io.openFile(error.Canceled), .{
        .home = null,
        .user_config = "/nonexistent-zzzbench/config",
    }));
    try std.testing.expectError(error.Canceled, globPaths(arena_state.allocator(), failing_io.openDir(error.Canceled), "/nonexistent-zzzbench/*"));
    // A directory that cannot be opened matches nothing.
    const none = try globPaths(arena_state.allocator(), failing_io.openDir(error.AccessDenied), "/nonexistent-zzzbench/*");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
