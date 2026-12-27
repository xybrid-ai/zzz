//! Linux devices reached over SSH: the hosts named by `ssh_hosts` in
//! `config.toml`, as device candidates.
//!
//! Listing a host costs one SSH round trip — does it answer, and what is
//! it (device-tree model and SoC, else its hostname). Nothing is uploaded
//! or started; that is `bootstrap_ssh`, run only for the hosts the user
//! selects. Hosts are queried several at a time (`workers`), so a host that
//! is down holds up one of them for its timeout, not the whole scan.

const std = @import("std");
const tui = @import("tuiz");

const config_file = @import("../config_file.zig");
const device = @import("device.zig");
const ssh_config = @import("ssh_config.zig");
const ssh_store = @import("../ssh_store.zig");
const ssh_transport = @import("../ssh_transport.zig");
const ssh_client = @import("../ssh_client.zig");
const tty = @import("../tty.zig");
const workers = @import("workers.zig");

/// Long enough for a first connection over Wi-Fi with mDNS resolution;
/// a host still silent after it is reported unreachable.
const scan_timeout_s = 8;

/// POSIX sh, wrapped in `sh -c` so the user's login shell (bash, zsh, fish)
/// only has to pass one single-quoted word through. The script itself has
/// no single quotes, so the wrapping needs no escaping.
const identity_command = "sh -c '" ++
    "printf \"%s\\n\" " ++ ssh_store.marker ++ "; " ++
    "tr -d \"\\000\" 2>/dev/null </proc/device-tree/model; echo; " ++
    "tr \"\\000\" \" \" 2>/dev/null </proc/device-tree/compatible; echo; " ++
    "uname -m; uname -n; uname -s'";

/// `ssh_hosts` from the user's config. Unreadable config or a malformed
/// list is reported and read as no hosts: discovery is best-effort, and the
/// other transports still have devices to show. The list is `arena`'s.
pub fn configuredHosts(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    config_home: ?[]const u8,
) error{ OutOfMemory, Canceled }![]const []const u8 {
    const text = (config_file.read(gpa, io, home, config_home) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| {
            tty.diag("zzzbench: config.toml unreadable ({s}); no SSH hosts\n", .{config_file.describe(e)});
            return &.{};
        },
    }) orelse return &.{};
    defer gpa.free(text);
    const parsed = parseHosts(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| {
            tty.diag("zzzbench: config.toml: ssh_hosts ignored: {s}\n", .{config_file.describe(e)});
            return &.{};
        },
    };
    // Counted, never echoed: a rejected entry may hold control bytes.
    if (parsed.skipped > 0) tty.diag(
        "zzzbench: config.toml: skipped {d} ssh_hosts entr{s} — a host may not be empty, start with '-', start or end with '@', or hold ':', whitespace, control characters or invalid UTF-8\n",
        .{ parsed.skipped, if (parsed.skipped == 1) "y" else "ies" },
    );
    return parsed.hosts;
}

const Hosts = struct {
    hosts: []const []const u8,
    /// Entries ssh would misread.
    skipped: usize,
};

/// The usable entries of `ssh_hosts`, in order, each once, in `arena`.
fn parseHosts(arena: std.mem.Allocator, text: []const u8) !Hosts {
    const hosts = try config_file.stringArray(arena, text, "ssh_hosts");
    var kept: usize = 0;
    var skipped: usize = 0;
    for (hosts) |host| {
        if (!ssh_transport.validHost(host)) {
            skipped += 1;
            continue;
        }
        if (seen(hosts[0..kept], host)) continue;
        hosts[kept] = host;
        kept += 1;
    }
    return .{ .hosts = hosts[0..kept], .skipped = skipped };
}

fn seen(hosts: []const []const u8, host: []const u8) bool {
    for (hosts) |other| {
        if (std.mem.eql(u8, other, host)) return true;
    }
    return false;
}

