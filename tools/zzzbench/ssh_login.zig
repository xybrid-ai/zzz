//! A login to an SSH host that wants something a person types: a password,
//! a one-time code, a key's passphrase, a jump host's password, or a yes to
//! a host key it has never seen.
//!
//! The bench never handles the secret. It starts one ssh for the host, the
//! *master*, and steps aside: OpenSSH asks on the terminal in its own words,
//! and the bench waits for the master's first line, which says the login
//! went through and the host's shell is quiet. Every later ssh to the host —
//! the bootstrap, uploads, each probe session, reconnects — passes the
//! master's `ControlPath` and rides its connection, BatchMode still on. One
//! login per host per bench run, and none behind the screen.
//!
//! The master lives as long as the bench and no longer. Its input is a pipe
//! the bench never writes: when the bench goes, however it goes, the pipe
//! closes, the master's own command ends, and the master leaves once its
//! last session has. `shutdownAll` does the same on a normal exit, then
//! escalates to TERM and KILL.
//!
//! While ssh asks, its process group is the terminal's foreground group, so
//! a Ctrl-C there ends that login and nothing else: not the bench, and not
//! the master of a host logged in to before. The bench takes the terminal
//! back afterwards.

const std = @import("std");

const process = @import("process.zig");
const ssh_client = @import("ssh_client.zig");
const ssh_store = @import("ssh_store.zig");
const ssh_transport = @import("ssh_transport.zig");
const Stderr = @import("stand_in.zig").Stderr;
const tty = @import("tty.zig");

/// `zzzbench --internal-login-terminal -- SSH ARGV...`: a master's first
/// step, which makes its own process group the terminal's foreground group
/// and then becomes ssh (`terminalTrampoline`).
const trampoline_flag = "--internal-login-terminal";

/// What the master runs on the host: the quiet-shell marker, then nothing
/// until its input ends.
const master_command = "sh -c 'printf \"%s\\n\" " ++ ssh_store.marker ++ "; exec cat >/dev/null'";

/// A person types slowly; a host's own LoginGraceTime usually ends a login
/// left alone before this does.
const login_timeout_ns: i128 = 10 * std.time.ns_per_min;

/// How long ssh's stderr is read after its exit for what it left there, which
/// is a pipe's worth. Only a process it started that goes on writing gets
/// there.
const drain_ns: i128 = std.time.ns_per_s;

/// How long a master gets to leave once its input has ended, and again once
/// it has been sent SIGTERM: the session supervisor's graces.
const exit_grace_ms: u32 = 2000;

/// The view that holds the terminal, when one does: a login steps out of
/// it while ssh asks, and back in after.
pub const Terminal = struct {
    context: *anyopaque,
    leave: *const fn (context: *anyopaque) void,
    enter: *const fn (context: *anyopaque) void,
};

/// The main thread's, which draws the view and runs every login.
var terminal_owner: ?Terminal = null;

/// The owner's context is borrowed until the next call.
pub fn setTerminalOwner(owner: ?Terminal) void {
    terminal_owner = owner;
}

const Master = struct {
    host: []const u8,
    /// `ControlPath=SOCKET`, the option every later ssh to `host` takes.
    control_path: []const u8,
    child: std.process.Child,
    io: std.Io,
    /// ssh has left; later ssh to the host connect on their own.
    gone: std.atomic.Value(bool) = .init(false),
    /// The bench is exiting (`shutdownAll`).
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
};

const max_masters = 16;
var registry_mutex: std.Io.Mutex = .init;
/// Guarded by `registry_mutex`. A master is never freed, so one found here is
/// good without the lock.
var masters: [max_masters]?*Master = @splat(null);

pub const State = enum {
    /// Never logged in to during this run.
    none,
    live,
    /// Logged in to, and the master has left: a network drop, a reboot.
    gone,
};

/// The `ControlPath=` option of `host`'s live master, if it has one. The text
/// is never freed; the socket it names is gone once the master has left.
pub fn controlPath(host: []const u8) ?[]const u8 {
    const master = find(host) orelse return null;
    if (master.gone.load(.acquire)) return null;
    return master.control_path;
}

