//! The full screens that are neither the dashboard nor a comparison: the
//! device list, the model list, the run parameters, and the sync screen that
//! replaces the model list while a chosen model is hashed, uploaded and
//! verified. Syncing blocks, for tens of seconds with a large model, so a
//! frame is drawn before each of its phases and as an upload grows.
//!
//! The screens opened from the dashboard are drawn on stdout, as it is. The
//! device screen at startup is drawn on stderr, so that `zzzbench | tee`
//! works.

const std = @import("std");
const tui = @import("tuiz");

const catalog = @import("../model_catalog.zig");
const device = @import("../discovery/device.zig");
const model_sync = @import("../model_sync.zig");
const run_policy = @import("../run_policy.zig");
const theme = @import("theme.zig");
const test_viewport = @import("test_viewport.zig");
const title_bar = @import("title_bar.zig");
const tty = @import("../tty.zig");

/// Rows the picker spends on chrome: title, blank, column header,
/// rule, then the blank + selection explanation + legend under the list.
const picker_chrome_rows: usize = 7;

const frame_buf_size: usize = 64 * 1024;

/// How long a screen waits for a key before it looks at whatever else changes
/// it: a check that has ended, a terminal that was resized. The signal of a
/// resize does not end the wait, as `std.posix.poll` goes on after one, and
/// its flag, `tui.terminal.takeResize`, is for the dashboard to take. An ESC
/// that nothing follows for as long is Escape (`keys.Splitter.settle`).
pub const tick_ms: i32 = 100;

/// False when it drew `resizeHint` in place of the choices, which goes for
/// every screen that takes keys.
pub fn renderPicker(models: []const catalog.Model, cursor: usize, visible: usize) !bool {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = view();
    try drawPicker(models, cursor, visible, v, &out);
    try tty.write(out.buffered());
    return !v.too_small;
}

pub fn renderSync(status: model_sync.Status) !void {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try drawSync(status, view(), &out);
    try tty.write(out.buffered());
}

/// Of stdout, where every screen but the one at startup is drawn.
fn view() tui.Viewport {
    return viewOf(tui.terminal.size());
}

/// `size` is of the terminal the frame goes to, and null when it goes to none.
fn viewOf(size: ?std.posix.winsize) tui.Viewport {
    return tui.Viewport.fromWinsize(size orelse .{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 }, theme.limits);
}

/// How many of `count` models a terminal of this height can show at once.
pub fn visibleRows(count: usize) usize {
    return visibleRowsOf(view(), count);
}

fn visibleRowsOf(v: tui.Viewport, count: usize) usize {
    const rows = v.rowsOr(24);
    if (rows <= picker_chrome_rows + 1) return 1;
    return @min(count, rows - picker_chrome_rows);
}

/// First row of the window that keeps `cursor` on screen, scrolling
/// only when the cursor would otherwise leave it.
fn windowStart(cursor: usize, count: usize, visible: usize) usize {
    if (visible >= count) return 0;
    const half = visible / 2;
    if (cursor < half) return 0;
    return @min(cursor - half, count - visible);
}

/// All there is of a screen that takes keys on a terminal too small for it.
/// Whoever reads the keys then takes only cancel: nobody sees what another
/// would choose.
fn resizeHint(canvas: *tui.Canvas, v: tui.Viewport) !void {
    try canvas.writeRaw(theme.sub);
    try canvas.writeRaw(tui.cell.truncate("q cancel · resize to at least 56 × 20", @as(usize, v.cols) -| 1));
    try canvas.writeRaw(theme.reset);
    try canvas.finish();
}

fn drawPicker(
    models: []const catalog.Model,
    cursor: usize,
    visible: usize,
    v: tui.Viewport,
    out: *std.Io.Writer,
) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    if (v.too_small) return resizeHint(&canvas, v);
    try header(&canvas, v, "select model");

    // The two leading spaces are the cursor marker's column.
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}  {s}{s: <31}{s: <9}{s: <14}{s: >11}   {s}{s}", .{
        theme.margin_pad,
        theme.label,
        "MODEL",
        "QUANT",
        "ARCH",
        "SIZE",
        "SOURCE / STATUS",
        theme.reset,
    });
    try canvas.row(tui.cell.truncate(lw.buffered(), theme.margin + v.content_w));
    try canvas.rule(v.content_w);

    const start = windowStart(cursor, models.len, visible);
    const end = @min(start + visible, models.len);
    for (models[start..end], start..) |model, index| try modelRow(&canvas, model, index == cursor, v.content_w);

    try canvas.blank();
    const reason = if (cursor < models.len) models[cursor].unavailableReason() else null;
    var explanation: std.Io.Writer = .fixed(&canvas.scratch);
    try explanation.print("{s}{s}{s}{s}", .{
        theme.margin_pad,
        if (reason != null) theme.orange else theme.faint,
        reason orelse "Choose a model for the text-generation benchmark.",
        theme.reset,
    });
    try canvas.row(tui.cell.truncate(explanation.buffered(), theme.margin + v.content_w));
    var legend: std.Io.Writer = .fixed(&canvas.scratch);
    try legend.print("{s}{s}", .{ theme.margin_pad, theme.faint });
    try writeKey(&legend, "↑/↓", "move");
    if (reason == null) {
        try writeKey(&legend, "enter", "select");
    } else {
        try legend.print("{s}[enter]unavailable  ", .{theme.disabled});
    }
    try writeKey(&legend, "q", "cancel");
    if (models.len > visible) {
        try legend.print("   {s}{d}/{d}", .{ theme.faint, cursor + 1, models.len });
    }
    try legend.writeAll(theme.reset);
    try canvas.writeRaw(tui.cell.truncate(legend.buffered(), theme.margin + v.content_w));
    try canvas.finish();
}

fn modelRow(canvas: *tui.Canvas, model: catalog.Model, on_cursor: bool, content_w: usize) !void {
    var name_buf: [96]u8 = undefined;
    var arch_buf: [64]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&canvas.scratch);

    const unavailable = model.unavailableReason() != null;
    const name_color = if (unavailable) theme.disabled else if (on_cursor) theme.accent else theme.text;
    const rest_color = if (unavailable) theme.disabled else if (on_cursor) theme.sub else theme.mid;
    try lw.print("{s}{s}{s} ", .{
        theme.margin_pad,
        if (on_cursor) theme.accent else theme.faint,
        if (on_cursor) "›" else " ",
    });
    try lw.writeAll(name_color);
    try padded(&lw, tui.sanitize.into(&name_buf, model.name), 31);
    try lw.print("{s}", .{rest_color});
    try padded(&lw, model.quant, 9);
    try padded(&lw, tui.sanitize.into(&arch_buf, model.architecture), 14);

    var size_buf: [24]u8 = undefined;
    const size = try std.fmt.bufPrint(&size_buf, "{Bi:.2}", .{model.size_bytes});
    const size_w = tui.cell.width(size);
    if (size_w < 11) try tui.padWidth(&lw, 11 - size_w);
    try lw.writeAll(size);
    try lw.print("   {s}{s}", .{ if (unavailable) theme.disabled else theme.faint, model.source.label() });
    if (unavailable) try lw.writeAll(" · unavailable");
    try lw.writeAll(theme.reset);
    try canvas.row(tui.cell.truncate(lw.buffered(), theme.margin + content_w));
}

/// The same for the device list, whose explanation or footnote stands under
/// the legend.
const device_chrome_rows: usize = 7;

/// One line of the device list: a device, or the header of the SSH config
/// group, whose members follow it while it is open.
pub const Line = union(enum) {
    device: usize,
    group,
};