/// `gpa` and `arena` are used from several threads at once; the rows and
/// their text are left to `arena`.
pub fn scan(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    hosts: []const []const u8,
) ![]device.Candidate {
    const rows = try arena.alloc(device.Candidate, hosts.len);
    for (hosts, rows) |host, *row| row.* = .{
        .platform = .linux,
        // Transport-qualified, like the endpoint the host becomes: a config
        // alias may not take an id another transport already uses
        // ("localhost", a phone's serial), or `--devices` would pick
        // whichever was scanned first.
        .id = try idFor(arena, host),
        .name = try arena.dupe(u8, host),
        .transport = "ssh",
        .transport_state = "unreachable",
        .selectable = false,
    };
    const listing: Listing = .{ .gpa = gpa, .arena = arena, .io = io, .hosts = hosts, .rows = rows };
    try workers.forEach(io, hosts.len, listing, Listing.describe);
    return rows;
}

/// One `scan`, as its workers share it: each writes only the row it was given.
const Listing = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    hosts: []const []const u8,
    rows: []device.Candidate,

    fn describe(self: Listing, index: usize) workers.Error!void {
        apply(&self.rows[index], try check(self.gpa, self.arena, self.io, self.hosts[index], .{}), .model);
    }
};

/// What one identity query found out about a host. Its text is static or in the
/// `arena` of `check`.
pub const Check = struct {
    state: []const u8,
    selectable: bool = false,
    /// The device-tree model, else the hostname; empty when the host did
    /// not say.
    model: []const u8 = "",
    soc: []const u8 = "",
    platform_label: []const u8 = "",
    detail: []const u8 = "",
};

/// Ask `host` what it is: one session, nothing staged or started, never a
/// prompt. A host behind a password or a first-time host key comes back as
/// such a state, selectable: a login at launch gets past it (`ssh_login`).
pub fn check(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    limits: ssh_transport.Limits,
) error{ OutOfMemory, Canceled }!Check {
    const result = ssh_transport.run(gpa, io, host, identity_command, .{ .timeout_s = scan_timeout_s, .limits = limits }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.Interrupted => return .{ .state = device.state_unchecked, .selectable = true },
        error.Timeout => return .{ .state = "unreachable" },
        else => return .{ .state = ssh_client.state(err) orelse "ssh-error" },
    };
    defer result.deinit(gpa);
    if (result.sshFailure()) |failure| return .{
        .state = failure.state(),
        .selectable = failure.needsLogin(),
        .detail = failure.hint(),
    };
    if (!result.succeeded()) return .{ .state = "remote-error" };
    const identity = parseIdentity(result.stdout) catch |err| return .{
        // A host that would pass here and then fail at selection is the
        // worse outcome: say now that its shell talks.
        .state = if (err == error.SshShellOutput) "shell-output" else "unrecognized",
        .detail = if (err == error.SshShellOutput)
            "its shell prints text before running a command; the probe's stream needs a quiet one, as scp's does"
        else
            "",
    };
    return describeIdentity(arena, identity);
}

/// What the host said of itself, as a row shows it. The text is copied.
fn describeIdentity(arena: std.mem.Allocator, identity: Identity) error{OutOfMemory}!Check {
    var name_buf: [128]u8 = undefined;
    var soc_buf: [64]u8 = undefined;
    var found: Check = .{ .state = "ready", .selectable = true };
    const model = tui.sanitize.into(&name_buf, if (identity.model.len > 0) identity.model else identity.nodename);
    found.model = try arena.dupe(u8, model);
    found.soc = try upperDupe(arena, tui.sanitize.into(&soc_buf, identity.soc));
    found.platform_label = try systemLabel(arena, identity.system);
    found.detail = found.model;
    // The bundle carries aarch64 Linux binaries only.
    if (!std.mem.eql(u8, identity.machine, "aarch64") or !isLinux(identity.system)) {
        found.state = "unsupported";
        found.selectable = false;
        var machine_buf: [32]u8 = undefined;
        found.detail = try std.fmt.allocPrint(arena, "{s} {s} — the bundle runs on aarch64 Linux only", .{
            tui.sanitize.into(&machine_buf, identity.machine),
            systemName(identity.system),
        });
    }
    return found;
}

pub const Naming = enum {
    /// The row takes the host's own name for itself: its device-tree model.
    model,
    /// The row keeps the alias it was listed under.
    alias,
};