pub fn state(host: []const u8) State {
    const master = find(host) orelse return .none;
    return if (master.gone.load(.acquire)) .gone else .live;
}

fn find(host: []const u8) ?*Master {
    const io = ssh_transport.appIo() orelse return null;
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    for (masters) |entry| {
        const master = entry orelse continue;
        if (std.mem.eql(u8, master.host, host)) return master;
    }
    return null;
}

/// Whether ssh has anywhere to ask: a person at this terminal, or an askpass
/// program the user set up (`SSH_ASKPASS_REQUIRE=force`).
fn canPrompt() bool {
    if (askpassForced()) return true;
    return std.c.isatty(std.posix.STDIN_FILENO) != 0 and std.c.isatty(std.posix.STDERR_FILENO) != 0;
}

fn askpassForced() bool {
    const require = std.c.getenv("SSH_ASKPASS_REQUIRE") orelse return false;
    const program = std.c.getenv("SSH_ASKPASS") orelse return false;
    return std.mem.eql(u8, std.mem.span(require), "force") and std.mem.span(program).len > 0;
}

/// Log in to `host`, unless a live master already serves it. `label` and
/// `address` name it for the person typing.
pub fn ensure(io: std.Io, host: []const u8, label: []const u8, address: []const u8) !void {
    if (controlPath(host) != null) return;
    if (!canPrompt()) {
        tty.diag(
            "zzzbench: {f} needs a login (a password, or a new host key to confirm), and ssh can ask only in an " ++
                "interactive terminal; run zzzbench there, or authorize this machine's key: ssh-copy-id {f}\n",
            .{ tty.safe(label), tty.safe(host) },
        );
        return error.SshLoginNeeded;
    }
    try login(io, host, label, address);
}