/// What a device frame shows.
pub const DeviceList = struct {
    candidates: []const device.Candidate,
    lines: []const Line,
    /// Index into `lines`.
    cursor: usize,
    /// Picked candidates, by index.
    picked: []const usize,
    /// Whether the SSH config group shows its members.
    expanded: bool = false,
    /// How many hosts the SSH config group holds.
    group_len: usize = 0,
    /// Said under the legend in place of the cursor row's explanation: a
    /// launch waiting on a host, a host dropped from the selection.
    note: ?[]const u8 = null,
};

pub fn renderDevices(list: DeviceList) !bool {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = viewOf(tty.sizeErr());
    try drawDeviceList(list, v, &out, false);
    try tty.writeErr(out.buffered());
    return !v.too_small;
}

pub fn renderCompareSearching() !void {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try drawCompareSearching(view(), &out);
    try tty.write(out.buffered());
}

fn drawCompareSearching(v: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    if (!v.too_small) try header(&canvas, v, "compare devices");
    try canvas.writeRaw(theme.sub);
    const text = if (v.too_small) "Compare devices · Searching…" else theme.margin_pad ++ "Searching for connected devices…";
    try canvas.writeRaw(tui.cell.truncate(text, @as(usize, v.cols) -| 1));
    try canvas.writeRaw(theme.reset);
    try canvas.finish();
}

pub fn renderComparePreparing(name: []const u8) !void {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try drawComparePreparing(name, view(), &out);
    try tty.write(out.buffered());
}

fn drawComparePreparing(name: []const u8, v: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    if (!v.too_small) try header(&canvas, v, "compare devices");
    const width = if (v.too_small) @as(usize, v.cols) -| 1 else v.content_w;
    var safe: [512]u8 = undefined;
    var message: std.Io.Writer = .fixed(&canvas.scratch);
    try message.print("{s}Preparing {s}…{s}", .{
        theme.sub,
        tui.cell.truncate(tui.sanitize.into(&safe, name), width -| 11),
        theme.reset,
    });
    if (!v.too_small) try canvas.writeRaw(theme.margin_pad);
    try canvas.writeRaw(tui.cell.truncate(message.buffered(), width));
    try canvas.writeRaw(theme.reset);
    if (!v.too_small) {
        try canvas.row("");
        try canvas.writeRaw(theme.margin_pad);
        try canvas.writeRaw(theme.faint);
        try canvas.writeRaw(tui.cell.truncate("This can take a moment on first use.", width));
        try canvas.writeRaw(theme.reset);
    }
    try canvas.finish();
    // Setup diagnostics use ordinary lines after this frame. Start them
    // below the status instead of attaching them to its last sentence.
    try out.writeAll("\n");
}

pub fn renderCompareDevices(list: DeviceList) !bool {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = view();
    try drawDeviceList(list, v, &out, true);
    try tty.write(out.buffered());
    return !v.too_small;
}

pub fn drawDeviceList(
    list: DeviceList,
    v: tui.Viewport,
    out: *std.Io.Writer,
    comptime comparison_mode: bool,
) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    if (v.too_small) return resizeHint(&canvas, v);
    try header(&canvas, v, if (comparison_mode) "compare devices" else "select devices");
    if (comparison_mode) try compareIntro(&canvas, list.candidates, v.content_w);
    const columns = DeviceColumns.fit(v.content_w);
    try deviceHead(&canvas, columns);
    try canvas.rule(v.content_w);

    const chrome = if (comparison_mode) device_chrome_rows + 3 else device_chrome_rows;
    const visible = @min(list.lines.len, if (v.rowsOr(24) > chrome + 1)
        v.rowsOr(24) - chrome
    else
        1);
    const start = windowStart(list.cursor, list.lines.len, visible);
    const end = @min(start + visible, list.lines.len);
    var any_unusable = false;
    for (list.lines[start..end], start..) |line, at| switch (line) {
        .device => |index| {
            const candidate = list.candidates[index];
            if (!candidate.selectable) any_unusable = true;
            try deviceRow(&canvas, candidate, at == list.cursor, isPicked(list.picked, index), columns);
        },
        .group => try groupRow(&canvas, list, at == list.cursor, columns),
    };
    if (list.lines.len == 0) try canvas.rowPrint("{s}{s}No devices found.{s}", .{ theme.margin_pad, theme.faint, theme.reset });
    try canvas.blank();
    var explain_buf: [explanation_bytes_max]u8 = undefined;
    const explanation = explain(list, &explain_buf);
    if (comparison_mode) {
        try compareFooter(&canvas, list.picked.len, explanation, v.content_w);
    } else {
        try deviceFooter(&canvas, any_unusable, explanation, v.content_w);
    }
    try canvas.writeRaw(theme.reset);
    try canvas.finish();
}

fn isPicked(picked: []const usize, index: usize) bool {
    return std.mem.indexOfScalar(usize, picked, index) != null;
}

/// The SSH config group's header: a disclosure mark, where a device has its
/// selection mark, then how many hosts it holds and how they stand.
fn groupRow(canvas: *tui.Canvas, list: DeviceList, on_cursor: bool, columns: DeviceColumns) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}{s} {s}{s} ", .{
        theme.margin_pad,
        if (on_cursor) theme.accent else theme.faint,
        if (on_cursor) "›" else " ",
        if (on_cursor) theme.accent else theme.sub,
        if (list.expanded) "▾" else "▸",
    });
    try lw.writeAll(if (on_cursor) theme.accent else theme.text);
    try deviceCell(&lw, "~/.ssh/config", columns.name);
    var summary_buf: [96]u8 = undefined;
    try lw.writeAll(if (on_cursor) theme.sub else theme.mid);
    const rest = columns.soc + columns.platform + columns.transport + columns.state + columns.probe;
    try deviceCell(&lw, groupSummary(list, &summary_buf), rest);
    try lw.writeAll(theme.reset);
    try canvas.row(lw.buffered());
}

fn groupSummary(list: DeviceList, buf: []u8) []const u8 {
    var ready: usize = 0;
    var checking: usize = 0;
    var queued: usize = 0;
    var picked: usize = 0;
    for (list.candidates, 0..) |candidate, index| {
        if (candidate.source != .ssh_config) continue;
        ready += @intFromBool(std.mem.eql(u8, candidate.transport_state, "ready"));
        checking += @intFromBool(std.mem.eql(u8, candidate.transport_state, device.state_checking));
        queued += @intFromBool(std.mem.eql(u8, candidate.transport_state, device.state_queued));
        picked += @intFromBool(isPicked(list.picked, index));
    }
    // What `buf` cannot hold is left out.
    var w: std.Io.Writer = .fixed(buf);
    w.print("{d} host{s}", .{ list.group_len, if (list.group_len == 1) "" else "s" }) catch {};
    if (ready > 0) w.print(" · {d} ready", .{ready}) catch {};
    if (checking > 0) w.print(" · {d} checking", .{checking}) catch {};
    if (queued > 0) w.print(" · {d} queued", .{queued}) catch {};
    if (picked > 0) w.print(" · {d} selected", .{picked}) catch {};
    return w.buffered();
}

/// Room for the longest explanation with as much of a name as goes in one.
const explanation_bytes_max = 256;
const explained_name_cells = 40;