/// Fold a check into its row, which borrows `result`'s strings from then on.
pub fn apply(row: *device.Candidate, result: Check, naming: Naming) void {
    row.transport_state = result.state;
    row.selectable = result.selectable;
    if (naming == .model and result.model.len > 0) row.name = result.model;
    row.soc = result.soc;
    row.platform_label = result.platform_label;
    row.detail = result.detail;
}

/// An older reply without `uname -s` came from Linux: nothing else has
/// /proc/device-tree.
fn isLinux(system: []const u8) bool {
    return system.len == 0 or std.mem.eql(u8, system, "Linux");
}

fn systemName(system: []const u8) []const u8 {
    if (std.mem.eql(u8, system, "Darwin")) return "macOS";
    if (system.len == 0) return "Linux";
    return system;
}

/// The PLATFORM cell: what the host said it runs, lowercased.
fn systemLabel(arena: std.mem.Allocator, system: []const u8) error{OutOfMemory}![]const u8 {
    if (isLinux(system)) return "";
    if (std.mem.eql(u8, system, "Darwin")) return "macos";
    var buf: [32]u8 = undefined;
    const safe = tui.sanitize.into(&buf, system);
    const out = try arena.alloc(u8, safe.len);
    for (safe, out) |c, *o| o.* = std.ascii.toLower(c);
    return out;
}

/// The row of an SSH config alias, before anyone has asked it anything. Its id
/// is `arena`'s; the rest borrows `host`'s strings.
pub fn configRow(arena: std.mem.Allocator, host: ssh_config.Host) !device.Candidate {
    return .{
        .platform = .linux,
        .id = try idFor(arena, host.alias),
        .name = host.alias,
        .transport = "ssh",
        .transport_state = device.state_unchecked,
        // Launching it asks it first (`discovery_setup.prepareCandidate`).
        .selectable = true,
        .source = .ssh_config,
        .address = host.address,
        .route = host.route,
    };
}

/// `ssh:HOST`, the device id of a configured host, in `arena`.
pub fn idFor(arena: std.mem.Allocator, host: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}", .{ ssh_transport.prefix, host });
}

/// The host an `ssh:HOST` device id names: a part of `id`.
pub fn hostOf(id: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, id, ssh_transport.prefix)) id[ssh_transport.prefix.len..] else id;
}

fn upperDupe(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, text.len);
    for (text, out) |c, *o| o.* = std.ascii.toUpper(c);
    return out;
}

/// A host's own words, straight from the reply that was parsed.
const Identity = struct {
    /// Device-tree model ("Raspberry Pi 5 Model B Rev 1.1"); empty off
    /// device-tree machines.
    model: []const u8,
    /// The SoC's device-tree name, vendor dropped ("bcm2712").
    soc: []const u8,
    machine: []const u8,
    nodename: []const u8,
    /// `uname -s`: "Linux", "Darwin". Empty from a reply without it.
    system: []const u8 = "",
};

/// The answer to `identity_command`. Borrows `stdout`.
fn parseIdentity(stdout: []const u8) !Identity {
    ssh_store.expectQuietShell(stdout) catch |err| switch (err) {
        error.SshMarkerMissing => return error.SshIdentityMalformed,
        error.SshShellOutput => return error.SshShellOutput,
    };
    var lines = std.mem.splitScalar(u8, stdout[ssh_store.marker.len + 1 ..], '\n');
    var fields: [4][]const u8 = undefined;
    for (&fields) |*field| {
        field.* = std.mem.trim(u8, lines.next() orelse return error.SshIdentityMalformed, " \t\r");
    }
    if (fields[2].len == 0) return error.SshIdentityMalformed;
    return .{
        .model = fields[0],
        .soc = socName(fields[1]),
        .machine = fields[2],
        .nodename = fields[3],
        .system = std.mem.trim(u8, lines.next() orelse "", " \t\r"),
    };
}

/// `compatible` lists device-tree identities from most to least specific;
/// the last names the SoC ("raspberrypi,5-model-b brcm,bcm2712" → "bcm2712").
/// The probe derives its Hello SoC name the same way, so a row reads the
/// same before and after it connects.
fn socName(compatible: []const u8) []const u8 {
    var last: []const u8 = "";
    var entries = std.mem.tokenizeScalar(u8, compatible, ' ');
    while (entries.next()) |entry| last = entry;
    return if (std.mem.indexOfScalar(u8, last, ',')) |comma| last[comma + 1 ..] else last;
}