fn login(io: std.Io, host: []const u8, label: []const u8, address: []const u8) !void {
    const page = std.heap.page_allocator;
    const socket = try socketPath(io, host);
    // A socket left by a killed bench that had this pid would make the new
    // master run without multiplexing.
    _ = std.c.unlink(socket);
    const control_path = try std.fmt.allocPrint(page, "ControlPath={s}", .{socket});
    var ssh_buf: ssh_client.Argv = undefined;
    const ssh_args = try ssh_transport.clientInfo().masterArgv(&ssh_buf, host, master_command, control_path);
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = try std.process.executablePath(io, &exe_buf);
    var argv_buf: [3 + @typeInfo(ssh_client.Argv).array.len][]const u8 = undefined;
    argv_buf[0..3].* = .{ exe_buf[0..exe_len], trampoline_flag, "--" };
    @memcpy(argv_buf[3..][0..ssh_args.len], ssh_args);

    if (terminal_owner) |owner| owner.leave(owner.context);
    defer if (terminal_owner) |owner| owner.enter(owner.context);
    tty.diag("zzzbench: logging in to {f}{s}{f}{s} — ssh asks below; Ctrl-C skips this host\n", .{
        tty.safe(label),
        if (address.len > 0) " (" else "",
        tty.safe(address),
        if (address.len > 0) ")" else "",
    });

    // The master's group takes the terminal; writing to it or taking it back
    // from the background must not stop the bench.
    var ignore_ttou: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var saved_ttou: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TTOU, &ignore_ttou, &saved_ttou);
    defer std.posix.sigaction(std.posix.SIG.TTOU, &saved_ttou, null);

    // The user's own environment: ssh may ask here, on the terminal or
    // through an askpass program the user chose.
    var child = try process.spawn(io, .{
        .argv = argv_buf[0 .. 3 + ssh_args.len],
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const outcome = awaitLogin(io, &child) catch |err| {
        reclaimTerminal();
        process.cleanup(&child, io);
        return err;
    };
    reclaimTerminal();
    switch (outcome) {
        .ready => {},
        .cancelled => {
            process.cleanup(&child, io);
            tty.diag("zzzbench: {f}: login cancelled\n", .{tty.safe(label)});
            return error.SshLoginCancelled;
        },
        .shell_output => {
            process.cleanup(&child, io);
            tty.diag("zzzbench: {f}: its shell prints text before running a command; the probe's stream needs a quiet one, as scp's does\n", .{tty.safe(label)});
            return error.SshShellOutput;
        },
        .timeout => {
            process.cleanup(&child, io);
            tty.diag("zzzbench: {f}: the login did not finish within 10 minutes\n", .{tty.safe(label)});
            return error.SshLoginFailed;
        },
        .failed => |failure| {
            process.cleanup(&child, io);
            tty.diag("zzzbench: {f}: login failed: {s} — {s}\n", .{ tty.safe(label), failure.state(), failure.hint() });
            return error.SshLoginFailed;
        },
    }
    register(io, host, control_path, child) catch |err| {
        process.cleanup(&child, io);
        return err;
    };
}

const Outcome = union(enum) {
    ready,
    shell_output,
    cancelled,
    timeout,
    failed: ssh_transport.Failure,
};

/// Until the master's first line arrives or ssh leaves. ssh's own messages
/// ("Permission denied, please try again.") are passed on to the terminal
/// as they come; its prompts go to the terminal directly.
fn awaitLogin(io: std.Io, child: *std.process.Child) !Outcome {
    var out_buf: [512]u8 = undefined;
    var out_len: usize = 0;
    var relay: Relay = .{};
    var open = [2]bool{ true, true };
    const deadline_ns = process.now() + login_timeout_ns;
    while (true) {
        if (process.now() >= deadline_ns) return .timeout;
        var pfds: [2]std.posix.pollfd = undefined;
        var which: [2]usize = undefined;
        var count: usize = 0;
        for ([_]?std.Io.File{ child.stdout, child.stderr }, 0..) |file, i| {
            if (!open[i]) continue;
            pfds[count] = .{ .fd = file.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            which[count] = i;
            count += 1;
        }
        if (count > 0) {
            _ = try std.posix.poll(pfds[0..count], 100);
        } else {
            try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        }
        for (pfds[0..count], which[0..count]) |pfd, i| {
            if (pfd.revents == 0) continue;
            var chunk: [1024]u8 = undefined;
            const n = std.posix.read(pfd.fd, &chunk) catch 0;
            if (n == 0) {
                open[i] = false;
                continue;
            }
            if (i == 1) {
                relay.add(chunk[0..n]);
                continue;
            }
            const room = out_buf.len - out_len;
            @memcpy(out_buf[out_len..][0..@min(room, n)], chunk[0..@min(room, n)]);
            out_len += @min(room, n);
            if (std.mem.indexOf(u8, out_buf[0..out_len], ssh_store.marker ++ "\n") != null) {
                relay.flush();
                ssh_store.expectQuietShell(out_buf[0..out_len]) catch return .shell_output;
                return .ready;
            }
            if (out_len == out_buf.len) return .shell_output;
        }
        if (try process.poll(child)) |term| {
            if (open[1]) relay.drain(child.stderr.?.handle, .within(drain_ns));
            relay.flush();
            return switch (term) {
                // Ctrl-C at ssh's prompt: it restores the terminal and dies
                // of the signal.
                .signal => |sig| if (sig == std.posix.SIG.INT) .cancelled else .{ .failed = .other },
                else => .{ .failed = ssh_transport.classify(relay.tail()) },
            };
        }
    }
}

/// ssh's stderr during a login: passed on line by line, sanitized — a
/// host's banner is the host's text — and its tail kept to classify a
/// failure.
const Relay = struct {
    line: [512]u8 = undefined,
    line_len: usize = 0,
    /// Bytes of the current line that `line` had no room for.
    line_cut: usize = 0,
    kept: [4096]u8 = undefined,
    kept_len: usize = 0,

    fn add(self: *Relay, bytes: []const u8) void {
        for (bytes) |c| {
            self.keep(c);
            if (c == '\n') {
                self.flush();
                continue;
            }
            if (c == '\r') continue;
            if (self.line_len < self.line.len) {
                self.line[self.line_len] = c;
                self.line_len += 1;
            } else self.line_cut += 1;
        }
    }

    /// What is left in `fd` now that ssh has gone: to its end, or until nothing
    /// is waiting, since a process ssh started may still hold it open.
    fn drain(self: *Relay, fd: std.posix.fd_t, limits: process.Limits) void {
        while (true) {
            // Out of time or unreadable, what has been read is all there is
            // to tell the failure by.
            limits.check() catch return;
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&pfd, 0) catch 0) == 0) return;
            var chunk: [1024]u8 = undefined;
            const n = std.posix.read(fd, &chunk) catch 0;
            if (n == 0) return;
            self.add(chunk[0..n]);
        }
    }

    fn keep(self: *Relay, c: u8) void {
        if (self.kept_len == self.kept.len) {
            std.mem.copyForwards(u8, self.kept[0 .. self.kept.len - 1], self.kept[1..]);
            self.kept_len -= 1;
        }
        self.kept[self.kept_len] = c;
        self.kept_len += 1;
    }

    fn flush(self: *Relay) void {
        if (self.line_len == 0) return;
        const line = tty.safe(self.line[0..self.line_len]);
        if (self.line_cut == 0) tty.diag("{f}\n", .{line}) else tty.diag("{f} [{d} B more]\n", .{ line, self.line_cut });
        self.line_len = 0;
        self.line_cut = 0;
    }

    fn tail(self: *const Relay) []const u8 {
        return self.kept[0..self.kept_len];
    }
};