/// What the line under the cursor needs said, or the picker's own note.
fn explain(list: DeviceList, buf: []u8) ?[]const u8 {
    if (list.note) |note| return note;
    if (list.cursor >= list.lines.len) return null;
    return switch (list.lines[list.cursor]) {
        .group => if (list.expanded)
            "space or ← closes the group"
        else
            std.fmt.bufPrint(buf, "{d} host{s} from ~/.ssh/config — space or → opens the group and asks each what it is", .{
                list.group_len,
                if (list.group_len == 1) "" else "s",
            }) catch null,
        .device => |index| explainDevice(list.candidates[index], buf),
    };
}

/// Why a device row reads as it does, when its state needs words: a login
/// to come, a check in flight, a host the bundle cannot serve. In `buf`, or
/// part of the row itself.
fn explainDevice(candidate: device.Candidate, buf: []u8) ?[]const u8 {
    const state = candidate.transport_state;
    var name_buf: [4 * explained_name_cells]u8 = undefined;
    const name = tty.fitted(&name_buf, candidate.name, explained_name_cells);
    if (std.mem.eql(u8, state, "password"))
        return std.fmt.bufPrint(buf, "{s} asks for a password — you type it once, at ssh's own prompt, after enter", .{name}) catch null;
    if (std.mem.eql(u8, state, "new-host-key"))
        return std.fmt.bufPrint(buf, "{s} is new to this Mac — ssh shows its key fingerprint for you to confirm, after enter", .{name}) catch null;
    if (std.mem.eql(u8, state, device.state_checking))
        return std.fmt.bufPrint(buf, "asking {s} what it is…", .{name}) catch null;
    if (std.mem.eql(u8, state, device.state_queued))
        return std.fmt.bufPrint(buf, "{s} is asked what it is once the hosts before it have answered", .{name}) catch null;
    if (std.mem.eql(u8, state, device.state_unchecked)) return if (candidate.route == .command)
        std.fmt.bufPrint(buf, "{s} is reached through a ProxyCommand — it is asked what it is when you launch it", .{name}) catch null
    else
        std.fmt.bufPrint(buf, "{s} has not answered yet — it is asked when you launch it", .{name}) catch null;
    if (candidate.detail.len > 0 and candidate.address.len > 0)
        return std.fmt.bufPrint(buf, "{s} · {s}", .{ candidate.detail, candidate.address }) catch candidate.detail;
    if (candidate.detail.len > 0) return candidate.detail;
    if (candidate.address.len > 0) return candidate.address;
    return null;
}

fn deviceFooter(canvas: *tui.Canvas, any_unusable: bool, explanation: ?[]const u8, content_w: usize) !void {
    var legend: std.Io.Writer = .fixed(&canvas.scratch);
    try legend.print("{s}{s}", .{ theme.margin_pad, theme.faint });
    try writeKey(&legend, "↑/↓", "move");
    try writeKey(&legend, "space", "toggle");
    try writeKey(&legend, "enter", "launch");
    try writeKey(&legend, "q", "cancel");
    try legend.writeAll(theme.reset);
    const budget = theme.margin + content_w;
    if (explanation == null and !any_unusable) {
        return canvas.writeRaw(tui.cell.truncate(legend.buffered(), budget));
    }
    try canvas.row(tui.cell.truncate(legend.buffered(), budget));
    var note: std.Io.Writer = .fixed(&canvas.scratch);
    if (explanation) |text| {
        var safe: [256]u8 = undefined;
        try note.print("{s}{s}{s}{s}", .{ theme.margin_pad, theme.sub, tui.sanitize.into(&safe, text), theme.reset });
    } else {
        try note.print("{s}{s}dimmed rows cannot be selected — see STATE{s}", .{
            theme.margin_pad,
            theme.faint,
            theme.reset,
        });
    }
    try canvas.writeRaw(tui.cell.truncate(note.buffered(), budget));
}

fn compareIntro(canvas: *tui.Canvas, candidates: []const device.Candidate, width: usize) !void {
    var available: usize = 0;
    for (candidates) |candidate| available += @intFromBool(candidate.selectable);
    const text = if (available < 2)
        "Connect another device for side-by-side view."
    else
        "Choose 2–5 devices for the side-by-side view.";
    try canvas.rowPrint("{s}{s}{s}{s}", .{ theme.margin_pad, theme.sub, tui.cell.truncate(text, width), theme.reset });
}

fn compareFooter(canvas: *tui.Canvas, count: usize, explanation: ?[]const u8, width: usize) !void {
    const budget = theme.margin + width;
    var status: std.Io.Writer = .fixed(&canvas.scratch);
    const hint = if (count < 2) "choose at least 2" else if (count == 5) "maximum reached" else "ready for side-by-side view";
    try status.print("{s}{s}{d}/5 selected · {s}{s}", .{ theme.margin_pad, if (count < 2) theme.sub else theme.green, count, hint, theme.reset });
    try canvas.row(tui.cell.truncate(status.buffered(), budget));
    var legend: std.Io.Writer = .fixed(&canvas.scratch);
    try legend.writeAll(theme.margin_pad);
    try writeKey(&legend, "↑/↓", "move");
    try writeKey(&legend, "space", "toggle");
    try writeKey(&legend, "q/esc", "cancel");
    try legend.writeAll(theme.reset);
    try canvas.row(tui.cell.truncate(legend.buffered(), budget));
    legend = .fixed(&canvas.scratch);
    try legend.writeAll(theme.margin_pad);
    if (count >= 2) {
        try writeKey(&legend, "enter", "open split view");
    } else {
        try legend.print("{s}[enter]open split view · needs 2 devices", .{theme.faint});
    }
    try legend.writeAll(theme.reset);
    const text = explanation orelse return canvas.writeRaw(tui.cell.truncate(legend.buffered(), budget));
    try canvas.row(tui.cell.truncate(legend.buffered(), budget));
    var note: std.Io.Writer = .fixed(&canvas.scratch);
    var safe: [256]u8 = undefined;
    try note.print("{s}{s}{s}{s}", .{ theme.margin_pad, theme.sub, tui.sanitize.into(&safe, text), theme.reset });
    try canvas.writeRaw(tui.cell.truncate(note.buffered(), budget));
}

const DeviceColumns = struct {
    name: usize = 24,
    soc: usize = 18,
    platform: usize = 11,
    transport: usize = 13,
    state: usize = 13,
    probe: usize = 8,

    fn fit(width: usize) DeviceColumns {
        var columns: DeviceColumns = .{};
        if (width < 91) columns.transport = 0;
        if (width < 78) columns.soc = 0;
        if (width < 60) columns.probe = 0;
        if (width < 52) columns.platform = 0;
        if (width < 41) columns.name = width -| 17;
        return columns;
    }
};

fn deviceHead(canvas: *tui.Canvas, columns: DeviceColumns) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}    {s}", .{ theme.margin_pad, theme.label });
    inline for (.{ "name", "soc", "platform", "transport", "state", "probe" }, .{ "DEVICE", "SOC", "PLATFORM", "TRANSPORT", "STATE", "PROBE" }) |field, label| {
        try deviceCell(&lw, label, @field(columns, field));
    }
    try lw.writeAll(theme.reset);
    try canvas.row(lw.buffered());
}

fn deviceCell(lw: *std.Io.Writer, value: []const u8, width: usize) !void {
    if (width == 0) return;
    var safe: [128]u8 = undefined;
    const text = tui.cell.truncate(tui.sanitize.into(&safe, value), width - 1);
    try lw.writeAll(text);
    try tui.padWidth(lw, width - tui.cell.width(text));
}

