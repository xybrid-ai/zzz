//! Choosing devices: by ID, all of them, or in the picker that startup and the
//! dashboard's Compare share. `interactive` sets the terminal up and restores
//! it; `compare` runs inside the dashboard's.

const std = @import("std");
const tui = @import("tuiz");

const device = @import("discovery/device.zig");
const ssh = @import("discovery/ssh.zig");
const ssh_checks = @import("discovery/ssh_checks.zig");
const ssh_transport = @import("ssh_transport.zig");
const keys = @import("keys.zig");
const picker_screen = @import("ui/picker_screen.zig");
const theme = @import("ui/theme.zig");
const tty = @import("tty.zig");
const workers = @import("discovery/workers.zig");

pub const max_selected: usize = 5;

/// The line on stderr while discovery runs. The terminal keeps its normal
/// screen and mode, so Ctrl-C works while a command of discovery blocks.
pub const SearchStatus = struct {
    active: bool = false,

    pub fn begin(scope: []const u8) SearchStatus {
        if (std.c.isatty(std.posix.STDERR_FILENO) == 0) return .{};
        var buf: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        writeLoading(&writer, scope) catch return .{};
        tty.writeErr(writer.buffered()) catch return .{};
        return .{ .active = true };
    }

    pub fn clear(self: *SearchStatus) void {
        if (!self.active) return;
        // With stderr gone there is no line to clear.
        tty.writeErr("\r\x1b[2K") catch {};
        self.active = false;
    }
};

fn writeLoading(writer: *std.Io.Writer, scope: []const u8) !void {
    try writer.print("\r\x1b[2K{s}{s}zzzbench{s} · Searching for devices…  {s}{s}{s}", .{
        theme.bold,
        theme.accent,
        theme.reset,
        theme.sub,
        scope,
        theme.reset,
    });
}

pub const Selection = struct {
    indices: [max_selected]usize = undefined,
    len: usize = 0,

    pub fn append(self: *Selection, index: usize) !void {
        if (self.len == self.indices.len) return error.TooManyDevices;
        self.indices[self.len] = index;
        self.len += 1;
    }

    pub fn contains(self: Selection, index: usize) bool {
        return std.mem.indexOfScalar(usize, self.indices[0..self.len], index) != null;
    }

    pub fn toggle(self: *Selection, index: usize) !void {
        const found = std.mem.indexOfScalar(usize, self.indices[0..self.len], index) orelse {
            return self.append(index);
        };
        std.mem.copyForwards(usize, self.indices[found .. self.len - 1], self.indices[found + 1 .. self.len]);
        self.len -= 1;
    }
};

pub fn selectByIds(candidates: []const device.Candidate, csv: []const u8) !Selection {
    var selected: Selection = .{};
    var ids = std.mem.splitScalar(u8, csv, ',');
    while (ids.next()) |raw| {
        const id = std.mem.trim(u8, raw, " \t\r\n");
        if (id.len == 0) continue;
        for (candidates, 0..) |candidate, index| {
            if (!std.mem.eql(u8, candidate.id, id)) continue;
            if (!candidate.selectable) return error.DeviceUnavailable;
            if (!selected.contains(index)) try selected.append(index);
            break;
        } else return error.DeviceNotFound;
    }
    if (selected.len == 0) return error.NoDevicesSelected;
    return selected;
}

/// Every selectable device up to the cap, but none from the SSH config
/// group: `--all` takes what is attached or configured for zzzbench, never
/// a host that only ~/.ssh/config names.
pub fn selectAll(candidates: []const device.Candidate) Selection {
    var selected: Selection = .{};
    for (candidates, 0..) |candidate, index| {
        if (!candidate.selectable or candidate.source == .ssh_config) continue;
        selected.append(index) catch break;
    }
    return selected;
}

pub const Options = struct {
    /// Open the SSH config group from the start (`--platform linux`).
    expanded: bool = false,
    /// Asks the group's hosts what they are once it opens; null asks
    /// nothing, and they are asked at launch.
    checks: ?*ssh_checks.Checks = null,
    /// Said until the first key is pressed: why devices may be missing from
    /// the list (`catalog.Unlisted.notice`).
    notice: ?[]const u8 = null,
};

