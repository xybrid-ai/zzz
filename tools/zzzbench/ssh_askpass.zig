//! zzzbench as OpenSSH's askpass program, for every ssh it starts except a
//! login (`ssh_login`).
//!
//! `BatchMode=yes` keeps the ssh the bench starts from asking anything, but
//! OpenSSH does not pass BatchMode to the ssh a ProxyJump starts for the hop.
//! That one asks for its password on the terminal — behind the TUI, where
//! nobody sees it — and the scan waits on it. With `SSH_ASKPASS_REQUIRE=force`,
//! which every ssh in the tree inherits and which wins over a terminal, each
//! asks this program instead. It answers no question: it ends the ssh that
//! asked, which fails at once with no empty password sent and no failed login
//! on the host, and says on stderr what was asked. That line reaches the
//! bench through the outer ssh's stderr and names the row's state.
//!
//! A notification (`SSH_ASKPASS_PROMPT=none`: a security key's "confirm user
//! presence") is not a question, and the connection goes on.

const std = @import("std");
const builtin = @import("builtin");

/// Set, to `deny`, in the environment of every ssh but a login. The bench
/// checks it before anything else when it starts.
pub const mode_variable = "ZZZBENCH_ASKPASS";
const deny = "deny";

/// The helper's line on stderr, which is the stderr of the ssh that asked,
/// and so of the ssh the bench started.
pub const marker = "zzzbench-askpass: ";

/// What an ssh asked for.
pub const Asked = enum {
    /// A password, a key's passphrase, a one-time code: someone has to type
    /// a secret.
    secret,
    /// Whether to trust a host key it has never seen.
    host_key,
};

pub fn active(environ: *const std.process.Environ.Map) bool {
    const mode = environ.get(mode_variable) orelse return false;
    return std.mem.eql(u8, mode, deny);
}

/// The environment of every ssh but a login: the bench's own, so ssh still
/// finds its agent, config and PATH, plus the three variables that send
/// every question to `executable`.
pub fn guarded(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    executable: []const u8,
) !std.process.Environ.Map {
    var map = try environ.clone(allocator);
    errdefer map.deinit();
    try map.put("SSH_ASKPASS", executable);
    try map.put("SSH_ASKPASS_REQUIRE", "force");
    try map.put(mode_variable, deny);
    return map;
}

/// What the prompt asks. Everything but a host key is a secret: OpenSSH's
/// password and passphrase prompts, and whatever a server's
/// keyboard-interactive login says.
pub fn classify(prompt: []const u8) Asked {
    if (std.ascii.findIgnoreCase(prompt, "authenticity of host") != null or
        std.ascii.findIgnoreCase(prompt, "continue connecting") != null) return .host_key;
    return .secret;
}

/// What a helper said on stderr, if one was asked anything.
pub fn reported(stderr: []const u8) ?Asked {
    const at = std.mem.indexOf(u8, stderr, marker) orelse return null;
    const rest = stderr[at + marker.len ..];
    const word = rest[0 .. std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len];
    return std.meta.stringToEnum(Asked, word);
}

/// One question from an ssh, as its askpass program: `args[1]` is the
/// prompt. Never returns.
pub fn run(environ: *const std.process.Environ.Map, args: []const []const u8) noreturn {
    if (environ.get("SSH_ASKPASS_PROMPT")) |hint| {
        if (std.mem.eql(u8, hint, "none")) std.process.exit(0);
    }
    const asked = classify(if (args.len > 1) args[1] else "");
    // Not `tty.diag`: the ssh that asked passes this on, and the bench reads it
    // there (`reported`).
    std.debug.print(marker ++ "{s}\n", .{@tagName(asked)});
    // OpenSSH starts its askpass program itself, so the parent is the ssh
    // that asked. Ended now, it sends nothing: an ssh whose askpass only
    // fails sends an empty password instead, up to three times, and each is
    // a failed login in the host's log.
    const parent = std.posix.getppid();
    if (isSsh(parent)) std.posix.kill(parent, .TERM) catch {};
    std.process.exit(1);
}

extern "c" fn proc_name(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;

/// Whether `pid` runs a program named `ssh`. Never guessed: anything else is
/// left alone.
fn isSsh(pid: std.posix.pid_t) bool {
    if (pid <= 1) return false;
    switch (builtin.os.tag) {
        .macos => {
            var name: [64]u8 = undefined;
            const len = proc_name(pid, &name, name.len);
            if (len <= 0) return false;
            return std.mem.eql(u8, name[0..@intCast(len)], "ssh");
        },
        .linux => {
            // A plain read: procfs reports every file as 0 bytes long, and a
            // reader that trusts the size reads nothing.
            var path_buf: [32]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/comm", .{pid}, 0) catch return false;
            const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
            if (fd < 0) return false;
            defer _ = std.c.close(fd);
            var comm: [64]u8 = undefined;
            const n = std.c.read(fd, &comm, comm.len);
            if (n <= 0) return false;
            return std.mem.eql(u8, std.mem.trimEnd(u8, comm[0..@intCast(n)], "\n"), "ssh");
        },
        else => return false,
    }
}

test "a host key question is told apart from a secret" {
    try std.testing.expectEqual(Asked.host_key, classify(
        "The authenticity of host '[127.0.0.1]:2222 ([127.0.0.1]:2222)' can't be established.\n" ++
            "ED25519 key fingerprint is: SHA256:" ++ "A" ** 43 ++ "\n" ++
            "Are you sure you want to continue connecting (yes/no/[fingerprint])? ",
    ));
    try std.testing.expectEqual(Asked.secret, classify("bench@127.0.0.1's password: "));
    try std.testing.expectEqual(Asked.secret, classify("Enter passphrase for key '/Users/example/.ssh/id_ed25519': "));
    try std.testing.expectEqual(Asked.secret, classify("(bench@pi) Verification code: "));
    try std.testing.expectEqual(Asked.secret, classify(""));
}

test "the helper's line is found in ssh's stderr" {
    try std.testing.expectEqual(Asked.secret, reported(
        "no such identity: /x: No such file or directory\r\n" ++ marker ++ "secret\nConnection closed by UNKNOWN port 65535\r\n",
    ).?);
    try std.testing.expectEqual(Asked.host_key, reported(marker ++ "host_key").?);
    try std.testing.expectEqual(@as(?Asked, null), reported("Permission denied (publickey).\r\n"));
    try std.testing.expectEqual(@as(?Asked, null), reported(marker ++ "something-else\n"));
}

test "the guarded environment keeps the bench's own and adds the askpass route" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("SSH_AUTH_SOCK", "/tmp/agent.sock");
    try environ.put("SSH_ASKPASS", "/usr/libexec/someone-elses-askpass");
    var map = try guarded(std.testing.allocator, &environ, "/opt/zzzbench/bin/zzzbench");
    defer map.deinit();
    try std.testing.expectEqualStrings("/tmp/agent.sock", map.get("SSH_AUTH_SOCK").?);
    try std.testing.expectEqualStrings("/opt/zzzbench/bin/zzzbench", map.get("SSH_ASKPASS").?);
    try std.testing.expectEqualStrings("force", map.get("SSH_ASKPASS_REQUIRE").?);
    try std.testing.expect(active(&map));
    try std.testing.expect(!active(&environ));
}

test "a process that is not ssh is never signalled" {
    try std.testing.expect(!isSsh(std.c.getpid()));
    try std.testing.expect(!isSsh(1));
    try std.testing.expect(!isSsh(0));
}