fn deviceRow(
    canvas: *tui.Canvas,
    candidate: device.Candidate,
    on_cursor: bool,
    picked: bool,
    columns: DeviceColumns,
) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);

    const name_color = if (!candidate.selectable)
        theme.faint
    else if (on_cursor)
        theme.accent
    else
        theme.text;
    const rest_color = if (!candidate.selectable) theme.faint else if (on_cursor) theme.sub else theme.mid;

    try lw.print("{s}{s}{s} {s}{s} ", .{
        theme.margin_pad,
        if (on_cursor) theme.accent else theme.faint,
        if (on_cursor) "›" else " ",
        if (picked) theme.green else theme.faint,
        if (picked) "◉" else "○",
    });
    try lw.writeAll(name_color);
    // A member of the SSH config group sits under its header.
    var name_buf: [160]u8 = undefined;
    const name = if (candidate.source == .ssh_config)
        std.fmt.bufPrint(&name_buf, "  {s}", .{candidate.name}) catch candidate.name
    else
        candidate.name;
    try deviceCell(&lw, name, columns.name);
    try lw.writeAll(rest_color);
    try deviceCell(&lw, candidate.soc, columns.soc);
    try deviceCell(&lw, candidate.platformName(), columns.platform);
    try deviceCell(&lw, candidate.transport, columns.transport);
    try deviceCell(&lw, candidate.transport_state, columns.state);
    try lw.writeAll(theme.faint);
    try deviceCell(&lw, candidate.probe_state.label(), columns.probe);
    try lw.writeAll(theme.reset);
    try canvas.row(lw.buffered());
}

/// Cells given to the parameter name, then to each device column.
const param_label_w: usize = 20;
const param_col_w: usize = 13;
/// Cells before the first column: the gutter and the cursor marker.
const param_lead_w: usize = theme.margin + 2;

/// Device columns that fit, ALL included. Five devices and the label column
/// need 102 cells.
fn paramColumns(devices: usize, content_w: usize) usize {
    const room = (theme.margin + content_w) -| (param_lead_w + param_label_w);
    const fits = room / param_col_w;
    if (fits <= 1) return 1;
    return @min(fits, devices + 1);
}

/// Columns this terminal can show right now, ALL included. A terminal too
/// small for the screen counts them all: none is drawn, and the cursor keeps
/// the column it had for when they are.
pub fn visibleParamColumns(devices: usize) usize {
    const v = view();
    return if (v.too_small) devices + 1 else paramColumns(devices, v.content_w);
}

pub fn renderParams(
    labels: []const []const u8,
    policies: []const run_policy.RunPolicy,
    managed: []const bool,
    field: usize,
    column: usize,
) !bool {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = view();
    try drawParams(labels, policies, managed, field, column, v, &out);
    try tty.write(out.buffered());
    return !v.too_small;
}

/// The run-parameter grid: one row per field, one column per device, and a
/// leading ALL column that writes to every device at once. Where the devices
/// differ on a field, ALL shows `—`.
fn drawParams(
    labels: []const []const u8,
    policies: []const run_policy.RunPolicy,
    /// Whether each device's policy reaches it (`Session.policyManaged`). The
    /// column of one it does not reach is drawn as not in force.
    managed: []const bool,
    field: usize,
    column: usize,
    v: tui.Viewport,
    out: *std.Io.Writer,
) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    if (v.too_small) return resizeHint(&canvas, v);
    try header(&canvas, v, "run params");

    const columns = paramColumns(policies.len, v.content_w);
    const shown_devices = columns - 1;
    const budget = theme.margin + v.content_w;

    var head: std.Io.Writer = .fixed(&canvas.scratch);
    try head.print("{s}  {s}", .{ theme.margin_pad, theme.label });
    try padded(&head, "PARAM", param_label_w);
    try writeColumnHead(&head, "ALL", column == 0);
    for (labels[0..@min(shown_devices, labels.len)], 0..) |label, i| {
        var label_buf: [64]u8 = undefined;
        try writeColumnHead(&head, tui.sanitize.into(&label_buf, label), column == i + 1);
    }
    try head.writeAll(theme.reset);
    try canvas.row(tui.cell.truncate(head.buffered(), budget));
    try canvas.rule(v.content_w);

    for (run_policy.Field.all, 0..) |f, row| {
        try paramRow(&canvas, policies, managed, f, row == field, column, shown_devices, budget);
    }

    try canvas.blank();
    var any_pinned = false;
    for (policies[0..@min(shown_devices, policies.len)]) |policy| {
        if (policy.kernel != .auto) any_pinned = true;
    }
    if (any_pinned) {
        var note: std.Io.Writer = .fixed(&canvas.scratch);
        try note.print("{s}{s}kernel selection: {s}{s}", .{
            theme.margin_pad,
            theme.orange,
            run_policy.reach,
            theme.reset,
        });
        try canvas.row(tui.cell.truncate(note.buffered(), budget));
    }

    var any_unmanaged = false;
    for (managed[0..@min(shown_devices, managed.len)]) |in_force| {
        if (!in_force) any_unmanaged = true;
    }
    if (any_unmanaged) {
        var note: std.Io.Writer = .fixed(&canvas.scratch);
        try note.print("{s}{s}dimmed columns are not in force — those probes run their own startup settings until `m` points them at a model{s}", .{
            theme.margin_pad,
            theme.faint,
            theme.reset,
        });
        try canvas.row(tui.cell.truncate(note.buffered(), budget));
    }
    // As in the race header, devices without a column are counted.
    if (shown_devices < policies.len) {
        var note: std.Io.Writer = .fixed(&canvas.scratch);
        try note.print("{s}{s}{d} of {d} devices shown — widen to edit the rest{s}", .{
            theme.margin_pad,
            theme.orange,
            shown_devices,
            policies.len,
            theme.reset,
        });
        try canvas.row(tui.cell.truncate(note.buffered(), budget));
    }
    var legend: std.Io.Writer = .fixed(&canvas.scratch);
    try legend.writeAll(theme.margin_pad);
    try writeKey(&legend, "↑/↓", "row");
    try writeKey(&legend, "←/→", "adjust");
    try writeKey(&legend, "space", "device");
    const editing = legend.end;
    try writeKey(&legend, "enter", "apply");
    try writeKey(&legend, "q", "cancel");
    // The keys that end the screen go on a row of their own where one row
    // cannot hold them all: cut, it would lose cancel first.
    const all = std.mem.trimEnd(u8, legend.buffered(), " ");
    if (tui.cell.width(all) <= budget) {
        try canvas.writeRaw(all);
    } else {
        try canvas.row(all[0..editing]);
        try canvas.writeRaw(theme.margin_pad);
        try canvas.writeRaw(all[editing..]);
    }
    try canvas.writeRaw(theme.reset);
    try canvas.finish();
}

fn writeColumnHead(lw: *std.Io.Writer, text: []const u8, selected: bool) !void {
    try lw.writeAll(if (selected) theme.accent else theme.label);
    try rightPadded(lw, tui.cell.truncate(text, param_col_w - 1), param_col_w);
    try lw.writeAll(theme.label);
}