fn register(io: std.Io, host: []const u8, control_path: []const u8, child: std.process.Child) !void {
    const page = std.heap.page_allocator;
    const master = try page.create(Master);
    errdefer page.destroy(master);
    master.* = .{ .host = try page.dupe(u8, host), .control_path = control_path, .child = child, .io = io };
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    // A host logged in to again replaces its gone master, whose watcher has
    // finished.
    const slot = for (&masters) |*entry| {
        if (entry.*) |old| {
            if (std.mem.eql(u8, old.host, host) and old.gone.load(.acquire)) break entry;
        }
    } else for (&masters) |*entry| {
        if (entry.* == null) break entry;
    } else return error.TooManySshLogins;
    // Watched before it is listed: a master with no watcher would be
    // offered to every later ssh with nothing to notice it leave.
    master.thread = try std.Thread.spawn(.{}, watch, .{master});
    if (slot.*) |old| if (old.thread) |thread| thread.join();
    slot.* = master;
}

/// A master's own thread, from its login until it leaves: it drains ssh's
/// output so ssh never blocks on a full pipe, notices ssh leaving, and ends
/// it when the bench exits.
fn watch(master: *Master) void {
    var open = [2]bool{ true, true };
    while (!master.stop.load(.acquire)) {
        const term = process.poll(&master.child) catch {
            master.child.id = null;
            break;
        };
        if (term != null) break;
        var pfds: [2]std.posix.pollfd = undefined;
        var count: usize = 0;
        for ([_]?std.Io.File{ master.child.stdout, master.child.stderr }, 0..) |file, i| {
            if (!open[i]) continue;
            pfds[count] = .{ .fd = file.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        if (count == 0) {
            std.Io.sleep(master.io, .fromMilliseconds(250), .awake) catch {};
            continue;
        }
        _ = std.posix.poll(pfds[0..count], 250) catch {};
        for (pfds[0..count]) |pfd| {
            if (pfd.revents == 0) continue;
            var drain: [1024]u8 = undefined;
            const n = std.posix.read(pfd.fd, &drain) catch 0;
            if (n == 0) open[if (pfd.fd == master.child.stdout.?.handle) 0 else 1] = false;
        }
    }
    const stopping = master.stop.load(.acquire);
    if (stopping) end(master);
    process.closePipes(&master.child, master.io);
    master.gone.store(true, .release);
}

/// The bench is exiting: the master's input ends, and with its sessions gone
/// it leaves; one that does not is sent SIGTERM, then SIGKILL.
fn end(master: *Master) void {
    if (master.child.stdin) |stdin| {
        stdin.close(master.io);
        master.child.stdin = null;
    }
    if (master.child.id == null) return;
    const deadline_ns = process.now() + @as(i128, exit_grace_ms) * std.time.ns_per_ms;
    while (process.now() < deadline_ns) {
        if ((process.poll(&master.child) catch return) != null) return;
        std.Io.sleep(master.io, .fromMilliseconds(10), .awake) catch {};
    }
    process.end(&master.child, master.io, exit_grace_ms) catch {
        process.cleanup_unverified.store(true, .release);
    };
}

/// End every master, after the sessions riding them have ended
/// (`ssh_transport.shutdownAll`).
pub fn shutdownAll() void {
    const io = ssh_transport.appIo() orelse return;
    var running: [max_masters]?*Master = @splat(null);
    {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);
        for (masters, &running) |entry, *slot| {
            const master = entry orelse continue;
            master.stop.store(true, .release);
            slot.* = master;
        }
    }
    for (running) |entry| {
        const master = entry orelse continue;
        if (master.thread) |thread| thread.join();
        master.thread = null;
    }
}

/// `~/.cache/zzzbench/ssh/PID-HASH`, in a directory only this user can
/// reach: whoever can connect to the socket has the logged-in connection.
/// Falls back to `/tmp/zzzbench-UID` when the cache path is too long for a
/// socket or has characters ssh would read as tokens.
fn socketPath(io: std.Io, host: []const u8) ![:0]const u8 {
    const page = std.heap.page_allocator;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(host, &digest, .{});
    const tag = std.fmt.bytesToHex(digest[0..4].*, .lower);
    const pid = std.c.getpid();
    if (cacheDir(page)) |dir| {
        if (privateDir(io, dir)) {
            const path = try std.fmt.allocPrintSentinel(page, "{s}/{d}-{s}", .{ dir, pid, &tag }, 0);
            if (usableSocketPath(path)) return path;
        }
    }
    const fallback = try std.fmt.allocPrint(page, "/tmp/zzzbench-{d}", .{std.c.getuid()});
    if (!privateDir(io, fallback)) return error.NoPrivateSocketDirectory;
    const path = try std.fmt.allocPrintSentinel(page, "{s}/{d}-{s}", .{ fallback, pid, &tag }, 0);
    if (!usableSocketPath(path)) return error.NoPrivateSocketDirectory;
    return path;
}

fn cacheDir(allocator: std.mem.Allocator) ?[]const u8 {
    if (std.c.getenv("XDG_CACHE_HOME")) |base| return std.fmt.allocPrint(allocator, "{s}/zzzbench/ssh", .{std.mem.span(base)}) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.allocPrint(allocator, "{s}/.cache/zzzbench/ssh", .{std.mem.span(home)}) catch null;
}

/// A socket path must fit `sun_path` with ssh's own temporary suffix
/// (`.` and up to 20 digits), and hold nothing ssh would expand (`%`) or
/// split.
fn usableSocketPath(path: []const u8) bool {
    return path.len <= 80 and std.mem.indexOfAny(u8, path, " \t\"'%\\") == null;
}

/// `path` made, or found, as a directory of this user's that nobody else
/// can enter. Only the owner may chmod, and a symlink is refused.
fn privateDir(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().createDirPath(io, path) catch return false;
    var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return false;
    if (std.c.chmod(z, 0o700) != 0) return false;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .directory and stat.permissions.toMode() & 0o077 == 0;
}

extern "c" fn tcsetpgrp(fd: std.c.fd_t, pgrp: std.c.pid_t) c_int;
extern "c" fn getpgrp() std.c.pid_t;

/// Give the terminal back to the bench's own process group, if a master's
/// group took it.
fn reclaimTerminal() void {
    if (std.c.isatty(std.posix.STDIN_FILENO) != 0) {
        _ = tcsetpgrp(std.posix.STDIN_FILENO, getpgrp());
        return;
    }
    const fd = std.c.open("/dev/tty", .{ .ACCMODE = .RDWR });
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    _ = tcsetpgrp(fd, getpgrp());
}

/// The master's first step, run by `main` before anything else: returns at
/// once for any command line but `zzzbench --internal-login-terminal --
/// ARGV...`, and never returns for that one.
///
/// It runs as the leader of a new process group (`spawn`'s `.pgid = 0`) and
/// makes that group the terminal's foreground group, so ssh can ask there
/// and a Ctrl-C reaches only it. Job-control stops are ignored: ssh's
/// prompt redraws after one, and a stopped login would hang where the bench
/// cannot see it.
///
/// It says what goes wrong on its own stderr, which `Relay` reads and
/// filters.
pub fn terminalTrampoline(args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) void {
    if (args.len < 2 or !std.mem.eql(u8, std.mem.span(args[1]), trampoline_flag)) return;
    if (args.len < 4 or !std.mem.eql(u8, std.mem.span(args[2]), "--")) {
        std.debug.print("zzzbench: usage: zzzbench {s} -- ARGV...\n", .{trampoline_flag});
        std.process.exit(2);
    }
    var ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for ([_]std.posix.SIG{ std.posix.SIG.TTOU, std.posix.SIG.TTIN, std.posix.SIG.TSTP }) |sig| std.posix.sigaction(sig, &ignore, null);
    const fd = std.c.open("/dev/tty", .{ .ACCMODE = .RDWR });
    if (fd >= 0) {
        _ = tcsetpgrp(fd, getpgrp());
        _ = std.c.close(fd);
    }
    // The kernel's argv ends in a null after its last entry, so its tail is
    // a ready argv for execve, and the environment passes through untouched.
    const argv: [*:null]const ?[*:0]const u8 = @ptrCast(args[3..].ptr);
    _ = std.c.execve(args[3], argv, envp);
    std.debug.print("zzzbench: cannot execute {s}\n", .{args[3]});
    std.process.exit(127);
}

test "a socket path fits sun_path with ssh's suffix and holds no ssh token" {
    try std.testing.expect(usableSocketPath("/Users/example/.cache/zzzbench/ssh/12345-1a2b3c4d"));
    try std.testing.expect(!usableSocketPath("/Users/example/.cache/zzzbench/ssh/12345-%h"));
    try std.testing.expect(!usableSocketPath("/Users/example user/.cache/zzzbench/ssh/12345-1a2b3c4d"));
    try std.testing.expect(!usableSocketPath("/" ++ "x" ** 90));
}

test "a private directory is made owner-only, and a symlink is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/a/ssh", .{root});
    defer std.testing.allocator.free(dir);
    try std.testing.expect(privateDir(io, dir));
    const stat = try std.Io.Dir.cwd().statFile(io, dir, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
    try tmp.dir.symLink(io, dir, "link", .{});
    const link = try std.fmt.allocPrint(std.testing.allocator, "{s}/link", .{root});
    defer std.testing.allocator.free(link);
    try std.testing.expect(!privateDir(io, link));
}

