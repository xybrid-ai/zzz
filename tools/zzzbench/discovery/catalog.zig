//! Unified, best-effort device inventory. A missing or failing transport
//! tool does not hide devices from the other transports.

const std = @import("std");

const android = @import("android.zig");
const device = @import("device.zig");
const ios = @import("ios.zig");
const ssh = @import("ssh.zig");
const ssh_config = @import("ssh_config.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");

pub const Filter = enum { all, android, ios, host, linux };

/// What a scan found. The rows are in the scan's `arena`.
pub const Inventory = struct {
    candidates: []device.Candidate,
    unlisted: Unlisted = .{},
};

/// The platforms whose tool is installed but failed to list its devices: some
/// may be attached all the same.
pub const Unlisted = struct {
    android: bool = false,
    ios: bool = false,

    /// What to tell whoever chooses among the devices that were found. Static.
    pub fn notice(self: Unlisted) ?[]const u8 {
        if (self.android and self.ios) return "adb and devicectl both failed — Android phones, iPhones and iPads are not listed";
        if (self.android) return "adb failed — Android phones are not listed";
        if (self.ios) return "devicectl failed — iPhones and iPads are not listed";
        return null;
    }
};

/// `ssh_hosts` are the configured Linux hosts (`ssh.configuredHosts`).
/// They are listed but never contacted beyond one identity query.
/// `config_hosts` are the aliases of this Mac's SSH config
/// (`ssh_config.hosts`), listed last and not contacted at all: a picker
/// checks them once its SSH group is opened (`ssh_checks`).
///
/// The rows are `arena`'s. Those of `config_hosts` keep its strings.
pub fn scan(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    filter: Filter,
    ssh_hosts: []const []const u8,
    config_hosts: []const ssh_config.Host,
) !Inventory {
    var candidates: std.ArrayListUnmanaged(device.Candidate) = .empty;
    defer candidates.deinit(gpa);
    var unlisted: Unlisted = .{};

    if (filter == .all or filter == .android) {
        const found = android.scan(gpa, arena, io) catch |err| android_failure: {
            try handleScannerFailure(filter, .android, err);
            unlisted.android = err != error.AdbMissing;
            break :android_failure &.{};
        };
        try candidates.appendSlice(gpa, found);
    }
    if (filter == .all or filter == .ios) {
        const found = ios.scan(gpa, arena, io) catch |err| ios_failure: {
            try handleScannerFailure(filter, .ios, err);
            unlisted.ios = err != error.DevicectlMissing;
            break :ios_failure null;
        };
        if (found) |slice| {
            for (slice) |*candidate| candidate.probe_state = endpointProbeState(candidate.endpoint);
            try candidates.appendSlice(gpa, slice);
        }
    }
    if ((filter == .all or filter == .linux) and ssh_hosts.len > 0) {
        try candidates.appendSlice(gpa, try ssh.scan(gpa, arena, io, ssh_hosts));
    }
    if (filter == .all or filter == .host) {
        var host: device.Candidate = .{
            .platform = .host,
            .id = "localhost",
            .name = "Mac",
            .transport = "local",
            .endpoint = "tcp:7779",
        };
        host.probe_state = endpointProbeState(host.endpoint);
        try candidates.append(gpa, host);
    }
    if (filter == .all or filter == .linux) {
        for (config_hosts) |host| try candidates.append(gpa, try ssh.configRow(arena, host));
    }
    return .{ .candidates = try arena.dupe(device.Candidate, candidates.items), .unlisted = unlisted };
}

/// The SSH config rows among `candidates`, by index, in a list of `arena`'s.
pub fn configRows(arena: std.mem.Allocator, candidates: []const device.Candidate) ![]usize {
    var rows: std.ArrayListUnmanaged(usize) = .empty;
    for (candidates, 0..) |candidate, index| {
        if (candidate.source == .ssh_config) try rows.append(arena, index);
    }
    return rows.items;
}