fn paramRow(
    canvas: *tui.Canvas,
    policies: []const run_policy.RunPolicy,
    managed: []const bool,
    field: run_policy.Field,
    on_row: bool,
    column: usize,
    shown_devices: usize,
    budget: usize,
) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}{s} ", .{
        theme.margin_pad,
        if (on_row) theme.accent else theme.faint,
        if (on_row) "›" else " ",
    });
    try lw.writeAll(if (on_row) theme.text else theme.mid);
    try padded(&lw, field.label(), param_label_w);

    var value_buf: [24]u8 = undefined;
    // ALL: the shared value, or a dash when the devices disagree.
    const shared: ?u32 = blk: {
        if (policies.len == 0) break :blk null;
        const first = policies[0].get(field);
        for (policies[1..]) |p| {
            if (p.get(field) != first) break :blk null;
        }
        break :blk first;
    };
    const all_text = if (shared) |value| field.cellText(value, &value_buf) else "—";
    try writeCell(&lw, all_text, on_row and column == 0, true);

    for (policies[0..@min(shown_devices, policies.len)], 0..) |policy, i| {
        var cell_buf: [24]u8 = undefined;
        const text = field.cellText(policy.get(field), &cell_buf);
        const in_force = i >= managed.len or managed[i];
        try writeCell(&lw, text, on_row and column == i + 1, in_force);
    }
    try lw.writeAll(theme.reset);
    try canvas.row(tui.cell.truncate(lw.buffered(), budget));
}

fn writeCell(lw: *std.Io.Writer, text: []const u8, selected: bool, in_force: bool) !void {
    // An unmanaged column keeps its value, which takes effect once `m` gives
    // the device a model. Until then it is drawn faint.
    const colour = if (!in_force) theme.faint else if (selected) theme.accent else theme.sub;
    try lw.writeAll(colour);
    try rightPadded(lw, text, param_col_w);
}

/// `text` right-aligned in `cells`.
fn rightPadded(lw: *std.Io.Writer, text: []const u8, cells: usize) !void {
    const w = tui.cell.width(text);
    if (w + 1 < cells) try tui.padWidth(lw, cells - w - 1);
    try lw.writeAll(text);
    try tui.padWidth(lw, 1);
}

const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// Rows of the sync screen: the title, what is synced, the phase, its progress
/// and the note, with a blank between each.
const sync_rows: usize = 9;

/// Not `resizeHint` where there is little room: no key is read, and what goes
/// on here is said nowhere else. A terminal short of `sync_rows` gets the three
/// rows in the middle, and one of a row or two the phase alone.
fn drawSync(status: model_sync.Status, v: tui.Viewport, out: *std.Io.Writer) !void {
    var canvas = tui.Canvas.init(out, theme.margin, theme.canvas_style);
    try canvas.home();
    const rows = v.rowsOr(24);
    const whole = rows >= sync_rows;
    const content_w = theme.rowWidth(v);
    const budget = theme.margin + content_w;
    if (whole) try header(&canvas, v, "syncing model");

    var name: std.Io.Writer = .fixed(&canvas.scratch);
    try name.print("{s}{s}{s}", .{ theme.margin_pad, theme.text, theme.bold });
    var text_buf: [512]u8 = undefined;
    try name.writeAll(tty.fitted(&text_buf, status.model, content_w));
    try name.writeAll(theme.reset);
    if (status.device.len > 0) {
        try name.print(" {s}→ {s}", .{ theme.sep, theme.sub });
        try name.writeAll(tty.fitted(&text_buf, status.device, content_w));
        try name.writeAll(theme.reset);
    }
    if (rows >= 3) try canvas.row(tui.cell.truncate(name.buffered(), budget));
    if (whole) try canvas.blank();

    var phase: std.Io.Writer = .fixed(&canvas.scratch);
    try phase.print("{s}{s}{s} {s}{s}", .{
        theme.margin_pad,
        theme.accent,
        spinner[status.tick % spinner.len],
        theme.mid,
        status.phase.label(),
    });
    try phase.writeAll(theme.reset);
    if (rows < 3) {
        try canvas.writeRaw(tui.cell.truncate(phase.buffered(), budget));
        return canvas.finish();
    }
    try canvas.row(tui.cell.truncate(phase.buffered(), budget));
    if (whole) try canvas.blank();

    var bar: std.Io.Writer = .fixed(&canvas.scratch);
    try bar.writeAll(theme.margin_pad);
    if (status.percent()) |pct| {
        try tui.meter.write(&bar, pct, theme.heat_ramp.at(0), theme.meter_track);
        try bar.print("  {s}{d: >3}%{s}  {s}{Bi:.2} / {Bi:.2}{s}", .{
            theme.text,
            pct,
            theme.reset,
            theme.faint,
            status.done_bytes,
            status.total_bytes,
            theme.reset,
        });
    } else if (status.total_bytes > 0) {
        // The size is known but not the progress: a device says nothing of a
        // hash until it is done.
        try bar.print("{s}{Bi:.2}{s}", .{ theme.faint, status.total_bytes, theme.reset });
    }
    if (!whole) {
        try canvas.writeRaw(tui.cell.truncate(bar.buffered(), budget));
        return canvas.finish();
    }
    try canvas.row(tui.cell.truncate(bar.buffered(), budget));
    try canvas.blank();

    // No keys are listed: syncing blocks, and nothing reads the keyboard.
    var note: std.Io.Writer = .fixed(&canvas.scratch);
    try note.print("{s}{s}the dashboard comes back when this finishes{s}", .{
        theme.margin_pad,
        theme.faint,
        theme.reset,
    });
    try canvas.writeRaw(tui.cell.truncate(note.buffered(), budget));
    try canvas.finish();
}

fn header(canvas: *tui.Canvas, v: tui.Viewport, title: []const u8) !void {
    var lw: std.Io.Writer = .fixed(&canvas.scratch);
    try lw.print("{s}{s}", .{ theme.margin_pad, theme.bold });
    try title_bar.writeWordmark(&lw);
    try lw.print("{s} {s}·{s} {s}", .{ theme.reset, theme.sep, theme.sub, title });
    try lw.writeAll(theme.reset);
    try canvas.row(tui.cell.truncate(lw.buffered(), theme.margin + theme.rowWidth(v)));
    try canvas.blank();
}

fn writeKey(lw: anytype, key: []const u8, action: []const u8) !void {
    try lw.print("{s}[{s}{s}{s}]{s}{s}  ", .{
        theme.faint,
        theme.accent,
        key,
        theme.faint,
        theme.faint,
        action,
    });
}

/// Writes `text` padded to `cells`. A longer one pushes the rest of the row: a
/// model name cut short reads as another model's.
fn padded(lw: *std.Io.Writer, text: []const u8, cells: usize) !void {
    try lw.writeAll(text);
    const w = tui.cell.width(text);
    try tui.padWidth(lw, if (w < cells) cells - w else 1);
}

test "the window scrolls only once the cursor would leave it" {
    try std.testing.expectEqual(@as(usize, 0), windowStart(0, 4, 10));
    try std.testing.expectEqual(@as(usize, 0), windowStart(3, 4, 10));

    // 40 models through a 10-row window.
    try std.testing.expectEqual(@as(usize, 0), windowStart(0, 40, 10));
    try std.testing.expectEqual(@as(usize, 0), windowStart(4, 40, 10));
    try std.testing.expectEqual(@as(usize, 15), windowStart(20, 40, 10));
    // The last entry, to which the cursor wraps.
    try std.testing.expectEqual(@as(usize, 30), windowStart(39, 40, 10));
}

test "a picker frame carries the model, the cursor, and the legend" {
    const models = [_]catalog.Model{
        .{
            .path = "/models/qwen.gguf",
            .name = "Example-0.8B",
            .quant = "Q4_K_M",
            .architecture = "qwen35",
            .parameter_count = 752_393_024,
            .size_bytes = 532_517_120,
            .source = .workspace,
        },
        .{
            .path = "/models/sample.gguf",
            .name = "Sample-8B",
            .quant = "Q4_0",
            .architecture = "qwen3",
            .parameter_count = 8_188_548_096,
            .size_bytes = 1_158_654_496,
            .source = .huggingface,
        },
    };
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(
        .{ .col = 120, .row = 30, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    try drawPicker(&models, 1, 2, v, &out);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "Example-0.8B") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "Q4_K_M") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "hf-cache") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "cancel") != null);
    // The cursor marker sits on the second row, not the first.
    const first = std.mem.indexOf(u8, frame, "Example-0.8B").?;
    const marker = std.mem.indexOf(u8, frame, "›").?;
    try std.testing.expect(marker > first);
}