test "ssh's messages during a login are passed on whole and their tail kept" {
    var relay: Relay = .{};
    relay.add("Permission denied, please try again.\r\nuser@pi: Permission denied (publickey,pass");
    relay.add("word).\r\n");
    try std.testing.expectEqual(ssh_transport.Failure.password, ssh_transport.classify(relay.tail()));
    try std.testing.expectEqual(@as(usize, 0), relay.line_len);
}

test "a login that failed is told by ssh's last line, however much came before it" {
    const wait = @cImport({
        @cInclude("sys/wait.h");
    });
    const io = std.testing.io;
    // Nothing, less than one read, exactly one, several, and more than is kept.
    inline for (.{ 0, 100, 1023, 1024, 3000, 5000 }) |banner_bytes| {
        const banner = if (banner_bytes == 0) "" else std.fmt.comptimePrint("printf '%0{d}d\\n' 0 >&2; ", .{banner_bytes});
        const denied = "user@example-pi: Permission denied (publickey,password).";
        var child = try process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", banner ++ "echo '" ++ denied ++ "' >&2; exit 255" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer process.cleanup(&child, io);
        // All of it is in the pipe and ssh is gone before the first look. The
        // exit is left for `awaitLogin` to collect.
        var info = std.mem.zeroes(wait.siginfo_t);
        try std.testing.expectEqual(0, wait.waitid(wait.P_PID, @intCast(child.id.?), &info, wait.WEXITED | wait.WNOWAIT));

        var stderr: Stderr = try .begin();
        defer stderr.deinit();
        const outcome = try awaitLogin(io, &child);
        const said = try stderr.take();
        try std.testing.expectEqual(Outcome{ .failed = .password }, outcome);
        try std.testing.expect(std.mem.endsWith(u8, said, denied ++ "\n"));
    }
}

