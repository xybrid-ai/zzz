//! The bench's one way out to the terminal.
//!
//! - A command's output, on stdout, is exact: `output` and `write` change
//!   nothing in it, and a write that fails ends the command with a failure. A
//!   pipe whose reader has gone is no exception: the reader got less than was
//!   asked for, and stderr says so.
//! - Diagnostics, on stderr, are `diag`: one message at a time, with nothing in
//!   it a terminal would act on. One that cannot be written is dropped, unless
//!   it is what the command was asked for: that is `report`, which fails. What
//!   a screen would hide is said once the screen is gone.
//! - Screens are escape sequences, so `write` and `writeErr` pass them on as
//!   they are. Whoever draws one filters the text it did not write.
//! - A screen has the terminal from `enterScreen` until `leaveScreen`: raw mode
//!   and the alternate screen are entered and left nowhere else. A signal that
//!   ends the bench and a panic leave it too.
//!
//! No other application file writes to either stream, but for the processes
//! that are not the bench talking to its user: ssh's askpass program
//! (`ssh_askpass`), the login's first step (`ssh_login.terminalTrampoline`)
//! and the SSH check's worker, whose stdout is a protocol
//! (`ssh_check_worker`).
//!
//! `tuiz` renders into a writer it is given and never writes to the terminal.
//! What does here is `net_compat`'s `write`, which retries on EINTR and which
//! `std.posix` no longer has in Zig 0.16.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net_compat");
const tui = @import("tuiz");

const HeldMessages = @import("held_messages.zig").HeldMessages;

/// Has to come before anything else is opened. A shell's `1>&-` starts the bench
/// without a stdout, and the next file or connection would get its number: a
/// probe would be sent the results. stdin and stderr are no different.
///
/// What fills the place has nothing to read and takes no output, so a command
/// that cannot print fails as on a full disk. Programs the bench starts get it
/// too, as they would get the stream.
pub fn openMissing() error{NotOpened}!void {
    for ([_]std.posix.fd_t{ std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO, std.posix.STDERR_FILENO }) |fd| {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) continue;
        // The lowest number that is free. Those before it are open.
        if (std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }) != fd) return error.NotOpened;
    }
}

/// Write every byte to stdout, tolerating short writes.
pub fn write(bytes: []const u8) error{OutputNotWritable}!void {
    try draw(.stdout, bytes);
}

/// The same, to stderr. The device picker at startup draws here, so that
/// `zzzbench | tee` works.
pub fn writeErr(bytes: []const u8) error{OutputNotWritable}!void {
    try draw(.stderr, bytes);
}

/// The error is one that no connection has, so whoever draws beside one can
/// tell what was lost.
fn draw(on: Stream, bytes: []const u8) error{OutputNotWritable}!void {
    lockTerminal();
    defer unlockTerminal();
    writeFd(on.fd(), bytes) catch return error.OutputNotWritable;
}

/// The size of the terminal `writeErr` reaches, or null when that is none.
/// What `write` reaches may be another: `tui.terminal.size` asks there.
pub fn sizeErr() ?std.posix.winsize {
    var size: std.posix.winsize = undefined;
    if (std.c.ioctl(std.posix.STDERR_FILENO, std.c.T.IOCGWINSZ, &size) != 0) return null;
    return size;
}

/// Where a screen is drawn: the dashboard and the live comparison on stdout, the
/// device picker at startup on stderr.
pub const Stream = enum {
    stdout,
    stderr,

    fn fd(self: Stream) std.posix.fd_t {
        return switch (self) {
            .stdout => std.posix.STDOUT_FILENO,
            .stderr => std.posix.STDERR_FILENO,
        };
    }

    fn entering(self: Stream) []const u8 {
        return switch (self) {
            .stdout => tui.terminal.enter_alt_screen,
            // Not the pair for stdout, whose end turns bracketed paste on: a
            // login may come next, and would get a pasted password in brackets.
            .stderr => "\x1b[?1049h\x1b[?25l",
        };
    }

    /// Plain text first: a signal may have cut a frame short in a colour.
    fn leaving(self: Stream) []const u8 {
        return switch (self) {
            .stdout => "\x1b[0m" ++ tui.terminal.leave_alt_screen,
            .stderr => "\x1b[0m\x1b[?25h\x1b[?1049l",
        };
    }
};

/// What it takes to give the terminal back.
const Screen = struct {
    on: Stream,
    /// The mode stdin was found in; null when it is no terminal.
    mode: ?std.posix.termios,
    /// The one that draws. Signals are handled on it, so that nothing is left
    /// that would go on with a frame.
    thread: std.c.pthread_t,
    /// A child has the bench's handlers until it executes its program, but not
    /// its screen.
    process: std.c.pid_t,
    /// What `ending_signals` did before.
    actions: [ending_signals.len]std.posix.Sigaction,
};

/// The process has one terminal, and so one screen at a time. The thread that
/// draws writes it, before it sets `screen_up`; a handler or a panic on any
/// thread may read it after.
var screen: Screen = undefined;