test "an embedding model is dimmed and explains why it cannot run" {
    const model: catalog.Model = .{
        .path = "/models/bge.gguf",
        .name = "bge-small-en-v1.5-f16",
        .quant = "F16",
        .architecture = "bert",
        .parameter_count = 33_000_000,
        .size_bytes = 67_000_000,
        .source = .huggingface,
    };
    for ([_]u16{ 56, 80, 132 }) |cols| {
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const v = tui.Viewport.fromWinsize(.{ .col = cols, .row = 24, .xpixel = 0, .ypixel = 0 }, theme.limits);
        try drawPicker(&.{model}, 0, 1, v, &out);
        const text = out.buffered();
        try std.testing.expect(std.mem.indexOf(u8, text, theme.disabled ++ "bge-small") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Embedding model") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "[enter]unavailable") != null);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(tui.cell.width(line) <= cols);
    }
}

test "a device frame keeps an unusable device visible with its reason" {
    const candidates = [_]device.Candidate{
        .{
            .platform = .android,
            .id = "TESTANDROID001",
            .name = "Pixel_8",
            .soc = "Tensor G3",
            .transport = "adb-usb",
            .transport_state = "unauthorized",
            .selectable = false,
        },
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(
        .{ .col = 140, .row = 30, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    try drawDeviceList(.{
        .candidates = &candidates,
        .lines = &.{ .{ .device = 0 }, .{ .device = 1 } },
        .cursor = 1,
        .picked = &.{},
    }, v, &out, false);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "Pixel_8") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "unauthorized") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "cannot be selected") != null);
}

extern "c" fn openpty(master: *std.c.fd_t, slave: *std.c.fd_t, name: ?[*]u8, termios: ?*const std.c.termios, size: *const std.posix.winsize) c_int;

/// Reads a terminal's output from its other end, so that writing it never
/// waits, until nothing has the terminal open.
fn drain(master: std.c.fd_t, kept: []u8, len: *usize) void {
    while (len.* < kept.len) {
        const n = std.c.read(master, kept[len.*..].ptr, kept.len - len.*);
        if (n <= 0) return;
        len.* += @intCast(n);
    }
}

test "the startup picker is laid out for the terminal it is drawn on, wherever stdout leads" {
    var candidates: [40]device.Candidate = undefined;
    var lines: [candidates.len]Line = undefined;
    for (&candidates, &lines, 0..) |*candidate, *line, index| {
        candidate.* = .{ .platform = .linux, .id = "example-pi", .name = "example-pi", .transport = "ssh" };
        line.* = .{ .device = index };
    }
    const Stderr = @import("../stand_in.zig").Stderr;
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    var master: std.c.fd_t = undefined;
    var slave: std.c.fd_t = undefined;
    if (openpty(&master, &slave, null, null, &.{ .col = 70, .row = 31, .xpixel = 0, .ypixel = 0 }) != 0) return error.NoTerminal;
    defer _ = std.c.close(master);
    const redirected = std.c.dup2(slave, std.posix.STDERR_FILENO);
    _ = std.c.close(slave);
    var buf: [frame_buf_size]u8 = undefined;
    var len: usize = 0;
    const reader = std.Thread.spawn(.{}, drain, .{ master, &buf, &len }) catch |err| {
        _ = try stderr.take();
        return err;
    };
    const drawn = renderDevices(.{ .candidates = &candidates, .lines = &lines, .cursor = 0, .picked = &.{} });
    // The terminal's last descriptor, which ends the reader.
    _ = try stderr.take();
    reader.join();
    try std.testing.expect(redirected >= 0);
    try std.testing.expect(try drawn);

    var widest: usize = 0;
    var count: usize = 0;
    var rows = std.mem.splitScalar(u8, buf[0..len], '\n');
    while (rows.next()) |row| : (count += 1) widest = @max(widest, tui.cell.width(std.mem.trimEnd(u8, row, "\r")));
    // The rule spans the content, and the list what the other rows leave.
    try std.testing.expectEqual(@as(usize, theme.margin + 65), widest);
    try std.testing.expectEqual(@as(usize, 30), count);
}

test "hosts waiting their turn are counted apart from those being asked, and say why" {
    const states = [_][]const u8{ "ready", device.state_checking, device.state_queued, device.state_queued, device.state_unchecked };
    var candidates: [states.len]device.Candidate = undefined;
    for (&candidates, states) |*candidate, state| candidate.* = .{
        .platform = .linux,
        .id = "ssh:example-pi",
        .name = "example-pi",
        .transport = "ssh",
        .transport_state = state,
        .source = .ssh_config,
        .address = "bench@192.0.2.10:22",
    };
    const list: DeviceList = .{ .candidates = &candidates, .lines = &.{}, .cursor = 0, .picked = &.{2}, .expanded = true, .group_len = candidates.len };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("5 hosts · 1 ready · 1 checking · 2 queued · 1 selected", groupSummary(list, &buf));
    try std.testing.expectEqualStrings("asking example-pi what it is…", explainDevice(candidates[1], &buf).?);
    try std.testing.expectEqualStrings("example-pi is asked what it is once the hosts before it have answered", explainDevice(candidates[2], &buf).?);
    // Nobody has asked it what it runs yet, so the row does not claim to know.
    try std.testing.expectEqualStrings("", candidates[2].platformName());
}

test "a row's explanation keeps its words whatever the length of the name" {
    const states = [_][]const u8{ "password", "new-host-key", device.state_checking, device.state_queued, device.state_unchecked };
    const words = [_][]const u8{ " asks for a password", " is new to this Mac", " what it is…", " is asked what it is once", " has not answered yet" };
    // Of one byte to the cell, then of four, which is the most a name takes up.
    for ([_][]const u8{ "h" ** 255, "\u{1d5c1}" ** 100, "e\u{301}" ** 200, "\x1b" ** 255 }) |name| {
        for (states, words) |state, expected| {
            errdefer std.debug.print("{s}\n", .{state});
            var buf: [explanation_bytes_max]u8 = undefined;
            const text = explainDevice(.{ .platform = .linux, .id = "ssh:h", .name = name, .transport = "ssh", .transport_state = state }, &buf).?;
            try std.testing.expect(std.mem.indexOf(u8, text, expected) != null);
            try std.testing.expect(std.unicode.utf8ValidateSlice(text));
        }
        var buf: [explanation_bytes_max]u8 = undefined;
        const text = explainDevice(.{ .platform = .linux, .id = "ssh:h", .name = name, .transport = "ssh", .transport_state = device.state_unchecked, .route = .command }, &buf).?;
        try std.testing.expect(std.mem.endsWith(u8, text, " is reached through a ProxyCommand — it is asked what it is when you launch it"));
    }
}

test "comparison preparation clears the menu and starts diagnostics on a new line" {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(.{ .col = 56, .row = 20, .xpixel = 0, .ypixel = 0 }, theme.limits);
    try drawComparePreparing("Pixel\x1b[2J\nphone", v, &out);
    const frame = out.buffered();
    try std.testing.expect(std.mem.startsWith(u8, frame, "\x1b[H"));
    try std.testing.expect(std.mem.indexOf(u8, frame, "compare devices") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "Preparing Pixel?[2J?phone…") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "This can take a moment on first use.") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.endsWith(u8, frame, "\x1b[K\x1b[J\n"));
    var rows = std.mem.splitScalar(u8, frame, '\n');
    while (rows.next()) |row| try std.testing.expect(tui.cell.width(row) < v.cols);
}