/// The device startup takes without asking: the only one found, usable, and
/// not named by ~/.ssh/config. Any SSH config host, beside it or alone,
/// opens the picker: those hosts are a choice, never a default. So does a
/// `notice`: the device meant may be one that is missing.
fn soleDevice(candidates: []const device.Candidate, notice: ?[]const u8) ?Selection {
    if (notice != null) return null;
    if (candidates.len != 1 or !candidates[0].selectable or candidates[0].source == .ssh_config) return null;
    return selectAll(candidates);
}

pub fn interactive(allocator: std.mem.Allocator, candidates: []device.Candidate, options: Options) !Selection {
    if (candidates.len == 0) return error.NoDevices;
    if (soleDevice(candidates, options.notice)) |only| return only;
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0 or std.c.isatty(std.posix.STDERR_FILENO) == 0) {
        return error.InteractiveSelectionNeedsTty;
    }

    var picker = try Picker.init(allocator, candidates, .{ .expanded = options.expanded, .checks = options.checks, .notice = options.notice });
    defer picker.deinit(allocator);
    picker.pickFirst();
    const has_keys = try tty.enterScreen(.stderr);
    defer tty.leaveScreen();
    if (!has_keys) return error.InteractiveSelectionNeedsTty;

    var typed: keys.Splitter = .{};
    var dirty = true;
    var drawn_for: ?std.posix.winsize = null;
    while (true) {
        const size = tty.sizeErr();
        if (dirty or !std.meta.eql(size, drawn_for)) picker.hidden = !try picker_screen.renderDevices(picker.list());
        dirty = false;
        drawn_for = size;
        var pfd = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&pfd, picker_screen.tick_ms) == 0) {
            if (typed.settle()) return error.SelectionCancelled;
            switch (picker.tick()) {
                .launch => return picker.selection,
                .redraw => dirty = true,
                .none, .cancel => {},
            }
            continue;
        }
        var input: [keys.read_max]u8 = undefined;
        const n = try std.posix.read(std.posix.STDIN_FILENO, &input);
        if (n == 0) return error.SelectionCancelled;
        var burst: keys.Iterator = .{ .bytes = input[0..n], .splitter = &typed };
        while (burst.next()) |key| switch (picker.press(key)) {
            .launch => return picker.selection,
            .cancel => return error.SelectionCancelled,
            .redraw => dirty = true,
            .none => {},
        };
    }
}

/// Discovery feedback inside the dashboard's existing alternate screen.
pub fn searching() !void {
    try picker_screen.renderCompareSearching();
}

pub fn preparing(name: []const u8) !void {
    try picker_screen.renderComparePreparing(name);
}

/// The dashboard already owns raw mode and the alternate screen. Unlike
/// startup, Compare always shows the choices and needs two devices.
pub fn compare(allocator: std.mem.Allocator, candidates: []device.Candidate, initial: Selection, options: Options) !Selection {
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0)
        return error.InteractiveSelectionNeedsTty;
    var picker = try Picker.init(allocator, candidates, .{
        .min_selected = 2,
        .expanded = options.expanded,
        .checks = options.checks,
        .notice = options.notice,
        .initial = availableSelection(candidates, initial),
    });
    defer picker.deinit(allocator);
    var typed: keys.Splitter = .{};
    while (true) {
        // Every pass, not only on a change: Compare redraws for a resized
        // terminal this way.
        picker.hidden = !try picker_screen.renderCompareDevices(picker.list());
        var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, picker_screen.tick_ms) == 0) {
            if (typed.settle()) return error.SelectionCancelled;
            if (picker.tick() == .launch) return picker.selection;
            continue;
        }
        var input: [keys.read_max]u8 = undefined;
        const n = try std.posix.read(std.posix.STDIN_FILENO, &input);
        if (n == 0) return error.SelectionCancelled;
        var burst: keys.Iterator = .{ .bytes = input[0..n], .splitter = &typed };
        while (burst.next()) |key| switch (picker.press(key)) {
            .launch => return picker.selection,
            .cancel => return error.SelectionCancelled,
            .redraw, .none => {},
        };
    }
}

fn availableSelection(candidates: []const device.Candidate, initial: Selection) Selection {
    var selected: Selection = .{};
    for (initial.indices[0..@min(initial.len, max_selected)]) |index| {
        if (index >= candidates.len or !candidates[index].selectable or selected.contains(index)) continue;
        selected.append(index) catch break;
    }
    return selected;
}