/// Whether the terminal is a screen's: set before it is changed, and cleared once
/// it is as it was. A signal in the middle of leaving repeats what is done, which
/// changes nothing.
var screen_up: std.atomic.Value(bool) = .init(false);

/// Taken by the thread that draws for as long as it writes to the terminal or
/// changes it, and for good by a panic on another. A handler does without: the
/// thread it runs on is the one that may have it.
var terminal_taken: std.atomic.Value(bool) = .init(false);

fn lockTerminal() void {
    while (terminal_taken.swap(true, .acquire)) waitBriefly();
}

fn unlockTerminal() void {
    terminal_taken.store(false, .release);
}

fn waitBriefly() void {
    _ = std.c.poll(&.{}, 0, 1);
}

/// Give the terminal to a screen on `on`, from the thread that will draw it.
/// Whether stdin is a terminal too, and so has keys to read: without one the
/// screen is drawn all the same. An error leaves the terminal as it was; after
/// any other return the caller owes a `leaveScreen`.
pub fn enterScreen(on: Stream) error{OutputNotWritable}!bool {
    holdMessages(on);
    errdefer leaveScreen();
    const stdin = std.posix.STDIN_FILENO;
    const keys = keys: {
        lockTerminal();
        defer unlockTerminal();
        screen = .{
            .on = on,
            // `RawTty` has a copy as well, but only once the mode has changed.
            .mode = if (std.c.isatty(stdin) == 0) null else std.posix.tcgetattr(stdin) catch null,
            .thread = std.c.pthread_self(),
            .process = std.c.getpid(),
            .actions = undefined,
        };
        for (ending_signals, &screen.actions) |signal, *action| std.posix.sigaction(signal, null, action);
        screen_up.store(true, .release);
        catchSignals();
        const keys = tui.RawTty.enable().enabled;
        writeFd(on.fd(), on.entering()) catch return error.OutputNotWritable;
        break :keys keys;
    };
    if (keys) tui.terminal.drainStdin();
    return keys;
}

/// Give the terminal back as it was found, and then say what was held back for
/// the screen. Does nothing when that has been done.
pub fn leaveScreen() void {
    {
        lockTerminal();
        defer unlockTerminal();
        giveBack(null);
    }
    releaseMessages();
}

/// `leaveScreen` for somebody who has to ask on the terminal while a screen has
/// it. Returns what `takeBackTerminal` needs, or null when there is no screen.
pub fn lendTerminal() ?Stream {
    if (!screen_up.load(.acquire)) return null;
    leaveScreen();
    return screen.on;
}

/// The screen's terminal again, empty. A write that fails here fails again in
/// the next frame, which reports it.
pub fn takeBackTerminal(on: Stream) void {
    _ = enterScreen(on) catch return;
    draw(on, tui.terminal.home_and_clear_below) catch {};
}

/// The first thing a panic does, whichever thread it is on. The thread that
/// draws finishes what it is writing and then waits for the end of the process,
/// so no frame is drawn over the message. That is written after this, and ends
/// only with a stderr that takes no more of it.
pub fn leaveScreenInPanic() void {
    if (!screen_up.load(.acquire)) return;
    if (std.c.pthread_self() != screen.thread) {
        var waited_ms: usize = 0;
        while (terminal_taken.swap(true, .acquire) and waited_ms < 250) : (waited_ms += 1) waitBriefly();
    }
    giveBack(.ABRT);
}

/// `ending` is the signal the process is ending by, `.ABRT` for a panic, or null
/// when it only leaves the screen. Only system calls, for a handler. Called on
/// the thread that draws, or with `terminal_taken`.
///
/// The mode comes first, since that waits for nothing. A write waits for as long
/// as the terminal takes no output, as while its user holds it. A process that is
/// ending has a limit for that. One that goes on needs none: Ctrl-C is a signal
/// again by then, and ends it.
fn giveBack(ending: ?std.posix.SIG) void {
    if (screen_up.load(.acquire)) {
        if (screen.mode) |*mode| {
            // What was typed at the screen is not for the shell. `.FLUSH` drops
            // it too, but waits for the terminal to take all that was written.
            _ = tcflush(std.posix.STDIN_FILENO, tciflush);
            _ = std.c.tcsetattr(std.posix.STDIN_FILENO, .NOW, mode);
        }
        if (ending) |signal| limitEnding(signal);
        // What a panic says on a stderr that leads elsewhere does not wait for a
        // terminal that has stalled.
        const skipped = ending == .ABRT and !hidesStderr(screen.on) and !takesOutput(screen.on.fd(), std.time.ms_per_s);
        // With the terminal gone there is no screen to leave.
        if (!skipped) writeFd(screen.on.fd(), screen.on.leaving()) catch {};
        screen_up.store(false, .release);
    }
    releaseSignals();
}