test "a Raspberry Pi identifies by model and SoC" {
    const identity = try parseIdentity(
        ssh_store.marker ++ "\n" ++
            "Raspberry Pi 5 Model B Rev 1.1\n" ++
            "raspberrypi,5-model-b brcm,bcm2712 \n" ++
            "aarch64\n" ++
            "test-board\n",
    );
    try std.testing.expectEqualStrings("Raspberry Pi 5 Model B Rev 1.1", identity.model);
    try std.testing.expectEqualStrings("bcm2712", identity.soc);
    try std.testing.expectEqualStrings("aarch64", identity.machine);
    try std.testing.expectEqualStrings("test-board", identity.nodename);
}

test "a login script that writes to stdout is named, not read past" {
    // The identity alone would parse, but the probe session after it could
    // not: report the host as unusable now, with the reason.
    try std.testing.expectError(error.SshShellOutput, parseIdentity(
        "Welcome to the example Pi\n" ++ ssh_store.marker ++ "\nRaspberry Pi 5\nbrcm,bcm2712\naarch64\npi\n",
    ));
}

test "a host without a device tree identifies by hostname" {
    const identity = try parseIdentity(ssh_store.marker ++ "\n\n\nx86_64\nexample-builder\nLinux\n");
    try std.testing.expectEqualStrings("", identity.model);
    try std.testing.expectEqualStrings("", identity.soc);
    try std.testing.expectEqualStrings("x86_64", identity.machine);
    try std.testing.expectEqualStrings("example-builder", identity.nodename);
    try std.testing.expectEqualStrings("Linux", identity.system);
    const mac = try parseIdentity(ssh_store.marker ++ "\n\n\narm64\nexample-mac\nDarwin\n");
    try std.testing.expectEqualStrings("Darwin", mac.system);
    try std.testing.expect(!isLinux(mac.system) and isLinux("") and isLinux("Linux"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("macos", try systemLabel(arena.allocator(), "Darwin"));
    try std.testing.expectEqualStrings("freebsd", try systemLabel(arena.allocator(), "FreeBSD"));
    try std.testing.expectEqualStrings("", try systemLabel(arena.allocator(), "Linux"));
}

test "a check folds into its row, keeping an alias the user chose" {
    var row: device.Candidate = .{ .platform = .linux, .id = "ssh:example-pi", .name = "example-pi", .transport = "ssh", .transport_state = device.state_checking };
    apply(&row, .{ .state = "ready", .selectable = true, .model = "Raspberry Pi 5", .soc = "BCM2712", .detail = "Raspberry Pi 5" }, .alias);
    try std.testing.expectEqualStrings("example-pi", row.name);
    try std.testing.expectEqualStrings("BCM2712", row.soc);
    try std.testing.expect(row.selectable and !row.unchecked());
    apply(&row, .{ .state = "password", .selectable = true }, .model);
    try std.testing.expectEqualStrings("example-pi", row.name);
    try std.testing.expectEqualStrings("password", row.transport_state);
}

test "identity output without the marker or with fields missing is refused" {
    try std.testing.expectError(error.SshIdentityMalformed, parseIdentity("Raspberry Pi 5\nbcm2712\naarch64\npi\n"));
    try std.testing.expectError(error.SshIdentityMalformed, parseIdentity(ssh_store.marker ++ "\nRaspberry Pi 5\n"));
    try std.testing.expectError(error.SshIdentityMalformed, parseIdentity(ssh_store.marker ++ "\nmodel\ncompat\n\nhost\n"));
}

test "configured hosts keep order, drop repeats and skip what ssh would misread" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseHosts(arena.allocator(),
        \\ssh_hosts = [
        \\  "test-board",
        \\  "-oProxyCommand=evil",
        \\  "bench@192.0.2.10",
        \\  "test-board",
        \\  "two words",
        \\]
    );
    try std.testing.expectEqual(@as(usize, 2), parsed.hosts.len);
    try std.testing.expectEqualStrings("test-board", parsed.hosts[0]);
    try std.testing.expectEqualStrings("bench@192.0.2.10", parsed.hosts[1]);
    try std.testing.expectEqual(@as(usize, 2), parsed.skipped);
}

test "SSH device ids are transport-qualified, so an alias collides with no other device" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const id = try idFor(arena.allocator(), "localhost");
    try std.testing.expectEqualStrings("ssh:localhost", id);
    try std.testing.expect(!std.mem.eql(u8, id, "localhost"));
    try std.testing.expectEqualStrings("localhost", hostOf(id));
    try std.testing.expectEqualStrings("bench@board.example", hostOf("ssh:bench@board.example"));
}