pub const Action = enum { none, redraw, launch, cancel };

/// The selection a device frame stands for, and what each key does to it.
/// The rows outside the SSH config group come first, then the group's
/// header, then — while it is open — its hosts. Pure, so tests drive it
/// without a terminal.
pub const Picker = struct {
    candidates: []device.Candidate,
    lines: []picker_screen.Line,
    line_count: usize = 0,
    selection: Selection = .{},
    /// Index into `lines`.
    cursor: usize = 0,
    expanded: bool = false,
    group_len: usize = 0,
    checks: ?*ssh_checks.Checks = null,
    min_selected: usize = 1,
    /// Enter was pressed while picked hosts were still answering.
    pending_launch: bool = false,
    /// The terminal is too small for the rows: no key but cancel is taken.
    hidden: bool = false,
    /// `Config.notice`, or text in `note_buf`.
    note: ?[]const u8 = null,
    note_buf: [192]u8 = undefined,

    const Config = struct {
        min_selected: usize = 1,
        expanded: bool = false,
        checks: ?*ssh_checks.Checks = null,
        initial: Selection = .{},
        notice: ?[]const u8 = null,
    };

    /// Borrows `candidates`, whose rows its checks fill in, and what `config`
    /// points to; `deinit` frees only the lines.
    pub fn init(allocator: std.mem.Allocator, candidates: []device.Candidate, config: Config) !Picker {
        var picker: Picker = .{
            .candidates = candidates,
            .lines = try allocator.alloc(picker_screen.Line, candidates.len + 1),
            .selection = config.initial,
            .checks = config.checks,
            .min_selected = config.min_selected,
            .note = config.notice,
        };
        for (candidates) |candidate| picker.group_len += @intFromBool(candidate.source == .ssh_config);
        // An open group keeps what is picked in it in view.
        var open = config.expanded;
        for (config.initial.indices[0..config.initial.len]) |index| open = open or candidates[index].source == .ssh_config;
        picker.layout();
        if (open) picker.expand();
        picker.cursor = picker.firstLine(config.initial) orelse 0;
        return picker;
    }

    pub fn deinit(self: *Picker, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
    }

    /// The first picked row's line, else the first selectable row's.
    fn firstLine(self: *const Picker, initial: Selection) ?usize {
        if (initial.len > 0) {
            if (self.lineOf(initial.indices[0])) |at| return at;
        }
        for (self.lines[0..self.line_count], 0..) |line, at| switch (line) {
            .device => |index| if (self.candidates[index].selectable) return at,
            .group => {},
        };
        return null;
    }

    fn lineOf(self: *const Picker, index: usize) ?usize {
        for (self.lines[0..self.line_count], 0..) |line, at| switch (line) {
            .device => |found| if (found == index) return at,
            .group => {},
        };
        return null;
    }

    /// Startup's default: the first device that can be selected, picked —
    /// never a host from the SSH config group.
    fn pickFirst(self: *Picker) void {
        for (self.lines[0..self.line_count], 0..) |line, at| switch (line) {
            .device => |index| if (self.candidates[index].selectable and self.candidates[index].source != .ssh_config) {
                self.cursor = at;
                // Fails only on a full selection, which then keeps its picks.
                if (!self.selection.contains(index)) self.selection.append(index) catch {};
                return;
            },
            .group => {},
        };
    }

    fn layout(self: *Picker) void {
        var count: usize = 0;
        for (self.candidates, 0..) |candidate, index| {
            if (candidate.source == .ssh_config) continue;
            self.lines[count] = .{ .device = index };
            count += 1;
        }
        if (self.group_len > 0) {
            self.lines[count] = .group;
            count += 1;
            if (self.expanded) for (self.candidates, 0..) |candidate, index| {
                if (candidate.source != .ssh_config) continue;
                self.lines[count] = .{ .device = index };
                count += 1;
            };
        }
        self.line_count = count;
        if (self.cursor >= count) self.cursor = count -| 1;
    }

    fn groupLine(self: *const Picker) ?usize {
        for (self.lines[0..self.line_count], 0..) |line, at| {
            if (line == .group) return at;
        }
        return null;
    }

    /// Opening the group asks its hosts what they are, a few at a time.
    fn expand(self: *Picker) void {
        self.expanded = true;
        self.layout();
        if (self.checks) |checks| checks.startAll(self.candidates);
    }

    fn collapse(self: *Picker) void {
        self.expanded = false;
        self.layout();
        self.cursor = self.groupLine() orelse self.cursor;
    }

    fn inGroup(self: *const Picker, at: usize) bool {
        return switch (self.lines[at]) {
            .device => |index| self.candidates[index].source == .ssh_config,
            .group => false,
        };
    }

    fn press(self: *Picker, key: keys.Key) Action {
        if (self.hidden and key != .cancel) return .none;
        if (!self.pending_launch) self.note = null;
        if (key == .cancel) return .cancel;
        if (self.line_count == 0) return .none;
        switch (key) {
            .up => self.cursor = if (self.cursor == 0) self.line_count - 1 else self.cursor - 1,
            .down => self.cursor = (self.cursor + 1) % self.line_count,
            .toggle => switch (self.lines[self.cursor]) {
                .group => if (self.expanded) self.collapse() else self.expand(),
                .device => |index| {
                    if (!self.candidates[index].selectable) return .none;
                    self.selection.toggle(index) catch self.say("at most {d} devices at once", .{max_selected});
                },
            },
            .right => {
                if (self.lines[self.cursor] != .group or self.expanded) return .none;
                self.expand();
            },
            .left => {
                const on_open_group = self.lines[self.cursor] == .group and self.expanded;
                if (!on_open_group and !self.inGroup(self.cursor)) return .none;
                self.collapse();
            },
            .select => return self.launch(),
            .cancel, .unknown => return .none,
        }
        return .redraw;
    }

    /// Launch, unless a picked host is still to answer: then have it asked
    /// before any host nobody picked, wait for it, and let `tick` launch.
    fn launch(self: *Picker) Action {
        if (self.selection.len < self.min_selected) return .none;
        const checks = self.checks orelse return .launch;
        var waiting: ?usize = null;
        var others = false;
        for (self.selection.indices[0..self.selection.len]) |index| {
            // A no-op for a row without a check, or one already started.
            checks.start(self.candidates, index);
            if (!checks.busy(index)) continue;
            if (waiting == null) waiting = index else others = true;
        }
        const index = waiting orelse {
            self.pending_launch = false;
            return .launch;
        };
        // Each goes to the front, so the first pick goes last.
        var at = self.selection.len;
        while (at > 0) {
            at -= 1;
            checks.askNext(self.selection.indices[at]);
        }
        self.pending_launch = true;
        self.say("waiting for {s}{s} to answer…", .{ self.candidates[index].name, if (others) " and others" else "" });
        return .redraw;
    }

    /// Fold in checks that finished, and launch once the picked hosts have
    /// all answered. One that answered as unusable is dropped, and the
    /// picker stays open so the person sees why.
    pub fn tick(self: *Picker) Action {
        const checks = self.checks orelse return .none;
        const changed = checks.apply(self.candidates);
        if (!self.pending_launch) return if (changed) .redraw else .none;
        for (self.selection.indices[0..self.selection.len]) |index| {
            if (checks.busy(index)) return if (changed) .redraw else .none;
        }
        self.pending_launch = false;
        var dropped: ?usize = null;
        var at = self.selection.len;
        while (at > 0) {
            at -= 1;
            const index = self.selection.indices[at];
            if (self.candidates[index].selectable) continue;
            // Only adding one can fail, and this one is in it.
            self.selection.toggle(index) catch {};
            dropped = index;
        }
        if (dropped) |index| {
            self.say("{s}: {s} — not launched", .{ self.candidates[index].name, self.candidates[index].transport_state });
            return .redraw;
        }
        return self.launch();
    }

    fn say(self: *Picker, comptime fmt: []const u8, args: anytype) void {
        self.note = std.fmt.bufPrint(&self.note_buf, fmt, args) catch self.note_buf[0..0];
    }

    pub fn list(self: *const Picker) picker_screen.DeviceList {
        return .{
            .candidates = self.candidates,
            .lines = self.lines[0..self.line_count],
            .cursor = self.cursor,
            .picked = self.selection.indices[0..self.selection.len],
            .expanded = self.expanded,
            .group_len = self.group_len,
            .note = self.note,
        };
    }
};