test "what ssh left in its stderr is read without waiting for another process to close it" {
    const io = std.testing.io;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const theirs: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer theirs.close(io);
    const ours: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer ours.close(io);
    try theirs.writeStreamingAll(io, "x" ** 1500);
    var relay: Relay = .{};
    // No deadline: this returns because nothing is waiting, though the pipe
    // is still open.
    for (0..2) |_| relay.drain(ours.handle, .{});
    try std.testing.expectEqual(1500, relay.kept_len);

    // One that never stops writing is read until the deadline.
    const endless = try std.Io.Dir.openFileAbsolute(io, "/dev/zero", .{});
    defer endless.close(io);
    relay = .{};
    relay.drain(endless.handle, .{ .deadline_ns = process.now() });
    try std.testing.expectEqual(0, relay.kept_len);
    relay.drain(endless.handle, .within(5 * std.time.ns_per_ms));
}

test "a host's banner cannot reach the terminal as a command, and a line of any length shows its cut" {
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    var relay: Relay = .{};
    relay.add("\x1b]0;Welcome\x07\r\n");
    relay.add("x" ** 512 ++ "\n" ++ "x" ** 513 ++ "\r\nlast");
    relay.flush();
    try std.testing.expectEqualStrings(
        "?]0;Welcome?\n" ++ "x" ** 512 ++ "\n" ++ "x" ** 512 ++ " [1 B more]\nlast\n",
        try stderr.take(),
    );
}

