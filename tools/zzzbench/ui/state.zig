//! Transient UI state: the message slots the footer shows, the export flag,
//! and when the last run finished. The event loop's thread writes it, and
//! drawing on that thread reads it, clears a flash that has expired, and takes
//! the export flag.

const std = @import("std");
const time_compat = @import("time_compat");
const snapshot_export = @import("export.zig");

const flash_hold_ns: i128 = 2 * std.time.ns_per_s;
/// Formatted messages get longer than literals, so they hold longer.
const flash_fmt_hold_ns: i128 = 4 * std.time.ns_per_s;

pub const UiState = struct {
    sort_race: bool = false,
    /// Whether the OUTPUT panel is drawn.
    show_output: bool = false,
    flash_msg: ?[]const u8 = null,
    flash_until_ns: i128 = 0,
    /// Holds the text of `flashFmt`, into which `flash_msg` then points.
    flash_buf: [256]u8 = @splat(0),
    /// Shown in place of the flash until it is cleared, while the primary's
    /// probe is reconnecting. Borrowed.
    status_msg: ?[]const u8 = null,
    /// Set by `e`: the next frame drawn is exported, and this is cleared.
    pending_export: bool = false,
    /// Export confirmation uses the whole footer so its path stays visible.
    export_notice: bool = false,
    /// When the primary's last run finished, on the clock of
    /// `time_compat.nanoTimestamp`, for the hero's "3m ago". 0 before any has.
    last_done_ns: i128 = 0,

    /// Shows `msg` for a few seconds, and borrows it until the next message.
    pub fn flash(self: *UiState, msg: []const u8) void {
        self.export_notice = false;
        self.flash_msg = msg;
        self.flash_until_ns = time_compat.nanoTimestamp() + flash_hold_ns;
    }

    /// `flash` for a formatted message, copied and cut to `flash_buf`.
    pub fn flashFmt(self: *UiState, comptime fmt: []const u8, args: anytype) void {
        self.export_notice = false;
        const out = std.fmt.bufPrint(&self.flash_buf, fmt, args) catch self.flash_buf[0..];
        self.flash_msg = out;
        self.flash_until_ns = time_compat.nanoTimestamp() + flash_fmt_hold_ns;
    }

    /// Whether `msg` is held and has not expired, also while a status covers
    /// it: a prompt waits for its second keypress through a reconnect.
    pub fn isFlashing(self: *const UiState, msg: []const u8) bool {
        const held = self.flash_msg orelse return false;
        return std.mem.eql(u8, held, msg) and time_compat.nanoTimestamp() <= self.flash_until_ns;
    }

    pub fn setStatus(self: *UiState, msg: []const u8) void {
        self.status_msg = msg;
    }

    pub fn clearStatus(self: *UiState) void {
        self.status_msg = null;
    }

    /// True while the primary probe is disconnected: only that sets a status.
    pub fn isDisconnected(self: *const UiState) bool {
        return self.status_msg != null;
    }

    /// The message for the footer: the status, or else the flash until it
    /// expires.
    pub fn currentFlash(self: *UiState) ?[]const u8 {
        if (self.status_msg) |s| return s;
        if (self.flash_msg == null) return null;
        if (time_compat.nanoTimestamp() > self.flash_until_ns) {
            self.flash_msg = null;
            return null;
        }
        return self.flash_msg;
    }

    /// Age of the last completed run in seconds, or null if none.
    pub fn lastRunAgeSecs(self: *const UiState) ?i64 {
        if (self.last_done_ns == 0) return null;
        const age_ns = time_compat.nanoTimestamp() - self.last_done_ns;
        return @intCast(@max(0, @divTrunc(age_ns, std.time.ns_per_s)));
    }
};

/// Exports `bytes`, the frame on screen, if `e` asked for it, and flashes
/// where to. Called after every frame, whatever it showed.
pub fn consumeExport(ui: *UiState, bytes: []const u8) void {
    if (!ui.pending_export) return;
    ui.pending_export = false;
    var threaded: std.Io.Threaded = .init_single_threaded;
    var path_buf: [snapshot_export.path_capacity]u8 = undefined;
    if (snapshot_export.save(threaded.io(), .cwd(), bytes, time_compat.realtimeSeconds(), &path_buf)) |path| {
        ui.flashFmt("Saved {s}", .{path});
    } else |err| {
        ui.flashFmt("Export failed: {s}", .{@errorName(err)});
    }
    ui.export_notice = true;
    ui.flash_until_ns = time_compat.nanoTimestamp() + 8 * std.time.ns_per_s;
}

test "status outranks flash in the footer slot" {
    var ui = UiState{};
    ui.flash("transient");
    ui.setStatus("probe disconnected");
    try std.testing.expectEqualStrings("probe disconnected", ui.currentFlash().?);
    try std.testing.expect(ui.isDisconnected());
    ui.clearStatus();
    try std.testing.expectEqualStrings("transient", ui.currentFlash().?);
}

test "a held flash is recognised until it expires or is replaced" {
    var ui = UiState{};
    try std.testing.expect(!ui.isFlashing("press again"));
    ui.flash("press again");
    try std.testing.expect(ui.isFlashing("press again"));
    ui.setStatus("probe disconnected");
    try std.testing.expect(ui.isFlashing("press again"));
    ui.flash("something else");
    try std.testing.expect(!ui.isFlashing("press again"));
    ui.flash("press again");
    ui.flash_until_ns = 0;
    try std.testing.expect(!ui.isFlashing("press again"));
}

test "an expired flash clears itself" {
    var ui = UiState{};
    ui.flash("gone");
    ui.flash_until_ns = 0;
    try std.testing.expect(ui.currentFlash() == null);
    try std.testing.expect(ui.flash_msg == null);
}