test "selection preserves requested id order" {
    const candidates = [_]device.Candidate{
        .{ .platform = .android, .id = "pixel", .name = "Pixel", .transport = "usb" },
        .{ .platform = .ios, .id = "iphone", .name = "iPhone", .transport = "coredevice" },
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    const selected = try selectByIds(&candidates, "iphone,pixel");
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expectEqual(@as(usize, 1), selected.indices[0]);
    try std.testing.expectEqual(@as(usize, 0), selected.indices[1]);
}

test "selection rejects an unknown id" {
    const candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    try std.testing.expectError(error.DeviceNotFound, selectByIds(&candidates, "pixel"));
}

test "select all obeys the dashboard's five-device cap" {
    const candidate: device.Candidate = .{ .platform = .host, .id = "host", .name = "Mac", .transport = "local" };
    const candidates = [_]device.Candidate{candidate} ** 7;
    try std.testing.expectEqual(max_selected, selectAll(&candidates).len);
}

test "unavailable devices are visible but cannot be selected" {
    const candidates = [_]device.Candidate{
        .{ .platform = .android, .id = "locked", .name = "Pixel", .transport = "adb-usb", .transport_state = "unauthorized", .selectable = false },
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };

    try std.testing.expectError(error.DeviceUnavailable, selectByIds(&candidates, "locked"));
    const selected = selectAll(&candidates);
    try std.testing.expectEqual(@as(usize, 1), selected.len);
    try std.testing.expectEqual(@as(usize, 1), selected.indices[0]);
}

test "loading frame identifies the CLI before device discovery" {
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    try writeLoading(&writer, "Android · iOS · this Mac");

    const rendered = writer.buffered();
    const title_at = std.mem.indexOf(u8, rendered, "zzzbench") orelse return error.MissingTitle;
    const search_at = std.mem.indexOf(u8, rendered, "Searching for devices") orelse return error.MissingSearchState;
    try std.testing.expect(title_at < search_at);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Android · iOS · this Mac") != null);
}

fn testPicker(candidates: []device.Candidate, config: Picker.Config) !Picker {
    return Picker.init(std.testing.allocator, candidates, config);
}

test "comparison picker requires two devices and processes arrows plus space" {
    const candidate: device.Candidate = .{ .platform = .host, .id = "host", .name = "Mac", .transport = "local" };
    var candidates = [_]device.Candidate{candidate} ** 3;
    var picker = try testPicker(&candidates, .{ .min_selected = 2 });
    defer picker.deinit(std.testing.allocator);
    try std.testing.expectEqual(Action.none, picker.press(.select));
    _ = picker.press(.toggle);
    try std.testing.expectEqual(Action.none, picker.press(.select));
    _ = picker.press(.down);
    _ = picker.press(.toggle);
    try std.testing.expectEqual(Action.launch, picker.press(.select));
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, picker.selection.indices[0..picker.selection.len]);
    _ = picker.press(.toggle);
    try std.testing.expectEqual(Action.none, picker.press(.select));
    _ = picker.press(.up);
    _ = picker.press(.up);
    try std.testing.expectEqual(@as(usize, 2), picker.cursor);
    _ = picker.press(.down);
    try std.testing.expectEqual(@as(usize, 0), picker.cursor);
}