/// Whether `fd` takes output within `wait_ms`. Never waits longer: a signal, as
/// for a new size, cuts one of the short waits this is made of.
fn takesOutput(fd: std.posix.fd_t, wait_ms: u16) bool {
    const step_ms = 10;
    var room = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
    for (0..wait_ms / step_ms) |_| if (std.c.poll(&room, room.len, step_ms) > 0) return true;
    return std.c.poll(&room, room.len, 0) > 0;
}

/// What the process ends by, for `endStalled`.
var ending_by: std.posix.SIG = undefined;

/// How often in a row what a panic writes to has taken nothing.
var stalls: u8 = 0;

/// From here the process ends by `signal` within a second, whatever it waits for
/// and whatever other signals come. One that panics has longer, until what it
/// writes to has taken nothing twice in a row, a second apart. A write has no
/// limit of its own, and `O_NONBLOCK` would hold for every program that has the
/// terminal open.
fn limitEnding(signal: std.posix.SIG) void {
    ending_by = signal;
    stalls = 0;
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = endStalled }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
    std.posix.sigaction(.ALRM, &action, null);
    unblock(.ALRM);
    _ = std.c.alarm(1);
}

fn endStalled(_: std.posix.SIG) callconv(.c) void {
    if (ending_by == .ABRT) {
        const fd = if (screen_up.load(.acquire)) screen.on.fd() else std.posix.STDERR_FILENO;
        stalls = if (takesOutput(fd, 0)) 0 else stalls + 1;
        if (stalls < 2) {
            _ = std.c.alarm(1);
            return;
        }
    }
    // `endBySignal`, which may be what waits, has it blocked.
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(ending_by, &default, null);
    unblock(ending_by);
    _ = std.c.raise(ending_by);
}

fn unblock(signal: std.posix.SIG) void {
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, signal);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &mask, null);
}

extern "c" fn tcflush(fd: std.c.fd_t, queue: c_int) c_int;
/// `TCIFLUSH`, which std does not have.
const tciflush: c_int = if (builtin.os.tag == .linux) 0 else 1;

/// Those that end a program which does nothing about them. In raw mode no key
/// sends one, so they come from outside, or from a terminal that is going away.
const ending_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT, .QUIT };

/// Only while a screen is up. A child starts without the handlers, since its
/// program replaces them. A signal that is ignored stays so, for the bench and
/// for its children, as `nohup` means it to.
fn catchSignals() void {
    // One signal at a time. And a bench in the background may set the terminal's
    // mode in a handler, without being stopped for it.
    var mask = std.posix.sigemptyset();
    for (ending_signals ++ .{std.posix.SIG.TTOU}) |signal| std.posix.sigaddset(&mask, signal);
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = endBySignal }, .mask = mask, .flags = std.posix.SA.RESTART };
    for (ending_signals, &screen.actions) |signal, *before| {
        if (before.handler.handler != std.posix.SIG.IGN) std.posix.sigaction(signal, &action, null);
    }
}

fn releaseSignals() void {
    for (ending_signals, &screen.actions) |signal, *action| std.posix.sigaction(signal, action, null);
}

/// Gives the terminal back and lets the signal do what it does without a screen,
/// so that whoever waits for the bench sees what ended it. It is blocked until
/// this returns, and ends the process then.
fn endBySignal(signal: std.posix.SIG) callconv(.c) void {
    if (std.c.getpid() == screen.process) {
        if (std.c.pthread_self() != screen.thread) {
            _ = std.c.pthread_kill(screen.thread, signal);
            return;
        }
        giveBack(signal);
    } else releaseSignals();
    _ = std.c.raise(signal);
}

/// A writer for a command's output, through `buffer`. The caller flushes it,
/// and returns the error of a write that failed.
pub fn output(io: std.Io, buffer: []u8) std.Io.File.Writer {
    return streaming(.stdout(), io, buffer);
}

/// Never positional: a file stdout leads to may already hold what an earlier
/// command wrote, and a writer that begins at offset 0 would replace it.
fn streaming(file: std.Io.File, io: std.Io, buffer: []u8) std.Io.File.Writer {
    return file.writerStreaming(io, buffer);
}

/// Off in tests, so that a run that passes stays silent. `stand_in.Stderr`
/// turns it on for a test that reads the diagnostics. Only the thread that
/// runs the tests writes it, while no other thread reports.
pub var diagnostics_in_tests = false;

/// Say something on stderr: stdout is for what a command was asked for.
///
/// `fmt` is one whole message, newlines included, and no other thread's comes
/// between its parts. Everything else a terminal acts on is replaced by `?`
/// wherever it is, but a newline in a value still ends the line: a value this
/// program did not write goes in as `safe` or `quoted`.
///
/// Never fails. Whatever the message is about goes on without it.
pub fn diag(comptime fmt: []const u8, args: anytype) void {
    report(fmt, args) catch return;
}