test "the identity command reaches the login shell as one quoted word" {
    try std.testing.expect(std.mem.startsWith(u8, identity_command, "sh -c '"));
    try std.testing.expect(std.mem.endsWith(u8, identity_command, "'"));
    // One opening and one closing quote: nothing inside ends the word early.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, identity_command, "'"));
}

fn describeTwoHosts(arena: std.mem.Allocator) !void {
    const pi = try describeIdentity(arena, .{ .model = "Raspberry Pi 5", .soc = "bcm2712", .machine = "aarch64", .nodename = "pi", .system = "Linux" });
    try std.testing.expectEqualStrings("Raspberry Pi 5", pi.model);
    try std.testing.expectEqualStrings("BCM2712", pi.soc);
    const other = try describeIdentity(arena, .{ .model = "", .soc = "", .machine = "amd64", .nodename = "example", .system = "FreeBSD" });
    try std.testing.expectEqualStrings("freebsd", other.platform_label);
    try std.testing.expectEqualStrings("amd64 FreeBSD \u{2014} the bundle runs on aarch64 Linux only", other.detail);
}

test "a host that answered is not described without its answer when memory runs out" {
    const failing_allocator = @import("../failing_allocator.zig");
    try failing_allocator.checkEachInArena(describeTwoHosts, .{});
}

test "running out of memory is not an unreachable host" {
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const no_memory = failing_io.spawn(error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, check(gpa, arena, no_memory, "example-pi", .{}));
    try std.testing.expectError(error.OutOfMemory, scan(gpa, arena, no_memory, &.{ "example-pi", "test-board" }));
    try std.testing.expectError(error.Canceled, check(gpa, arena, failing_io.spawn(error.Canceled), "example-pi", .{}));
    const rows = try scan(gpa, arena, failing_io.spawn(error.AccessDenied), &.{"example-pi"});
    try std.testing.expectEqualStrings("ssh-error", rows[0].transport_state);
}

test "a listing asks eight hosts at a time and keeps their order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    const hosts = [_][]const u8{ "pi-0", "pi-1", "pi-2", "pi-3", "pi-4", "pi-5", "pi-6", "pi-7", "pi-8", "pi-9", "pi-10", "pi-11" };
    var crowd: workers.TestCrowd = .{ .io = std.testing.io, .expected = hosts.len };
    const io = crowd.launching("printf '" ++ ssh_store.marker ++ "\\n\\n\\naarch64\\nboard-%s\\nLinux\\n' \"$1\"");
    const rows = try scan(std.testing.allocator, arena_state.allocator(), io, &hosts);
    try std.testing.expectEqual(@as(usize, 8), crowd.most_present);
    // The last hosts asked answered first.
    for (hosts, rows) |host, row| {
        try std.testing.expectEqualStrings("ready", row.transport_state);
        try std.testing.expectEqualStrings(host, hostOf(row.id));
        try std.testing.expectEqualStrings(host, row.name["board-".len..]);
    }
}

fn readConfiguredHosts(gpa: std.mem.Allocator, config_home: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const hosts = try configuredHosts(gpa, arena_state.allocator(), std.testing.io, null, config_home);
    try std.testing.expectEqual(@as(usize, 2), hosts.len);
    try std.testing.expectEqualStrings("test-board", hosts[1]);
}

test "hosts that cannot be read for want of memory are not no hosts" {
    const failing_allocator = @import("../failing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "zzzbench");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zzzbench/config.toml", .data = "ssh_hosts = [\"example-pi\", \"test-board\"]\n" });
    const config_home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(config_home);
    try failing_allocator.checkEach(readConfiguredHosts, .{config_home});
}