test "comparison picker frame explains device selection and split view" {
    const candidates = [_]device.Candidate{
        .{ .platform = .android, .id = "pixel", .name = "Pixel", .transport = "adb-usb" },
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(.{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 }, theme.limits);
    try drawDeviceList(.{
        .candidates = &candidates,
        .lines = &.{ .{ .device = 0 }, .{ .device = 1 } },
        .cursor = 1,
        .picked = &.{ 0, 1 },
    }, v, &out, true);
    const frame = out.buffered();
    for ([_][]const u8{ "compare devices", "Choose 2–5 devices", "side-by-side view", "2/5 selected", "space", "toggle", "open split view", "q/esc" }) |text| {
        try std.testing.expect(std.mem.indexOf(u8, frame, text) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, frame, theme.accent ++ "enter") != null);
}

test "comparison picker frame explains one-device and unavailable states" {
    const candidates = [_]device.Candidate{
        .{ .platform = .android, .id = "locked", .name = "Pixel", .transport = "adb-usb", .transport_state = "unauthorized", .selectable = false },
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
    };
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(.{ .col = 56, .row = 20, .xpixel = 0, .ypixel = 0 }, theme.limits);
    try drawDeviceList(.{
        .candidates = &candidates,
        .lines = &.{ .{ .device = 0 }, .{ .device = 1 } },
        .cursor = 0,
        .picked = &.{1},
    }, v, &out, true);
    for ([_][]const u8{ "Connect another device", "Pixel", "unauthorized", "1/5 selected", "choose at least 2", "needs 2 devices" }) |text| {
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), text) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), theme.accent ++ "enter") == null);
    out = .fixed(&buf);
    try drawDeviceList(.{ .candidates = candidates[1..], .lines = &.{.{ .device = 0 }}, .cursor = 0, .picked = &.{0} }, v, &out, true);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Connect another device") != null);
    out = .fixed(&buf);
    try drawDeviceList(.{ .candidates = &.{}, .lines = &.{}, .cursor = 0, .picked = &.{} }, v, &out, true);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "No devices found.") != null);
}

test "comparison picker frame scrolls without wrapping narrow or short terminals" {
    const candidates = [_]device.Candidate{.{
        .platform = .android,
        .id = "pixel",
        .name = "Pixel\x1b[2J very long device name that does not fit one row",
        .soc = "An unusually long processor name",
        .transport = "adb-usb",
        .transport_state = "unauthorized",
        .selectable = false,
    }} ** 30;
    var lines: [candidates.len]Line = undefined;
    for (&lines, 0..) |*line, index| line.* = .{ .device = index };
    for ([_][2]u16{ .{ 1, 1 }, .{ 30, 5 }, .{ 56, 20 }, .{ 86, 20 }, .{ 140, 30 } }) |size| {
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const v = tui.Viewport.fromWinsize(.{ .col = size[0], .row = size[1], .xpixel = 0, .ypixel = 0 }, theme.limits);
        try drawDeviceList(.{ .candidates = &candidates, .lines = &lines, .cursor = 29, .picked = &.{} }, v, &out, true);
        var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            try std.testing.expect(tui.cell.width(row) < size[0]);
            count += 1;
        }
        try std.testing.expect(count <= size[1]);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "\x1b[2J") == null);
        if (!v.too_small) try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "›") != null);
    }
}

test "a terminal too small for its choices names the size they need and the key it takes" {
    const model: catalog.Model = .{ .path = "/models/sample.gguf", .name = "Sample-8B", .quant = "Q4_0", .architecture = "qwen3", .parameter_count = 1, .size_bytes = 1, .source = .workspace };
    const labels = [_][]const u8{"example-pi"} ** 5;
    const policies = [_]run_policy.RunPolicy{.{}} ** 5;
    const managed = [_]bool{true} ** 5;
    const list: DeviceList = .{ .candidates = &.{}, .lines = &.{}, .cursor = 0, .picked = &.{} };
    for ([_][2]u16{ .{ 120, 15 }, .{ 50, 24 }, .{ 100, 18 }, .{ 55, 20 }, .{ 56, 19 }, .{ 20, 3 }, .{ 1, 1 } }) |size| {
        const v = tui.Viewport.fromWinsize(.{ .col = size[0], .row = size[1], .xpixel = 0, .ypixel = 0 }, theme.limits);
        for (0..4) |screen| {
            errdefer std.debug.print("screen {d} at {d}x{d}\n", .{ screen, size[0], size[1] });
            var buf: [frame_buf_size]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            switch (screen) {
                0 => try drawPicker(&.{model}, 0, 1, v, &out),
                1 => try drawParams(&labels, &policies, &managed, 0, 0, v, &out),
                2 => try drawDeviceList(list, v, &out, false),
                else => try drawDeviceList(list, v, &out, true),
            }
            const hint = tui.cell.truncate("q cancel · resize to at least 56 × 20", size[0] - 1);
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), hint) != null);
            // One row, for the shortest of terminals.
            try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '\n') == null);
            try std.testing.expect(tui.cell.width(out.buffered()) < size[0]);
        }
    }
}

test "every screen fits every terminal" {
    // Wider than the widest screen, in glyphs of one cell and of two.
    const long = "モデル-example-with-a-name-" ** 8;
    // More than the shortest terminal lists, and fewer than the tallest.
    var models: [20]catalog.Model = undefined;
    for (&models, 0..) |*model, index| model.* = .{
        .path = "/models/sample.gguf",
        .name = if (index % 2 == 0) long else "Sample-8B",
        .quant = "Q4_K_M",
        // Every third cannot run, and says why.
        .architecture = if (index % 3 == 0) "bert" else long[0..60],
        .parameter_count = 8_188_548_096,
        .size_bytes = std.math.maxInt(u64),
        .source = .huggingface,
    };
    const labels = [_][]const u8{ "one", long, "三号机", "four", "five" };
    const policies = [_]run_policy.RunPolicy{ .{ .kernel = .scalar, .n_prompt = 4096 }, .{}, .{ .threads = 64 }, .{}, .{} };
    const managed = [_]bool{ true, false, true, true, true };
    var candidates: [20]device.Candidate = undefined;
    var lines: [candidates.len + 1]Line = undefined;
    lines[0] = .group;
    for (&candidates, lines[1..], 0..) |*candidate, *line, index| {
        candidate.* = .{ .platform = .linux, .id = "ssh:h", .name = long, .soc = long, .transport = "ssh", .transport_state = "password", .source = .ssh_config, .address = long, .selectable = index % 2 == 0 };
        line.* = .{ .device = index };
    }

    for (test_viewport.widths) |cols| for (test_viewport.heights) |rows| {
        const v = test_viewport.viewport(cols, rows);
        var buf: [frame_buf_size]u8 = undefined;
        for ([_]usize{ 0, models.len - 1 }) |cursor| {
            var out: std.Io.Writer = .fixed(&buf);
            try drawPicker(&models, cursor, visibleRowsOf(v, models.len), v, &out);
            try test_viewport.expectFits(out.buffered(), v, "the model list");
        }
        for (0..paramColumns(policies.len, v.content_w)) |column| {
            var out: std.Io.Writer = .fixed(&buf);
            try drawParams(&labels, &policies, &managed, 3, column, v, &out);
            try test_viewport.expectFits(out.buffered(), v, "the run parameters");
        }
        // On the group's header, on a host that says why it reads as it does,
        // and under the picker's own note.
        for ([_]usize{ 0, lines.len - 1, 1 }, [_]?[]const u8{ null, null, long }) |cursor, note| inline for (.{ false, true }) |comparing| {
            var out: std.Io.Writer = .fixed(&buf);
            try drawDeviceList(.{
                .candidates = &candidates,
                .lines = &lines,
                .cursor = cursor,
                .picked = &.{ 0, 2 },
                .expanded = true,
                .group_len = candidates.len,
                .note = note,
            }, v, &out, comparing);
            try test_viewport.expectFits(out.buffered(), v, "the device list");
        };
        // No size, a size with no progress, and the most there is of both.
        for ([_][2]u64{ .{ 0, 0 }, .{ 0, 1 }, .{ std.math.maxInt(u64) - 1, std.math.maxInt(u64) } }) |bytes| {
            var out: std.Io.Writer = .fixed(&buf);
            try drawSync(.{ .phase = .pointing, .model = long, .device = long, .done_bytes = bytes[0], .total_bytes = bytes[1] }, v, &out);
            try test_viewport.expectFits(out.buffered(), v, "the sync screen");
        }
        var out: std.Io.Writer = .fixed(&buf);
        try drawCompareSearching(v, &out);
        try test_viewport.expectFits(out.buffered(), v, "the search for devices");
        out = .fixed(&buf);
        try drawComparePreparing(long, v, &out);
        // It leaves the cursor on the row below, for what ssh says next.
        try test_viewport.expectFits(std.mem.trimEnd(u8, out.buffered(), "\n"), v, "the wait for a comparison");
    };
}