/// Whether `report` keeps what it is given, in `held`, instead of writing it.
/// Both belong to whoever has the lock on stderr, which any thread may take. A
/// signal or a panic can come while one is adding to `held`, so what is in it
/// is lost with them.
var holding = false;
var held: HeldMessages = .{};

/// From here on nothing is said where a screen on `on` would be drawn over it,
/// and then take it along.
fn holdMessages(on: Stream) void {
    if (!hidesStderr(on)) return;
    _ = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    holding = true;
}

fn releaseMessages() void {
    var buffer: [1024]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    holding = false;
    // As with any diagnostic, a stderr that takes no more is told nothing.
    held.writeTo(&stderr.file_writer.interface) catch return;
}

/// Whether stderr leads to the terminal that a screen on `on` is drawn on. At
/// most one terminal controls this process, and says so whatever name it was
/// opened by. Two that do not are taken for the same one.
fn hidesStderr(on: Stream) bool {
    if (std.c.isatty(on.fd()) == 0 or std.c.isatty(std.posix.STDERR_FILENO) == 0) return false;
    return (tcgetpgrp(on.fd()) == -1) == (tcgetpgrp(std.posix.STDERR_FILENO) == -1);
}

extern "c" fn tcgetpgrp(fd: std.c.fd_t) std.c.pid_t;

/// `diag` for a command whose answer is what it says on stderr. The caller
/// ends with the error and does no more work: nobody would learn what came of
/// it.
pub fn report(comptime fmt: []const u8, args: anytype) std.Io.File.Writer.Error!void {
    if (builtin.is_test and !diagnostics_in_tests) return;
    // An ordinary message is one write, which ssh's own output on the same
    // terminal does not split. A longer one still comes out whole.
    var buffer: [1024]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    if (holding) {
        var filter: Filter = .{ .out = held.begin() };
        defer held.end();
        return filter.interface.print(fmt, args) catch unreachable;
    }
    const writer = &stderr.file_writer.interface;
    var filter: Filter = .{ .out = writer };
    filter.interface.print(fmt, args) catch return stderr.file_writer.err.?;
    writer.flush() catch return stderr.file_writer.err.?;
}

/// Passes on what is written to `interface`, but for what a terminal acts on;
/// newlines stay. Unbuffered, so each value `std.fmt` writes arrives whole. A
/// character split between two writes would come out as `?`, never as it is.
const Filter = struct {
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    out: *std.Io.Writer,

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Filter = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| try self.pass(text);
        for (0..splat) |_| try self.pass(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn pass(self: *Filter, text: []const u8) std.Io.Writer.Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        try tui.sanitize.write(self.out, lines.first());
        while (lines.next()) |line| {
            try self.out.writeByte('\n');
            try tui.sanitize.write(self.out, line);
        }
    }
};

/// Passes JSON on to `out` with DEL and U+0080 to U+009F as `\u` escapes: a
/// terminal may act on them, and `std.json` leaves them as they are. JSON has
/// them only inside strings, where a reader takes the escape for the character.
///
/// `std.json.Stringify` writes to `interface`. That is unbuffered, so each
/// write arrives whole, and `std.json` never ends one inside a character: it
/// breaks a string only at the ASCII it escapes.
pub const JsonEscaper = struct {
    interface: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    out: *std.Io.Writer,

    fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *JsonEscaper = @alignCast(@fieldParentPtr("interface", interface));
        for (data[0 .. data.len - 1]) |text| try self.pass(text);
        for (0..splat) |_| try self.pass(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn pass(self: *JsonEscaper, text: []const u8) std.Io.Writer.Error!void {
        var passed: usize = 0;
        for (text, 0..) |byte, index| {
            const start = switch (byte) {
                0x7f => index,
                // In UTF-8, 0xC2 and then the code point itself.
                0x80...0x9f => if (index > 0 and text[index - 1] == 0xc2) index - 1 else continue,
                else => continue,
            };
            try self.out.writeAll(text[passed..start]);
            try self.out.print("\\u{x:0>4}", .{byte});
            passed = index + 1;
        }
        try self.out.writeAll(text[passed..]);
    }
};

/// `json.write` for a value with text in it that this program did not write:
/// each text is a string, whatever its bytes are. `std.json` turns one that is
/// not valid UTF-8 into an array of numbers, and a reader that expects a name
/// fails on that. What `Utf8Pieces` replaces is lost, so a path read back from
/// the JSON may not name its file.
pub fn writeJson(json: *std.json.Stringify, value: anytype) std.json.Stringify.Error!void {
    switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |present| try writeJson(json, present) else try json.write(null),
        .@"struct" => |info| {
            try json.beginObject();
            inline for (info.fields) |field| {
                try json.objectField(field.name);
                try writeJson(json, @field(value, field.name));
            }
            try json.endObject();
        },
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            if (pointer.child == u8) return writeJsonText(json, value);
            try json.beginArray();
            for (value) |item| try writeJson(json, item);
            try json.endArray();
        },
        else => try json.write(value),
    }
}