test "comparison picker rejects unavailable devices and stops at five" {
    const candidate: device.Candidate = .{ .platform = .host, .id = "host", .name = "Mac", .transport = "local" };
    var candidates = [_]device.Candidate{candidate} ** 7;
    candidates[0].selectable = false;
    var picker = try testPicker(&candidates, .{ .min_selected = 2 });
    defer picker.deinit(std.testing.allocator);
    picker.cursor = 0;
    _ = picker.press(.toggle);
    try std.testing.expectEqual(@as(usize, 0), picker.selection.len);
    for (1..candidates.len) |_| {
        _ = picker.press(.down);
        _ = picker.press(.toggle);
    }
    try std.testing.expectEqual(max_selected, picker.selection.len);
    try std.testing.expect(!picker.selection.contains(0));
    try std.testing.expect(!picker.selection.contains(6));
    try std.testing.expect(picker.note != null);
}

test "comparison picker cancels an empty or single-device selection" {
    var candidates = [_]device.Candidate{.{ .platform = .host, .id = "host", .name = "Mac", .transport = "local" }};
    var picker = try testPicker(&candidates, .{ .min_selected = 2, .initial = selectAll(&candidates) });
    defer picker.deinit(std.testing.allocator);
    try std.testing.expectEqual(Action.none, picker.press(.select));
    try std.testing.expectEqual(Action.cancel, picker.press(.cancel));
    var empty = [_]device.Candidate{};
    var nothing = try testPicker(&empty, .{ .min_selected = 2 });
    defer nothing.deinit(std.testing.allocator);
    try std.testing.expectEqual(Action.none, nothing.press(.select));
    try std.testing.expectEqual(Action.cancel, nothing.press(.cancel));
}