/// One transport's failure leaves out its own devices, unless it is the one
/// asked for or the failure is this machine's.
fn handleScannerFailure(filter: Filter, scanner: Filter, err: anyerror) !void {
    if (err == error.OutOfMemory or err == error.Canceled or filter == scanner) return err;
}

fn endpointProbeState(endpoint: []const u8) device.ProbeState {
    return if (wire.probeHealthy(endpoint)) .live else .missing;
}

pub fn writeTable(writer: *std.Io.Writer, candidates: []const device.Candidate) !void {
    try writer.writeAll("ID                       PLATFORM  TRANSPORT   STATE         PROBE     NAME                   SOC              SOURCE\n");
    for (candidates) |candidate| {
        try writer.print("{f} {f} {s: <11} {f} {s: <9} {f} {f} {s}\n", .{
            tty.column(candidate.id, 24),
            tty.column(candidate.platformName(), 9),
            candidate.transport,
            tty.column(candidate.transport_state, 13),
            candidate.probe_state.label(),
            tty.column(candidate.name, 22),
            tty.column(candidate.soc, 16),
            sourceLabel(candidate.source),
        });
    }
}

fn sourceLabel(source: device.Source) []const u8 {
    return switch (source) {
        .discovered => "discovered",
        .ssh_config => "ssh-config",
    };
}

pub fn writeJson(writer: *std.Io.Writer, candidates: []const device.Candidate) !void {
    var escaper: tty.JsonEscaper = .{ .out = writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{} };
    try json.beginArray();
    for (candidates) |candidate| {
        try json.beginObject();
        try json.objectField("id");
        try tty.writeJson(&json, candidate.id);
        try json.objectField("platform");
        try json.write(candidate.platform.label());
        try json.objectField("name");
        try tty.writeJson(&json, candidate.name);
        try json.objectField("soc");
        try tty.writeJson(&json, candidate.soc);
        try json.objectField("transport");
        try json.write(candidate.transport);
        try json.objectField("transport_state");
        try tty.writeJson(&json, candidate.transport_state);
        try json.objectField("selectable");
        try json.write(candidate.selectable);
        try json.objectField("probe_state");
        try json.write(candidate.probe_state.label());
        try json.objectField("source");
        try json.write(sourceLabel(candidate.source));
        try json.objectField("address");
        try tty.writeJson(&json, candidate.address);
        try json.endObject();
    }
    try json.endArray();
    try writer.writeByte('\n');
}

test "device JSON is stable and scriptable" {
    const candidates = [_]device.Candidate{.{
        .platform = .android,
        .id = "pixel",
        .name = "Pixel 8",
        .transport = "adb-usb",
        .probe_state = .live,
    }};
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeJson(&writer, &candidates);
    try std.testing.expectEqualStrings(
        "[{\"id\":\"pixel\",\"platform\":\"android\",\"name\":\"Pixel 8\",\"soc\":\"\",\"transport\":\"adb-usb\",\"transport_state\":\"ready\",\"selectable\":true,\"probe_state\":\"live\",\"source\":\"discovered\",\"address\":\"\"}]\n",
        writer.buffered(),
    );
}

test "an SSH host's name cannot drive the terminal from a device listing, nor bend the table" {
    const candidates = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:pi\u{9b}2J", .name = "pi\u{9b}2J", .transport = "ssh", .transport_state = "ready", .source = .ssh_config },
        .{ .platform = .ios, .id = "phone", .name = "Zoë's phone", .transport = "coredevice" },
    };
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeTable(&writer, &candidates);
    try std.testing.expectEqualStrings(
        \\ID                       PLATFORM  TRANSPORT   STATE         PROBE     NAME                   SOC              SOURCE
        \\ssh:pi?2J                linux     ssh         ready         unknown   pi?2J                                   ssh-config
        \\phone                    ios       coredevice  ready         unknown   Zoë's phone                             discovered
        \\
    , writer.buffered());
    writer.end = 0;
    try writeJson(&writer, candidates[0..1]);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"name\":\"pi\\u009b2J\"") != null);
}