fn writeJsonText(json: *std.json.Stringify, text: []const u8) std.json.Stringify.Error!void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    var pieces: Utf8Pieces = .{ .rest = text };
    while (pieces.next()) |piece| try std.json.Stringify.encodeJsonStringChars(piece, json.options, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// Text this program did not write, as pieces of valid UTF-8, for a file whose
/// readers take nothing else. A piece holds whole characters, or is U+FFFD in
/// place of one byte that belongs to none. Borrows the text.
pub const Utf8Pieces = struct {
    rest: []const u8,

    pub fn next(self: *Utf8Pieces) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var end: usize = 0;
        while (end < self.rest.len) {
            const len = std.unicode.utf8ByteSequenceLength(self.rest[end]) catch break;
            if (len > self.rest.len - end) break;
            _ = std.unicode.utf8Decode(self.rest[end..][0..len]) catch break;
            end += len;
        }
        defer self.rest = self.rest[@max(end, 1)..];
        return if (end > 0) self.rest[0..end] else "\u{fffd}";
    }
};

/// Text this program did not write, for `{f}` in a line for the terminal:
/// bytes the terminal would act on come out as `?`. Borrows `text`.
pub fn safe(text: []const u8) std.fmt.Alt([]const u8, writeSafe) {
    return .{ .data = text };
}

fn writeSafe(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.sanitize.write(writer, text);
}

/// As much of `text` as `cells` hold, as `safe` gives it, in `buf`, which the
/// result borrows. It is filtered before it is measured: an escape has no
/// width, and the `?` shown for it has one. Filtering never makes text
/// longer, so four bytes a cell are enough for any but combining characters,
/// which are cut to fit.
pub fn fitted(buf: []u8, text: []const u8, cells: usize) []const u8 {
    return tui.cell.truncate(tui.sanitize.into(buf, text), cells);
}

/// `safe`, for `{f}` in a table: spaces follow it up to `cells`. Longer text
/// is written whole, and pushes the rest of its row. Borrows `text`.
pub fn column(text: []const u8, cells: usize) std.fmt.Alt(Column, writeColumn) {
    return .{ .data = .{ .text = text, .cells = cells } };
}

const Column = struct {
    text: []const u8,
    cells: usize,
};

fn writeColumn(self: Column, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try tui.sanitize.write(writer, self.text);
    // Text the buffer cannot hold is wider than any column.
    var buf: [256]u8 = undefined;
    var used = tui.cell.width(tui.sanitize.into(&buf, self.text));
    while (used < self.cells) : (used += 1) try writer.writeByte(' ');
}

/// What another program printed, for `{f}` in a message: `safe`, but its lines
/// stay lines. Each after the first is marked `|`, so that none passes for one
/// of the bench's own. Past `bytes_max` its middle is left out, and it says how
/// much: such text names its subject first and its reason last. Borrows `text`.
pub fn quoted(text: []const u8, bytes_max: usize) std.fmt.Alt(Quoted, writeQuoted) {
    return .{ .data = .{ .text = text, .bytes_max = bytes_max } };
}

const Quoted = struct {
    text: []const u8,
    bytes_max: usize,
};

fn writeQuoted(quote: Quoted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (quote.text.len <= quote.bytes_max) return writeMarked(quote.text, writer);
    const first = tui.cell.trimPartialCodepoint(quote.text[0 .. quote.bytes_max / 2]);
    var last = quote.text[quote.text.len - (quote.bytes_max - quote.bytes_max / 2) ..];
    // The rest of a character that begins before it, three bytes at most.
    for (0..3) |_| {
        if (last.len > 0 and last[0] & 0xc0 == 0x80) last = last[1..];
    }
    try writeMarked(first, writer);
    try writer.print(" [{d} B left out] ", .{quote.text.len - first.len - last.len});
    try writeMarked(last, writer);
}

fn writeMarked(quoted_text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, quoted_text, '\n');
    var line: ?[]const u8 = lines.first();
    while (line) |text| {
        try tui.sanitize.write(writer, std.mem.trimEnd(u8, text, "\r"));
        line = lines.next();
        if (line != null) try writer.writeAll("\n  | ");
    }
}

fn writeFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = try net.write(fd, bytes[written..]);
        if (n == 0) return error.WriteFailed;
        written += n;
    }
}