test "comparison picker removes stale unavailable and duplicate initial choices" {
    const candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "host", .name = "Mac", .transport = "local" },
        .{ .platform = .android, .id = "locked", .name = "Phone", .transport = "adb-usb", .selectable = false },
    };
    const initial: Selection = .{ .indices = .{ 0, 1, 9, 0, 0 }, .len = 4 };
    const selected = availableSelection(&candidates, initial);
    try std.testing.expectEqualSlices(usize, &.{0}, selected.indices[0..selected.len]);
}

fn configHost(comptime alias: []const u8, route: device.Route) device.Candidate {
    return .{
        .platform = .linux,
        .id = "ssh:" ++ alias,
        .name = alias,
        .transport = "ssh",
        .transport_state = device.state_unchecked,
        .source = .ssh_config,
        .route = route,
    };
}

test "SSH config hosts start folded under one header and open on space or right" {
    var candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
        configHost("pi", .direct),
        configHost("nas", .jump),
        configHost("orb", .command),
    };
    var picker = try testPicker(&candidates, .{});
    defer picker.deinit(std.testing.allocator);
    picker.pickFirst();
    // The Mac, then the header; the hosts are folded away.
    try std.testing.expectEqual(@as(usize, 2), picker.line_count);
    try std.testing.expect(picker.lines[1] == .group);
    try std.testing.expectEqualSlices(usize, &.{0}, picker.selection.indices[0..picker.selection.len]);
    _ = picker.press(.down);
    try std.testing.expectEqual(Action.none, picker.press(.left));
    try std.testing.expectEqual(Action.redraw, picker.press(.right));
    try std.testing.expectEqual(@as(usize, 5), picker.line_count);
    try std.testing.expectEqual(@as(usize, 1), picker.cursor);
    try std.testing.expectEqual(Action.none, picker.press(.right));
    // Pick a host, then fold the group from inside it: the cursor lands on
    // the header and the pick stays.
    _ = picker.press(.down);
    _ = picker.press(.toggle);
    try std.testing.expect(picker.selection.contains(1));
    _ = picker.press(.left);
    try std.testing.expectEqual(@as(usize, 2), picker.line_count);
    try std.testing.expectEqual(@as(usize, 1), picker.cursor);
    try std.testing.expect(picker.selection.contains(1));
    _ = picker.press(.toggle);
    try std.testing.expectEqual(@as(usize, 5), picker.line_count);
}

/// Answers for SSH config hosts in place of `ssh_checks.Checks.ask`.
const Answering = struct {
    var crowd: workers.TestCrowd = undefined;

    fn ask(_: std.mem.Allocator, _: std.mem.Allocator, _: std.Io, host: []const u8, limits: ssh_transport.Limits) error{ OutOfMemory, Canceled }!ssh.Check {
        crowd.visit(host, limits) catch return .{ .state = "unreachable" };
        return .{ .state = "ready", .selectable = true };
    }
};

