//! Stable diagnostic output. A repaired failure stays a failure.
const std = @import("std");
const transport = @import("ssh_transport.zig");
const tty = @import("tty.zig");

pub const Status = enum { pass, fail, skipped, inconclusive };
pub const Case = struct {
    id: []const u8,
    status: Status,
    elapsed_ms: u64 = 0,
    deadline_ms: u32 = 0,
    detail: []const u8 = "",
    cleanup_verified: bool = false,
    local_cleanup_verified: bool = false,
    remote_cleanup_verified: bool = false,
    local_cleanup_ms: u64 = 0,
    remote_cleanup_ms: u64 = 0,
    processes_before: []const u8 = "",
    processes_at_assertion: []const u8 = "",
};

const limits = [_][]const u8{
    "Heartbeats establish supervisor liveness, not main-thread progress.",
    "A hard probe crash protects direct children, not arbitrary forked descendants.",
    "Android parent-death protection is outside this Linux SSH check.",
    "SIGSTOP does not certify real network loss or laptop sleep/wake.",
    "Fixture results do not establish inference correctness or performance.",
    "Remote PID/start-time checks and signals are not atomic; PID reuse between them remains possible.",
};

/// One `ssh-check`. Its strings and `cases` are borrowed from that run.
pub const Report = struct {
    schema_version: u32 = 1,
    host: []const u8,
    client_path: []const u8 = "",
    client_version: []const u8 = "",
    probe_sha256: []const u8 = "",
    remote_identity: []const u8 = "",
    directory: []const u8 = "",
    run_token: []const u8 = "",
    remote_setup_attempted: bool = false,
    capabilities: u8 = 0,
    heartbeat_idle_ms: u32 = transport.heartbeat_idle_ms,
    heartbeat_interval_ms: u32 = @intCast(@divTrunc((transport.Timing{}).heartbeat_interval_ns, std.time.ns_per_ms)),
    silence_ms: u32 = @intCast(@divTrunc(transport.silence_ns, std.time.ns_per_ms)),
    prerequisite_error: []const u8 = "",
    cleanup_verified: bool = false,
    interrupted: bool = false,
    cases: []const Case = &.{},
    limitations: []const []const u8 = &limits,

    pub fn exitCode(self: Report) u8 {
        if (self.interrupted) return 130;
        if (self.prerequisite_error.len > 0 or !self.cleanup_verified or self.cases.len == 0) return 2;
        var failed = false;
        for (self.cases) |case| {
            if (!case.cleanup_verified) return 2;
            switch (case.status) {
                .fail => failed = true,
                .inconclusive, .skipped => return 2,
                .pass => {},
            }
        }
        return if (failed) 1 else 0;
    }

    pub fn write(self: Report, writer: *std.Io.Writer, json: bool) !void {
        if (json) {
            var escaper: tty.JsonEscaper = .{ .out = writer };
            var stringify: std.json.Stringify = .{ .writer = &escaper.interface, .options = .{ .whitespace = .indent_2 } };
            try tty.writeJson(&stringify, self);
            return writer.writeByte('\n');
        }
        try writer.print("SSH lifecycle check: {f}\n", .{tty.safe(self.host)});
        if (self.prerequisite_error.len > 0) try writer.print("ERROR {f}\n", .{tty.safe(self.prerequisite_error)});
        for (self.cases) |case| try writer.print("{s}: {s} ({d} ms) {f}\n", .{ @tagName(case.status), case.id, case.elapsed_ms, tty.safe(case.detail) });
        try writer.print("Cleanup: {s}\n", .{if (self.cleanup_verified) "verified" else "unverified"});
        if (!self.cleanup_verified and self.directory.len > 0) try writer.print("Retained check directory: {f}\n", .{tty.safe(self.directory)});
        if (!self.cleanup_verified) try writer.print("Recovery ownership token: {s}\n", .{self.run_token});
        for (self.limitations) |limit| try writer.print("Limit: {s}\n", .{limit});
    }
};

test "incomplete and unverified checks cannot report success" {
    var report: Report = .{ .host = "pi", .cleanup_verified = true };
    try std.testing.expectEqual(@as(u8, 2), report.exitCode());
    report.cases = &.{.{ .id = "close", .status = .pass, .cleanup_verified = true }};
    try std.testing.expectEqual(@as(u8, 0), report.exitCode());
    report.cases = &.{.{ .id = "close", .status = .fail, .cleanup_verified = true }};
    try std.testing.expectEqual(@as(u8, 1), report.exitCode());
    report.cases = &.{.{ .id = "old-probe", .status = .skipped }};
    try std.testing.expectEqual(@as(u8, 2), report.exitCode());
    report.interrupted = true;
    try std.testing.expectEqual(@as(u8, 130), report.exitCode());
}

test "JSON reports round trip hostile host and diagnostic strings" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const report: Report = .{ .host = "pi\"\\host", .prerequisite_error = "bad\nreply", .remote_identity = "Linux p\u{9b}2Ji\x7f aarch64" };
    try report.write(&out.writer, true);
    // A terminal may act on DEL and on the C1 controls.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"remote_identity\": \"Linux p\\u009b2Ji\\u007f aarch64\"") != null);
    const parsed = try std.json.parseFromSlice(Report, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(report.host, parsed.value.host);
    try std.testing.expectEqualStrings(report.prerequisite_error, parsed.value.prerequisite_error);
    try std.testing.expectEqualStrings(report.remote_identity, parsed.value.remote_identity);
}

test "what a host says that is not valid UTF-8 is a string in the JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    const report: Report = .{
        .host = "pi",
        .remote_identity = "Linux caf\xe9",
        .cases = &.{.{ .id = "close", .status = .fail, .detail = "ps: \xff\"", .processes_before = "caf\xe9" }},
    };
    try report.write(&out.writer, true);
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{})).object;
    const case = root.get("cases").?.array.items[0].object;
    for ([_]std.json.Value{ root.get("remote_identity").?, case.get("detail").?, case.get("processes_before").? }, [_][]const u8{
        "Linux caf\u{fffd}", "ps: \u{fffd}\"", "caf\u{fffd}",
    }) |value, expected| {
        try std.testing.expectEqual(.string, std.meta.activeTag(value));
        try std.testing.expectEqualStrings(expected, value.string);
    }
}

test "a host's words cannot drive the terminal from the report, nor add a line to it" {
    var buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const report: Report = .{
        .host = "pi\u{9b}2J",
        .prerequisite_error = "bad\nreply",
        .directory = "/tmp/\u{9b}31m",
        .run_token = "token",
        .cases = &.{.{ .id = "close", .status = .fail, .detail = "ps: \x1b[2J\npass: close" }},
        .limitations = &.{},
    };
    try report.write(&writer, false);
    try std.testing.expectEqualStrings(
        \\SSH lifecycle check: pi?2J
        \\ERROR bad?reply
        \\fail: close (0 ms) ps: ?[2J?pass: close
        \\Cleanup: unverified
        \\Retained check directory: /tmp/?31m
        \\Recovery ownership token: token
        \\
    , writer.buffered());
}