fn expectJson(expected: []const u8, value: anytype) !void {
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var escaper: JsonEscaper = .{ .out = &writer };
    var json: std.json.Stringify = .{ .writer = &escaper.interface };
    try writeJson(&json, value);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "text in JSON is a string, with U+FFFD for each byte that is not UTF-8" {
    const Case = struct { text: []const u8, json: []const u8 };
    for ([_]Case{
        .{ .text = "", .json = "\"\"" },
        .{ .text = "42°C \u{1f07f}", .json = "\"42°C \u{1f07f}\"" },
        // Alone, at both ends, and between what JSON escapes.
        .{ .text = "\xff", .json = "\"\u{fffd}\"" },
        .{ .text = "\xe9t\xe9", .json = "\"\u{fffd}t\u{fffd}\"" },
        .{ .text = "a\"\xc3\"\\\x1b\u{9b}", .json = "\"a\\\"\u{fffd}\\\"\\\\\\u001b\\u009b\"" },
        // The end of a longer character, which has two bytes of it.
        .{ .text = "42\xe2\x82", .json = "\"42\u{fffd}\u{fffd}\"" },
        // A C1 control as one byte is no character, whatever is before it.
        .{ .text = "\xc3\xa9\x9b", .json = "\"é\u{fffd}\"" },
        // An overlong slash, and half of a surrogate pair.
        .{ .text = "\xc0\xaf", .json = "\"\u{fffd}\u{fffd}\"" },
        .{ .text = "\xed\xa0\x80", .json = "\"\u{fffd}\u{fffd}\u{fffd}\"" },
    }) |case| try expectJson(case.json, case.text);
}

test "every text in a value is a string, and the rest is as std.json has it" {
    const Value = struct { name: []const u8, paths: []const []const u8, note: ?[]const u8, kind: enum { one, two }, rate: ?f64 };
    try expectJson(
        "{\"name\":\"a\u{fffd}\",\"paths\":[\"b\",\"\u{fffd}\"],\"note\":null,\"kind\":\"two\",\"rate\":2.5}",
        Value{ .name = "a\xff", .paths = &.{ "b", "\xff" }, .note = null, .kind = .two, .rate = 2.5 },
    );
    try expectJson(
        "{\"name\":\"\",\"paths\":[],\"note\":\"\\n\u{fffd}\",\"kind\":\"one\",\"rate\":null}",
        Value{ .name = "", .paths = &.{}, .note = "\n\xff", .kind = .one, .rate = null },
    );
}

fn expectSaid(expected: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const Stderr = @import("stand_in.zig").Stderr;
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    diag(fmt, args);
    try std.testing.expectEqualStrings(expected, try stderr.take());
}

test "a diagnostic keeps the lines of its format and no escape of its values" {
    try expectSaid("zzzbench: done\n", "zzzbench: done\n", .{});
    try expectSaid(
        "zzzbench: ?[2JDemo — ?]0;Pixel?  |42\n  try again\n",
        "zzzbench: {s} — {s: <12}|{d}\n  try again\n",
        .{ "\x1b[2JDemo", "\x1b]0;Pixel\x07", 42 },
    );
    // `safe` also holds a value to its line. Raw, malformed and reordering
    // bytes are no more welcome in it than an escape.
    try expectSaid("a?zzzbench: b, c????d\n", "{f}, {f}\n", .{ safe("a\nzzzbench: b"), safe("c\x9b\xff\u{9b}\u{202e}d") });
}

test "a diagnostic longer than any buffer comes out whole" {
    try expectSaid("zzzbench: " ++ "x" ** 6000 ++ ": no such file\n", "zzzbench: {s}: no such file\n", .{"x" ** 6000});
}

test "a stderr nobody reads any more stops a report, and no remark beside the work" {
    const Stderr = @import("stand_in.zig").Stderr;
    var stderr: Stderr = try .begin();
    defer stderr.deinit();
    const unread = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(unread[0]);
    _ = std.c.dup2(unread[1], std.posix.STDERR_FILENO);
    _ = std.c.close(unread[1]);
    // The first fits the writer's buffer, the second does not.
    inline for (.{ "x", "x" ** 6000 }) |text| {
        diag("zzzbench: {s}\n", .{text});
        try std.testing.expectError(error.BrokenPipe, report("zzzbench: {s}\n", .{text}));
    }
}

test "quoted text keeps its lines, marked, and says how much of it is missing" {
    var buf: [128]u8 = undefined;
    const Case = struct { text: []const u8, bytes_max: usize, expected: []const u8 };
    for ([_]Case{
        .{ .text = "", .bytes_max = 8, .expected = "" },
        .{ .text = "one line", .bytes_max = 8, .expected = "one line" },
        .{ .text = "one line", .bytes_max = 7, .expected = "one [1 B left out] line" },
        .{ .text = "a: b\nc: d\ne: f", .bytes_max = 8, .expected = "a: b [6 B left out] e: f" },
        .{ .text = "a\nbcdef\ng", .bytes_max = 6, .expected = "a\n  | b [3 B left out] f\n  | g" },
        .{ .text = "first\r\n\x1b[2Jsecond\n", .bytes_max = 64, .expected = "first\n  | ?[2Jsecond\n  | " },
        // Cut inside a character, which goes whole, at either end.
        .{ .text = "4°C 4°C", .bytes_max = 4, .expected = "4 [7 B left out] C" },
        // The text's own first and last bytes, malformed, are not a cut.
        .{ .text = "\xb042\xc2", .bytes_max = 4, .expected = "?42?" },
        .{ .text = "", .bytes_max = 0, .expected = "" },
        .{ .text = "\xb0" ** 9, .bytes_max = 8, .expected = "???? [4 B left out] ?" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, try std.fmt.bufPrint(&buf, "{f}", .{quoted(case.text, case.bytes_max)}));
    }
}

test "text is measured as it is shown: cut to its cells, and padded to its column" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a?[3", fitted(&buf, "a\x1b[31mb", 4));
    try std.testing.expectEqualStrings("a?[31mb", fitted(&buf, "a\x1b[31mb", 7));
    try std.testing.expectEqualStrings("42°", fitted(&buf, "42°C", 3));
    // More than `buf` holds is cut too, and not inside a character.
    try std.testing.expectEqualStrings("x" ** 15, fitted(&buf, "x" ** 15 ++ "°C", 40));

    var line: [64]u8 = undefined;
    const Case = struct { text: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .text = "", .expected = "      |" },
        .{ .text = "a\x1b[1m", .expected = "a?[1m |" },
        .{ .text = "42.0°", .expected = "42.0° |" },
        .{ .text = "a\nzzzb", .expected = "a?zzzb|" },
        .{ .text = "zzzbench", .expected = "zzzbench|" },
    }) |case| {
        try std.testing.expectEqualStrings(case.expected, try std.fmt.bufPrint(&line, "{f}|", .{column(case.text, 6)}));
    }
}

test "a command's output follows what the file already holds, byte for byte" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "listing", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "an earlier command's\n");
    var buffer: [4]u8 = undefined;
    var listing = streaming(file, io, &buffer);
    try listing.interface.writeAll("\x1b[1mbold\x1b[m\n");
    try listing.interface.flush();
    var whole: [64]u8 = undefined;
    try std.testing.expectEqualStrings("an earlier command's\n\x1b[1mbold\x1b[m\n", whole[0..try file.readPositionalAll(io, &whole, 0)]);
}

