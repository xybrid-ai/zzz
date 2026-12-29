//! One process-lifetime SSH resolution and one policy for every destination.
const std = @import("std");
const process = @import("process.zig");

pub const policy = [_][]const u8{
    "BatchMode=yes",       "ConnectTimeout=8",   "ServerAliveInterval=15",     "ServerAliveCountMax=3",
    "ControlMaster=no",    "ControlPath=none",   "ControlPersist=no",          "ClearAllForwardings=yes",
    "ForwardAgent=no",     "ForwardX11=no",      "ForkAfterAuthentication=no", "StdinNull=no",
    "SessionType=default", "RemoteCommand=none",
};
/// `ssh -T`, `-o` before each policy option, then `-- HOST COMMAND`.
pub const Argv = [5 + policy.len * 2][]const u8;
pub const Error = error{ SshMissing, SshUnusable, SshClientUnconfigured };

pub const Client = struct {
    path: []const u8 = "",
    version: []const u8 = "",
    failure: ?Error = error.SshClientUnconfigured,

    /// Storage belongs to the caller's process-lifetime arena. Failed validation
    /// is cached too, so reconnects never repeat a failed executable launch.
    /// An error says nothing about the client, and is not cached.
    pub fn init(arena: std.mem.Allocator, io: std.Io, path_env: ?[]const u8) error{ OutOfMemory, Canceled }!Client {
        const path = resolve(arena, io, path_env) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.SshMissing => return .{ .failure = error.SshMissing },
            else => return .{ .failure = error.SshUnusable },
        };
        const output = process.capture(arena, io, &.{ path, "-V" }, 2000, null) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return .{ .path = path, .failure = error.SshUnusable },
        };
        const version = std.mem.trim(u8, if (output.stderr.len > 0) output.stderr else output.stdout, " \t\r\n");
        const openssh = output.term == .exited and output.term.exited == 0 and std.mem.startsWith(u8, version, "OpenSSH_");
        if (!openssh) return .{ .path = path, .failure = error.SshUnusable };
        return .{ .path = path, .version = version, .failure = null };
    }

    /// `command` on `host`, under the policy. The result is `buf`, as it is for
    /// the two below, and its arguments borrow the client's path and the
    /// strings given here.
    pub fn argv(self: Client, buf: *Argv, host: []const u8, command: []const u8) Error![]const []const u8 {
        if (self.failure) |err| return err;
        buf[0..2].* = .{ self.path, "-T" };
        for (policy, 0..) |option, i| {
            buf[2 + i * 2] = "-o";
            buf[3 + i * 2] = option;
        }
        buf[buf.len - 3 ..].* = .{ "--", host, command };
        return buf;
    }

    /// The master of a login (`ssh_login`): the policy, with BatchMode off so
    /// ssh may ask its questions, and the multiplexing every later ssh to
    /// the host rides. `control_path` is `ControlPath=SOCKET`, alive as long
    /// as `buf` is in use.
    pub fn masterArgv(self: Client, buf: *Argv, host: []const u8, command: []const u8, control_path: []const u8) Error![]const []const u8 {
        const args = try self.argv(buf, host, command);
        buf[optionSlot("BatchMode=yes")] = "BatchMode=no";
        buf[optionSlot("ControlMaster=no")] = "ControlMaster=yes";
        buf[optionSlot("ControlPath=none")] = control_path;
        return args;
    }

    /// A session or command through a login's master: the same policy, the
    /// master's socket in place of `ControlPath=none`. BatchMode stays on, so
    /// with the master gone ssh connects on its own and fails at once
    /// instead of asking.
    pub fn viaMasterArgv(self: Client, buf: *Argv, host: []const u8, command: []const u8, control_path: []const u8) Error![]const []const u8 {
        const args = try self.argv(buf, host, command);
        buf[optionSlot("ControlPath=none")] = control_path;
        return args;
    }
};

/// Where `option` sits in an argv built by `Client.argv`.
fn optionSlot(comptime option: []const u8) usize {
    inline for (policy, 0..) |pinned, i| {
        if (comptime std.mem.eql(u8, pinned, option)) return 3 + i * 2;
    }
    @compileError("not a pinned option: " ++ option);
}

fn resolve(gpa: std.mem.Allocator, io: std.Io, path_env: ?[]const u8) ![]const u8 {
    const paths = path_env orelse return error.SshMissing;
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    var entries = std.mem.splitScalar(u8, paths, ':');
    var unusable = false;
    while (entries.next()) |entry| {
        const candidate = try std.fs.path.resolve(gpa, &.{ cwd, entry, "ssh" });
        defer gpa.free(candidate);
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (stat.kind != .file) {
            unusable = true;
            continue;
        }
        std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                unusable = true;
                continue;
            },
        };
        return try gpa.dupe(u8, candidate);
    }
    return if (unusable) error.SshUnusable else error.SshMissing;
}

/// The fix for a local client that cannot be used; null for any other error.
/// Static.
pub fn hint(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SshMissing => "install OpenSSH and put ssh on PATH, then restart zzzbench",
        error.SshUnusable => "ssh on PATH must be an executable OpenSSH client; fix it and restart zzzbench",
        else => null,
    };
}