test "a device whose words are not valid UTF-8 has strings in the JSON listing" {
    const bad = "x\xc3";
    const candidates = [_]device.Candidate{.{ .platform = .android, .id = bad, .name = bad, .soc = bad, .transport = "adb-usb", .transport_state = bad, .address = bad }};
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeJson(&writer, &candidates);
    try std.testing.expectEqualStrings(
        "[{\"id\":\"x\u{fffd}\",\"platform\":\"android\",\"name\":\"x\u{fffd}\",\"soc\":\"x\u{fffd}\",\"transport\":\"adb-usb\"," ++
            "\"transport_state\":\"x\u{fffd}\",\"selectable\":true,\"probe_state\":\"unknown\",\"source\":\"discovered\",\"address\":\"x\u{fffd}\"}]\n",
        writer.buffered(),
    );
}

test "filtered discovery propagates its scanner failure" {
    try std.testing.expectError(error.AdbMissing, handleScannerFailure(.android, .android, error.AdbMissing));
    try std.testing.expectError(error.DevicectlMissing, handleScannerFailure(.ios, .ios, error.DevicectlMissing));
}

test "all-platform discovery tolerates one scanner failure" {
    try handleScannerFailure(.all, .android, error.AdbMissing);
    try handleScannerFailure(.all, .ios, error.DevicectlMissing);
    try std.testing.expectError(error.OutOfMemory, handleScannerFailure(.all, .android, error.OutOfMemory));
    try std.testing.expectError(error.Canceled, handleScannerFailure(.all, .ios, error.Canceled));
}

test "a listing says which tools failed, and nothing of those not installed" {
    const failing_io = @import("../failing_io.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // adb lists no phone, or fails, or is missing; devicectl is missing, too.
    const no_phone = try scan(gpa, arena, failing_io.spawnAfter(&.{"echo 'List of devices attached'"}, error.FileNotFound), .all, &.{}, &.{});
    try std.testing.expectEqual(Unlisted{}, no_phone.unlisted);
    const failed = try scan(gpa, arena, failing_io.spawnAfter(&.{"exit 1"}, error.FileNotFound), .all, &.{}, &.{});
    try std.testing.expectEqual(Unlisted{ .android = true }, failed.unlisted);
    const missing = try scan(gpa, arena, failing_io.spawn(error.FileNotFound), .all, &.{}, &.{});
    try std.testing.expectEqual(Unlisted{}, missing.unlisted);
    // This Mac is found whatever becomes of the others.
    for ([_]Inventory{ no_phone, failed, missing }) |inventory| {
        try std.testing.expectEqual(@as(usize, 1), inventory.candidates.len);
        try std.testing.expectEqualStrings("localhost", inventory.candidates[0].id);
    }
    // adb is fine, and devicectl fails at each of its three attempts.
    const no_iphone = try scan(gpa, arena, failing_io.spawnAfter(&.{ "echo 'List of devices attached'", "exit 1", "exit 1", "exit 1" }, error.FileNotFound), .all, &.{}, &.{});
    try std.testing.expectEqual(Unlisted{ .ios = true }, no_iphone.unlisted);

    try std.testing.expectEqual(@as(?[]const u8, null), (Unlisted{}).notice());
    try std.testing.expectEqualStrings("adb failed — Android phones are not listed", failed.unlisted.notice().?);
    try std.testing.expectEqualStrings("devicectl failed — iPhones and iPads are not listed", no_iphone.unlisted.notice().?);
    try std.testing.expectEqualStrings("adb and devicectl both failed — Android phones, iPhones and iPads are not listed", (Unlisted{ .android = true, .ios = true }).notice().?);
}

test "an inventory that runs out of memory fails rather than list fewer devices" {
    const failing_io = @import("../failing_io.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const io = failing_io.spawn(error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, scan(std.testing.allocator, arena_state.allocator(), io, .all, &.{}, &.{}));
}