test "a command's output that cannot be written is a failure" {
    const io = @import("failing_io.zig").write(error.BrokenPipe);
    var buffer: [64]u8 = undefined;
    var listing = output(io, &buffer);
    try listing.interface.writeAll("DEVICE\n");
    try std.testing.expectError(error.WriteFailed, listing.interface.flush());
    try std.testing.expectEqual(error.BrokenPipe, listing.err.?);
}

test "a login has the terminal as the shell knows it, and the screen comes back after" {
    const Terminal = @import("stand_in.zig").Terminal;
    var terminal: Terminal = try .init();
    defer terminal.deinit();
    try terminal.attach();
    defer terminal.detach();
    try std.testing.expectEqual(null, lendTerminal());

    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, null, &before);
    for ([_]Stream{ .stdout, .stderr }, 0..) |on, round| {
        try std.testing.expect(try enterScreen(on));
        defer leaveScreen();
        try std.testing.expectEqual(on, lendTerminal());
        try terminal.readRest();
        _ = try terminal.expectLeft(2 * round + 1);
        takeBackTerminal(on);
        try std.testing.expect(!(try std.posix.tcgetattr(terminal.near)).lflag.ICANON);
        leaveScreen();
        try terminal.readRest();
        _ = try terminal.expectLeft(2 * round + 2);
    }
    // The last of the two was left again by its `defer`.
    try terminal.readRest();
    _ = try terminal.expectLeft(4);
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, null, &after);
    try std.testing.expectEqual(before.handler.handler, after.handler.handler);
}

test "what is said under a screen follows it, whoever says it and however the screen ends" {
    const Said = struct {
        fn onScreen(on: Stream, session: u32) !void {
            _ = try enterScreen(on);
            defer leaveScreen();
            diag("zzzbench: {d} first\n", .{session});
            const thread = try std.Thread.spawn(.{}, fromAnother, .{session});
            thread.join();
            diag("zzzbench: {d} \x1b[2Jlast\n", .{session});
            try write("a frame");
            return error.PollFailed;
        }

        fn fromAnother(session: u32) void {
            diag("zzzbench: {d} from another\n", .{session});
        }
    };
    const stand_in = @import("stand_in.zig");
    var terminal: stand_in.Terminal = try .init();
    defer terminal.deinit();
    try terminal.attach();
    defer terminal.detach();

    for ([_]Stream{ .stdout, .stderr }, 1..) |on, session| {
        try std.testing.expectError(error.PollFailed, Said.onScreen(on, @intCast(session)));
        diag("after\n", .{});
        try terminal.readRest();
        var expected: [160]u8 = undefined;
        try std.testing.expectStringEndsWith(try terminal.expectLeft(session), try std.fmt.bufPrint(
            &expected,
            "zzzbench: {0d} first\r\nzzzbench: {0d} from another\r\nzzzbench: {0d} ?[2Jlast\r\nafter\r\n",
            .{session},
        ));
        const said = try std.fmt.bufPrint(&expected, "zzzbench: {d} first", .{session});
        try std.testing.expectEqual(1, std.mem.count(u8, terminal.drawn.written(), said));
    }

    // A login asks on the terminal, so it comes after what led to it.
    _ = try enterScreen(.stdout);
    defer leaveScreen();
    diag("before\n", .{});
    const on = lendTerminal().?;
    diag("asked\n", .{});
    try terminal.readRest();
    try std.testing.expectStringEndsWith(try terminal.expectLeft(3), "before\r\nasked\r\n");
    takeBackTerminal(on);

    // The screen does not hide a stderr that leads elsewhere. On macOS the next
    // one is entered only once all that was written before it has been read.
    leaveScreen();
    try terminal.readRest();
    var stderr: stand_in.Stderr = try .begin();
    defer stderr.deinit();
    _ = try enterScreen(.stdout);
    diag("at once\n", .{});
    try std.testing.expectEqualStrings("at once\n", try stderr.take());
}