test "with no login nothing changes: no control path" {
    try std.testing.expectEqual(@as(?[]const u8, null), controlPath("never-logged-in"));
    try std.testing.expectEqual(State.none, state("never-logged-in"));
}

test "a registered master carries every later ssh to its host, and ends with the bench" {
    const io = std.testing.io;
    ssh_transport.setIo(io);
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    // A stand-in master that, like the real one, leaves once its input ends.
    const child = try process.spawn(io, .{ .argv = &.{"/bin/cat"}, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    try register(io, "stand-in-host", "ControlPath=/tmp/zzzbench-stand-in", child);
    try std.testing.expectEqual(State.live, state("stand-in-host"));
    var buf: ssh_client.Argv = undefined;
    const args = try ssh_transport.argv(&buf, "stand-in-host", "true");
    var routed = false;
    var batch = false;
    for (args) |arg| {
        routed = routed or std.mem.eql(u8, arg, "ControlPath=/tmp/zzzbench-stand-in");
        batch = batch or std.mem.eql(u8, arg, "BatchMode=yes");
    }
    try std.testing.expect(routed and batch);
    const other = try ssh_transport.argv(&buf, "another-host", "true");
    for (other) |arg| try std.testing.expect(!std.mem.eql(u8, arg, "ControlPath=/tmp/zzzbench-stand-in"));
    shutdownAll();
    try std.testing.expectEqual(State.gone, state("stand-in-host"));
    try std.testing.expectEqual(@as(?[]const u8, null), controlPath("stand-in-host"));
}