/// A device row's transport state for the same errors. Static.
pub fn state(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SshMissing => "ssh-missing",
        error.SshUnusable => "ssh-unusable",
        else => null,
    };
}

test "one argv pins SSH ownership and keeps shell-sensitive inputs as arguments" {
    const client: Client = .{ .path = "/some path/ssh", .failure = null };
    var buf: Argv = undefined;
    const args = try client.argv(&buf, "pi", "echo '$value'");
    try std.testing.expectEqualStrings("/some path/ssh", args[0]);
    try std.testing.expectEqualStrings("-T", args[1]);
    for (policy, 0..) |option, i| try std.testing.expectEqualStrings(option, args[3 + i * 2]);
    try std.testing.expectEqualStrings("--", args[args.len - 3]);
    try std.testing.expectEqualStrings("echo '$value'", args[args.len - 1]);
}

test "a login's master and the commands through it change only their own options" {
    const client: Client = .{ .path = "/usr/bin/ssh", .failure = null };
    var plain_buf: Argv = undefined;
    const plain = try client.argv(&plain_buf, "pi", "cmd");
    var master_buf: Argv = undefined;
    const master = try client.masterArgv(&master_buf, "pi", "cmd", "ControlPath=/tmp/cm");
    var via_buf: Argv = undefined;
    const via = try client.viaMasterArgv(&via_buf, "pi", "cmd", "ControlPath=/tmp/cm");
    var master_changes: usize = 0;
    var via_changes: usize = 0;
    for (plain, master, via) |p, m, v| {
        master_changes += @intFromBool(!std.mem.eql(u8, p, m));
        via_changes += @intFromBool(!std.mem.eql(u8, p, v));
    }
    try std.testing.expectEqual(@as(usize, 3), master_changes);
    try std.testing.expectEqual(@as(usize, 1), via_changes);
    for ([_][]const u8{ "BatchMode=no", "ControlMaster=yes", "ControlPath=/tmp/cm", "ControlPersist=no", "ForkAfterAuthentication=no" }) |option| {
        var found = false;
        for (master) |arg| found = found or std.mem.eql(u8, arg, option);
        try std.testing.expect(found);
    }
    var via_has_batch = false;
    for (via) |arg| via_has_batch = via_has_batch or std.mem.eql(u8, arg, "BatchMode=yes");
    try std.testing.expect(via_has_batch);
}

test "resolution skips directories and nonexecutables and accepts a symlink" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/ssh");
    try tmp.dir.createDir(io, "b", .default_dir);
    const file = try tmp.dir.createFile(io, "b/ssh", .{});
    file.close(io);
    try tmp.dir.createDir(io, "c", .default_dir);
    try tmp.dir.symLink(io, "/bin/sh", "c/ssh", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const paths = try std.fmt.allocPrint(gpa, "{s}/a:{s}/b:{s}/c", .{ root, root, root });
    defer gpa.free(paths);
    const result = try resolve(gpa, io, paths);
    defer gpa.free(result);
    try std.testing.expect(std.mem.endsWith(u8, result, "/c/ssh"));
    try std.testing.expectError(error.SshMissing, resolve(gpa, io, null));
    const bad = try std.fmt.allocPrint(gpa, "{s}/a:{s}/b", .{ root, root });
    defer gpa.free(bad);
    try std.testing.expectError(error.SshUnusable, resolve(gpa, io, bad));
}

test "missing cached client never constructs a child launch" {
    var buf: Argv = undefined;
    const client: Client = .{ .failure = error.SshMissing };
    for (0..100) |_| try std.testing.expectError(error.SshMissing, client.argv(&buf, "pi", "true"));
}

test "invalid client identity and missing interpreter are cached as unusable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    for ([_][]const u8{ "#!/bin/sh\necho not-OpenSSH\n", "#!/no-such-zzzbench-interpreter\n" }) |body| {
        const file = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
        try file.writeStreamingAll(io, body);
        file.close(io);
        const client = try Client.init(arena.allocator(), io, root);
        try std.testing.expectEqual(error.SshUnusable, client.failure.?);
        var args: Argv = undefined;
        for (0..100) |_| try std.testing.expectError(error.SshUnusable, client.argv(&args, "pi", "true"));
    }
}

fn findFakeClient(arena: std.mem.Allocator, root: []const u8) !void {
    const client = try Client.init(arena, std.testing.io, root);
    try std.testing.expectEqual(@as(?Error, null), client.failure);
    try std.testing.expectEqualStrings("OpenSSH_9.9p1", client.version);
}

test "a client that cannot be looked up for want of memory is not an unusable one" {
    const failing_allocator = @import("failing_allocator.zig");
    const failing_io = @import("failing_io.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, "#!/bin/sh\necho OpenSSH_9.9p1 >&2\n");
    file.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try failing_allocator.checkEachInArena(findFakeClient, .{root});

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try std.testing.expectError(error.Canceled, Client.init(arena_state.allocator(), failing_io.spawn(error.Canceled), root));
    // A program that will not start stays the client's own fault.
    const refused = try Client.init(arena_state.allocator(), failing_io.spawn(error.AccessDenied), root);
    try std.testing.expectEqual(error.SshUnusable, refused.failure.?);
}