test "the params grid never draws more columns than fit" {
    try std.testing.expectEqual(@as(usize, 6), paramColumns(5, 200));
    try std.testing.expect(paramColumns(5, 86) < 6);
    // ALL is there even when nothing else fits.
    try std.testing.expectEqual(@as(usize, 1), paramColumns(5, 10));
    // Never more columns than there are devices to fill them.
    try std.testing.expectEqual(@as(usize, 2), paramColumns(1, 200));
}

test "a params frame shows every key and note inside its viewport, however narrow" {
    const labels = [_][]const u8{ "one", "two", "three", "four", "a phone with a long name" };
    // The notes there can be, each on its own and all at once.
    const plain = [_]run_policy.RunPolicy{.{}} ** 5;
    const pinned = [_]run_policy.RunPolicy{.{ .kernel = .sdot }} ** 5;
    for ([_]u16{ 56, 57, 60, 64, 65, 66, 67, 68, 80, 86, 102, 107, 200 }) |cols| {
        for ([_][]const run_policy.RunPolicy{ plain[0..1], &plain, &pinned }) |policies| {
            errdefer std.debug.print("{d} columns, {d} devices\n", .{ cols, policies.len });
            const managed = [_]bool{policies.ptr != &pinned} ** 5;
            var buf: [frame_buf_size]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            const v = tui.Viewport.fromWinsize(.{ .col = cols, .row = 20, .xpixel = 0, .ypixel = 0 }, theme.limits);
            try drawParams(labels[0..policies.len], policies, managed[0..policies.len], 0, 0, v, &out);

            const budget = theme.margin + v.content_w;
            var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
            var count: usize = 0;
            while (rows.next()) |row| : (count += 1) try std.testing.expect(tui.cell.width(row) <= budget);
            try std.testing.expect(count <= 20);
            inline for (.{ "row", "adjust", "device", "apply", "cancel" }) |action| {
                try std.testing.expect(std.mem.indexOf(u8, out.buffered(), theme.faint ++ action) != null);
            }
            const shown = paramColumns(policies.len, v.content_w) - 1;
            var note_buf: [64]u8 = undefined;
            const note = try std.fmt.bufPrint(&note_buf, "{d} of {d} devices shown — widen to edit the rest", .{ shown, policies.len });
            try std.testing.expectEqual(shown < policies.len, std.mem.indexOf(u8, out.buffered(), note) != null);
        }
    }
}

test "the kernel row renders as a name, not a tag number" {
    const labels = [_][]const u8{"PHONE01"};
    const policies = [_]run_policy.RunPolicy{
        .{ .threads = 8, .n_prompt = 32, .n_generate = 64, .kernel = .sdot },
    };
    const managed = [_]bool{true};
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(
        .{ .col = 120, .row = 30, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    try drawParams(&labels, &policies, &managed, 3, 0, v, &out);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "gemv kernel") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "sdot") != null);
    // A selection must carry the supplied-engine scope warning.
    try std.testing.expect(std.mem.indexOf(u8, frame, "Scope depends on the supplied engine") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "threads") != null);
}

test "a sync frame names the phase, the model, and the device" {
    var buf: [frame_buf_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const v = tui.Viewport.fromWinsize(
        .{ .col = 120, .row = 30, .xpixel = 0, .ypixel = 0 },
        theme.limits,
    );
    try drawSync(.{
        .phase = .uploading,
        .model = "Example-0.8B",
        .device = "PHONE01",
        .done_bytes = 266_258_560,
        .total_bytes = 532_517_120,
    }, v, &out);

    const frame = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "uploading to the device") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "Example-0.8B") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "PHONE01") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "50%") != null);
}

test "a sync says what it is doing on a terminal of any size, and scrolls none" {
    for ([_][2]u16{ .{ 120, 9 }, .{ 120, 8 }, .{ 40, 24 }, .{ 30, 4 }, .{ 56, 3 }, .{ 56, 2 }, .{ 30, 1 } }) |size| {
        errdefer std.debug.print("{d}x{d}\n", .{ size[0], size[1] });
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const v = tui.Viewport.fromWinsize(.{ .col = size[0], .row = size[1], .xpixel = 0, .ypixel = 0 }, theme.limits);
        try drawSync(.{ .phase = .uploading, .model = "Sample-8B", .device = "PHONE01", .done_bytes = 3 << 40, .total_bytes = 4 << 40 }, v, &out);
        try std.testing.expect(std.mem.count(u8, out.buffered(), "\n") < size[1]);
        var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
        while (rows.next()) |row| try std.testing.expect(tui.cell.width(row) < size[0]);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "uploading to the device") != null);
        for ([_][]const u8{ "Sample-8B", "PHONE01", " 75%" }) |text| {
            try std.testing.expectEqual(size[1] >= 3, std.mem.indexOf(u8, out.buffered(), text) != null);
        }
    }
}

test "a sync frame's names are cut to its row, and shown on a terminal of any size" {
    for ([_][2]u16{ .{ 86, 24 }, .{ 56, 20 }, .{ 400, 19 }, .{ 40, 24 }, .{ 0, 0 } }) |size| {
        var buf: [frame_buf_size]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const v = tui.Viewport.fromWinsize(.{ .col = size[0], .row = size[1], .xpixel = 0, .ypixel = 0 }, theme.limits);
        try drawSync(.{ .phase = .uploading, .model = "example-model", .device = "h\x1b[31m" }, v, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "example-model") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "h?[31m") != null);

        out = .fixed(&buf);
        try drawSync(.{ .phase = .uploading, .model = "m" ** 255, .device = "h" ** 1000 }, v, &out);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "mmmm") != null);
        const cols = if (size[0] == 0) theme.limits.min_cols else size[0];
        var lines = std.mem.splitScalar(u8, out.buffered(), '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "mmmm") == null) continue;
            try std.testing.expect(tui.cell.width(line) < cols);
        }
    }
}