test "enter asks the picked hosts ahead of those still queued, then launches" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var candidates = [_]device.Candidate{
        configHost("pi-0", .direct), configHost("pi-1", .direct), configHost("pi-2", .direct), configHost("pi-3", .direct),
        configHost("pi-4", .direct), configHost("pi-5", .direct), configHost("pi-6", .direct), configHost("pi-7", .direct),
        configHost("pi-8", .direct), configHost("pi-9", .direct), configHost("nas", .direct),  configHost("orb", .direct),
    };
    Answering.crowd = .{ .io = std.testing.io, .expected = candidates.len, .passes = 0 };
    var checks = try ssh_checks.Checks.init(gpa, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Answering.ask;
    var picker = try testPicker(&candidates, .{ .expanded = true, .checks = &checks });
    defer picker.deinit(gpa);
    try Answering.crowd.waitArrived(8);
    try picker.selection.append(10);
    try picker.selection.append(11);
    try std.testing.expectEqual(Action.redraw, picker.press(.select));
    try std.testing.expectEqualStrings("waiting for nas and others to answer…", picker.note.?);
    Answering.crowd.allow(candidates.len);
    const patience: ssh_transport.Limits = .within(5 * std.time.ns_per_s);
    while (picker.tick() != .launch) {
        try patience.check();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqualStrings("nas", Answering.crowd.names[8]);
    try std.testing.expectEqualStrings("orb", Answering.crowd.names[9]);
}

test "a group with a picked host opens, and --platform linux opens it too" {
    var candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
        configHost("pi", .direct),
    };
    var initial: Selection = .{};
    try initial.append(1);
    var picked = try testPicker(&candidates, .{ .min_selected = 2, .initial = initial });
    defer picked.deinit(std.testing.allocator);
    try std.testing.expect(picked.expanded);
    try std.testing.expectEqual(@as(usize, 2), picked.cursor);
    var linux = try testPicker(&candidates, .{ .expanded = true });
    defer linux.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), linux.line_count);
}

test "a lone device launches without the picker, unless ~/.ssh/config names a host" {
    const mac: device.Candidate = .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" };
    const alone = soleDevice(&.{mac}, null).?;
    try std.testing.expectEqualSlices(usize, &.{0}, alone.indices[0..alone.len]);
    // One SSH config host beside it, or one alone: the picker opens.
    try std.testing.expect(soleDevice(&.{ mac, configHost("pi", .direct) }, null) == null);
    try std.testing.expect(soleDevice(&.{configHost("pi", .direct)}, null) == null);
    // A lone device that cannot be used opens it too, to say why.
    var offline = mac;
    offline.selectable = false;
    try std.testing.expect(soleDevice(&.{offline}, null) == null);
    // So does one that may not be the only one.
    try std.testing.expect(soleDevice(&.{mac}, "adb failed") == null);
}

test "a picker says which devices may be missing until a key is pressed" {
    var candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    var buf: [64 * 1024]u8 = undefined;
    const v = tui.Viewport.fromWinsize(.{ .col = 100, .row = 30, .xpixel = 0, .ypixel = 0 }, theme.limits);
    inline for (.{ false, true }) |comparing| {
        var picker = try testPicker(&candidates, .{ .notice = "adb failed — Android phones are not listed" });
        defer picker.deinit(std.testing.allocator);
        picker.pickFirst();
        var out: std.Io.Writer = .fixed(&buf);
        try picker_screen.drawDeviceList(picker.list(), v, &out, comparing);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "adb failed — Android phones are not listed") != null);
        _ = picker.press(.down);
        try std.testing.expectEqual(@as(?[]const u8, null), picker.note);
    }
}

test "a picker the terminal has no room for takes no key but cancel" {
    var candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
        configHost("pi", .direct),
    };
    var picker = try testPicker(&candidates, .{ .notice = "adb failed" });
    defer picker.deinit(std.testing.allocator);
    picker.pickFirst();
    picker.hidden = true;
    // The second round is on the group's header, which space opens.
    for (0..2) |at| {
        picker.cursor = at;
        for (std.enums.values(keys.Key)) |key| {
            if (key == .cancel) continue;
            try std.testing.expectEqual(Action.none, picker.press(key));
        }
        try std.testing.expectEqual(at, picker.cursor);
        try std.testing.expectEqual(@as(usize, 2), picker.line_count);
        try std.testing.expectEqualSlices(usize, &.{0}, picker.selection.indices[0..picker.selection.len]);
        try std.testing.expectEqualStrings("adb failed", picker.note.?);
    }
    try std.testing.expectEqual(Action.cancel, picker.press(.cancel));
    picker.hidden = false;
    try std.testing.expectEqual(Action.launch, picker.press(.select));
}