test "a panic leaves the screen before it prints, and no other thread draws after it" {
    // It gives this process a limit, as any that panics.
    defer _ = std.c.alarm(0);
    const Terminal = @import("stand_in.zig").Terminal;
    const Drawing = struct {
        frames: std.atomic.Value(u32) = .init(1),
        started: std.atomic.Value(u32) = .init(0),
        failure: ?anyerror = null,

        /// Draws the first frame, and each that is asked for.
        fn work(self: *@This()) void {
            self.drawAll() catch |err| {
                self.failure = err;
            };
        }

        fn drawAll(self: *@This()) !void {
            _ = try enterScreen(.stdout);
            defer leaveScreen();
            while (self.started.load(.acquire) < 2) {
                if (self.started.load(.acquire) == self.frames.load(.acquire)) {
                    waitBriefly();
                    continue;
                }
                _ = self.started.fetchAdd(1, .acq_rel);
                try write("a frame" ++ Terminal.frame_end);
            }
        }
    };
    var terminal: Terminal = try .init();
    defer terminal.deinit();
    try terminal.attach();
    defer terminal.detach();

    var drawing: Drawing = .{};
    const thread = try std.Thread.spawn(.{}, Drawing.work, .{&drawing});
    {
        // It ends once it may draw again, which no thread does in a real panic.
        defer {
            drawing.frames.store(2, .release);
            unlockTerminal();
            thread.join();
        }
        try terminal.waitFor(Terminal.frame_end);
        leaveScreenInPanic();
        try writeFd(std.posix.STDERR_FILENO, "thread 1 panic: why");
        drawing.frames.store(2, .release);
        while (drawing.started.load(.acquire) < 2) waitBriefly();
        try terminal.readRest();
        try std.testing.expectStringEndsWith(try terminal.expectLeft(1), "h\x1b[?2004hthread 1 panic: why");
    }
    try std.testing.expectEqual(null, drawing.failure);
    try terminal.readRest();
    try std.testing.expectEqual(1, std.mem.count(u8, terminal.drawn.written(), "\x1b[?1049l"));

    // On the thread that draws, and once more without a screen.
    _ = try enterScreen(.stdout);
    defer leaveScreen();
    try write("a frame");
    for (0..2) |_| leaveScreenInPanic();
    try terminal.readRest();
    _ = try terminal.expectLeft(2);
}

test "a panic ends the process though the terminal takes nothing, and is told where something does" {
    const stand_in = @import("stand_in.zig");
    const message = "thread 1 panic: why";
    const Panicking = struct {
        /// In a process of its own, which has only the thread that forked.
        fn work(terminal: *stand_in.Terminal, elsewhere: ?std.c.fd_t) noreturn {
            std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
            drawAndPanic(terminal, elsewhere) catch {};
            std.c._exit(1);
        }

        fn drawAndPanic(terminal: *stand_in.Terminal, elsewhere: ?std.c.fd_t) !void {
            try terminal.attach();
            if (elsewhere) |fd| _ = std.c.dup2(fd, std.posix.STDERR_FILENO);
            _ = try enterScreen(.stdout);
            tui.terminal.watchResize();
            try terminal.hold();
            leaveScreenInPanic();
            try writeFd(std.posix.STDERR_FILENO, message);
            std.c.abort();
        }
    };
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (pipe) |fd| net.close(fd);
    for ([_]?std.c.fd_t{ null, pipe[1] }) |elsewhere| {
        var terminal: stand_in.Terminal = try .init();
        defer terminal.deinit();
        const pid = std.c.fork();
        if (pid == 0) Panicking.work(&terminal, elsewhere);
        try std.testing.expect(pid > 0);
        var child: std.process.Child = .{ .id = pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
        defer @import("process.zig").cleanup(&child, std.testing.io);
        // The child held it.
        terminal.held = true;
        try std.testing.expectEqual(std.process.Child.Term{ .signal = .ABRT }, try terminal.finish(&child));
    }
    var said: [64]u8 = undefined;
    try std.testing.expectEqualStrings(message, said[0..try std.posix.read(pipe[0], &said)]);
}