test "startup never picks an SSH config host by default, and --all skips them" {
    var candidates = [_]device.Candidate{
        configHost("pi", .direct),
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    candidates[0].transport_state = "ready";
    var picker = try testPicker(&candidates, .{ .expanded = true });
    defer picker.deinit(std.testing.allocator);
    picker.pickFirst();
    try std.testing.expectEqualSlices(usize, &.{1}, picker.selection.indices[0..picker.selection.len]);
    const all = selectAll(&candidates);
    try std.testing.expectEqualSlices(usize, &.{1}, all.indices[0..all.len]);
}

test "the frame of a folded group shows its header and summary, not its hosts" {
    var candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
        configHost("pi-in-the-group", .direct),
        configHost("nas-in-the-group", .command),
    };
    var picker = try testPicker(&candidates, .{});
    defer picker.deinit(std.testing.allocator);
    var buf: [64 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(.{ .col = 140, .row = 30, .xpixel = 0, .ypixel = 0 }, theme.limits);
    try picker_screen.drawDeviceList(picker.list(), v, &out, false);
    var frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "~/.ssh/config") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "2 hosts") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "▸") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "pi-in-the-group") == null);
    _ = picker.press(.down);
    out = .fixed(&buf);
    try picker_screen.drawDeviceList(picker.list(), v, &out, false);
    frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "opens the group") != null);
    _ = picker.press(.toggle);
    _ = picker.press(.down);
    _ = picker.press(.down);
    out = .fixed(&buf);
    try picker_screen.drawDeviceList(picker.list(), v, &out, false);
    frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "▾") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "  pi-in-the-group") != null);
    // The cursor is on the ProxyCommand host: its row says when it is asked.
    try std.testing.expect(std.mem.indexOf(u8, frame, "ProxyCommand") != null);
    var lines = std.mem.splitScalar(u8, frame, '\n');
    while (lines.next()) |line| try std.testing.expect(tui.cell.width(line) < 140);
}

/// The built bench on a terminal, showing the picker at startup with two hosts
/// of an SSH config.
const BuiltPicker = struct {
    const process = @import("process.zig");
    const Terminal = @import("stand_in.zig").Terminal;
    const io = std.testing.io;

    tmp: std.testing.TmpDir,
    terminal: Terminal,
    child: std.process.Child,

    fn init() !BuiltPicker {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, ".ssh");
        try tmp.dir.writeFile(io, .{ .sub_path = ".ssh/config", .data = "Host example-pi\nHost example-board\n" });
        const home = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var environ: std.process.Environ.Map = .init(std.testing.allocator);
        defer environ.deinit();
        try environ.put("PATH", "/no-such-zzzbench-test-path");
        try environ.put("HOME", home);

        var terminal: Terminal = try .init();
        errdefer terminal.deinit();
        var child = try terminal.start(&.{ @import("test_options").zzzbench_exe, "--platform", "linux" }, &environ, .terminal);
        errdefer process.cleanup(&child, io);
        try terminal.waitFor(Terminal.frame_end);
        return .{ .tmp = tmp, .terminal = terminal, .child = child };
    }

    fn deinit(self: *BuiltPicker) void {
        process.cleanup(&self.child, io);
        self.terminal.deinit();
        self.tmp.cleanup();
    }
};

test "a signal ends the picker at startup once the terminal is as it was" {
    var picker: BuiltPicker = try .init();
    defer picker.deinit();
    try std.posix.kill(picker.child.id.?, .TERM);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try picker.terminal.finish(&picker.child));
    _ = try picker.terminal.expectLeft(1);
}

test "a terminal that takes no output does not keep the picker from ending" {
    var picker: BuiltPicker = try .init();
    defer picker.deinit();
    try picker.terminal.hold();
    try picker.terminal.press("\x1b");
    try picker.terminal.waitForFirstMode();
    try std.posix.kill(picker.child.id.?, .INT);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .INT }, try picker.terminal.finish(&picker.child));
}

test "a function key that a slow connection splits does not cancel the picker" {
    var picker: BuiltPicker = try .init();
    defer picker.deinit();
    const terminal = &picker.terminal;
    try std.testing.expectEqual(null, std.mem.indexOf(u8, terminal.drawn.written(), "▸"));
    // Shift-F2, its last byte long after the others. Then the group is closed.
    try terminal.press("\x1b[1;2");
    try std.Io.sleep(BuiltPicker.io, .fromMilliseconds(3 * picker_screen.tick_ms), .awake);
    try terminal.press("Q");
    try terminal.press("h");
    try terminal.waitFor("▸");
    // Nothing follows this one, so it is Escape.
    try terminal.press("\x1b");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try terminal.finish(&picker.child));
}
