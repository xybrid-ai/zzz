//! The event loop: poll the probe sockets, the keyboard and the engine pipe;
//! fold what arrives into the session; redraw on event edges.
//!
//! It is one thread, and nothing it calls between two polls may wait long. The
//! exceptions are what the operator asked for and watches — a picker, a model
//! on its way to a device, a login — and two more:
//!
//! - A lost probe being connected again. One that accepts and says nothing
//!   holds the loop for the time `wire.connectAndReadHello` gives its Hello,
//!   about a second, or `ssh_transport.hello_timeout_ns` over SSH; a host name
//!   is looked up first, for as long as the system takes.
//! - This Mac's engine being asked what it is before a run. One that does not
//!   answer holds the loop for `engine_contract.info_timeout_s`.

const builtin = @import("builtin");
const std = @import("std");
const proto = @import("proto");
const time_compat = @import("time_compat");
const tui = @import("tuiz");

const cli = @import("../cli.zig");
const devices = @import("devices.zig");
const engine_mod = @import("../engine.zig");
const keys = @import("../keys.zig");
const models = @import("models.zig");
const runs = @import("runs.zig");
const ssh_login = @import("../ssh_login.zig");
const theme = @import("../ui/theme.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");
const Session = @import("session.zig").Session;

/// How often the loop turns when nothing arrives, for flashes to expire and
/// lost probes to be connected again.
const poll_timeout_ms: i32 = 100;

/// The size drawn for when stdout does not say its own, as when it is a pipe.
const default_winsize = std.posix.winsize{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 };

/// The dashboard's hold on the terminal, released while a login lets ssh
/// ask on it (`ssh_login.Terminal`) and taken back after. A write that fails
/// here fails again in the next frame, which reports it.
const DashboardTerminal = struct {
    raw: *tui.RawTty,

    fn owner(self: *DashboardTerminal) ssh_login.Terminal {
        return .{ .context = self, .leave = leave, .enter = enter };
    }

    fn leave(context: *anyopaque) void {
        const self: *DashboardTerminal = @ptrCast(@alignCast(context));
        tty.write(tui.terminal.leave_alt_screen) catch {};
        self.raw.disable();
    }

    fn enter(context: *anyopaque) void {
        const self: *DashboardTerminal = @ptrCast(@alignCast(context));
        self.raw.* = tui.RawTty.enable();
        tty.write(tui.terminal.enter_alt_screen) catch {};
        if (self.raw.enabled) tui.terminal.drainStdin();
        tty.write(tui.terminal.home_and_clear_below) catch {};
    }
};

/// Run the dashboard until the operator quits. `session` stays connected; the
/// caller closes it.
pub fn run(session: *Session) !void {
    // A peer that cannot be reached is tried again by the loop.
    for (session.devices.peers) |*p| p.tryReconnect();

    // With a stdin that is no terminal the dashboard runs without keys.
    var raw_tty = tui.RawTty.enable();
    defer raw_tty.disable();

    var view = tui.Viewport.fromWinsize(tui.terminal.size() orelse default_winsize, theme.limits);
    if (raw_tty.enabled) tui.terminal.watchResize();

    try tty.write(tui.terminal.enter_alt_screen);
    defer tty.write(tui.terminal.leave_alt_screen) catch {};
    if (raw_tty.enabled) tui.terminal.drainStdin();
    // A login from here (adding a host in Compare, `l`) steps out of the
    // dashboard while ssh asks, and back in after.
    var terminal: DashboardTerminal = .{ .raw = &raw_tty };
    ssh_login.setTerminalOwner(terminal.owner());
    defer ssh_login.setTerminalOwner(null);

    // `--model` is applied here because its sync screen has to be drawn on the
    // alternate screen, and after the peers have had time to send the Hello
    // that says whether each can take a model.
    if (session.pending_model.len > 0) {
        session.devices.settlePeers(session.io);
        try models.chooseNamed(session, session.pending_model);
    }

    // The whole layout before any telemetry arrives, with dashes for readings.
    try session.render(view);

    // Filled on every turn: the primary's socket, the peers', stdin, the
    // engine's stdout and stderr, each only when there is one to poll.
    var pfds: [cli.max_peers + 4]std.posix.pollfd = undefined;
    var peer_pfd_idx: [cli.max_peers]?usize = @splat(null);
    var keyboard: Keyboard = .{};
    var prev_flash_active = false;

    main_loop: while (true) {
        var dirty = false;

        if (tui.terminal.takeResize()) {
            if (tui.terminal.size()) |ws| {
                const next = tui.Viewport.fromWinsize(ws, theme.limits);
                if (next.cols != view.cols or next.rows != view.rows) {
                    view = next;
                    // What a larger frame left on the terminal.
                    try tty.write(tui.terminal.home_and_clear_below);
                    dirty = true;
                }
            }
        }

        if (session.tryReconnect()) dirty = true;
        if (devices.remindLogin(session)) dirty = true;

        for (session.devices.peers) |*p| {
            if (p.sock_opt == null) {
                const before = p.have_hello;
                p.tryReconnect();
                if (p.sock_opt != null and !before) dirty = true;
            }
        }

        var npfd: usize = 0;
        var sock_idx: ?usize = null;
        if (session.devices.primary.sock_opt) |fd| {
            sock_idx = npfd;
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }
        for (session.devices.peers, 0..) |*p, pi| {
            if (p.sock_opt) |fd| {
                peer_pfd_idx[pi] = npfd;
                pfds[npfd] = pollIn(fd);
                npfd += 1;
            } else {
                peer_pfd_idx[pi] = null;
            }
        }
        var stdin_idx: ?usize = null;
        if (raw_tty.enabled) {
            stdin_idx = npfd;
            pfds[npfd] = pollIn(std.posix.STDIN_FILENO);
            npfd += 1;
        }
        var engine_idx: ?usize = null;
        if (session.host_run.runner.stdout_fd) |fd| {
            engine_idx = npfd;
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }
        if (session.host_run.runner.stderr_fd) |fd| {
            pfds[npfd] = pollIn(fd);
            npfd += 1;
        }

        // Not for a signal such as SIGWINCH: `std.posix.poll` starts again on
        // EINTR. What it does return, another try would not mend.
        _ = std.posix.poll(pfds[0..npfd], poll_timeout_ms) catch |e| {
            tty.diag("\nzzzbench: poll failed: {s}\n", .{@errorName(e)});
            return error.PollFailed;
        };

        if (sock_idx) |idx| {
            if (pumpPrimary(session, pfds[idx].revents)) dirty = true;
        }
        for (session.devices.peers, 0..) |*p, pi| {
            const idx = peer_pfd_idx[pi] orelse continue;
            const was_running = p.engine_progress.isRunning();
            if (p.pump(pfds[idx].revents)) dirty = true;
            if (session.multi == .race and was_running and !p.engine_progress.isRunning()) runs.noteComparisonProgress(session);
        }
        // On every turn, `dirty` or not: a peer that connected at startup has
        // sent its Hello already, and the first key may be `r` or `p`.
        session.devices.adoptPeerCoreCounts();

        // An SSH session quiet past `silence_ns` is lost, whatever ssh
        // thinks: drop it and reconnect, which also ends ssh. Checked after
        // the pumps, so data waiting after a long stall — the model picker
        // holds this loop — counts before silence does.
        const now_ns = time_compat.nanoTimestamp();
        const primary = &session.devices.primary;
        if (primary.sock_opt != null and wire.silentTooLong(primary.endpoint, primary.link.last_heard_ns, now_ns)) {
            losePrimary(session);
            dirty = true;
        }
        for (session.devices.peers) |*p| {
            if (p.sock_opt != null and wire.silentTooLong(p.endpoint, p.link.last_heard_ns, now_ns)) {
                const was_running = p.engine_progress.isRunning();
                p.scheduleReconnect();
                if (session.multi == .race and was_running and !p.engine_progress.isRunning()) runs.noteComparisonProgress(session);
                dirty = true;
            }
        }

        // Also when the poll timed out: once stdout has ended, only a pump
        // collects the exit.
        if (pumpEngine(session, if (engine_idx) |idx| pfds[idx].revents else 0)) dirty = true;
        // After the pump, whose `engine done` would replace the warning.
        if (warnSlowEngine(session)) dirty = true;

        if (stdin_idx) |idx| {
            switch (readKeys(session, &keyboard, pfds[idx].revents, now_ns)) {
                .quit => break :main_loop,
                .redraw => dirty = true,
                .idle => {},
            }
        }

        // Drawn only when something arrived, a key was pressed, or a flash
        // expired.
        const flash_active = session.ui.currentFlash() != null;
        if (prev_flash_active and !flash_active) dirty = true;
        prev_flash_active = flash_active;

        if (dirty) try session.render(view);
    }
}

pub fn pollIn(fd: std.posix.fd_t) std.posix.pollfd {
    return .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
}

/// What the primary's connection delivers goes into the session.
const PrimaryDevice = struct {
    session: *Session,

    pub fn applyFrame(self: PrimaryDevice, frame: wire.Frame) bool {
        foldFrame(self.session, frame);
        return true;
    }

    pub fn scheduleReconnect(self: PrimaryDevice) void {
        losePrimary(self.session);
    }
};

/// The primary's probe is gone, and with it a run it was at. A comparison
/// counts that as it does for a peer: the primary may be the last it waits for.
fn losePrimary(session: *Session) void {
    const was_running = session.engine.progress.isRunning();
    session.scheduleReconnect();
    if (session.multi == .race and was_running and !session.engine.progress.isRunning()) runs.noteComparisonProgress(session);
}

/// Service the primary probe socket. Returns true when a redraw is
/// warranted.
fn pumpPrimary(session: *Session, revents: i16) bool {
    const primary = &session.devices.primary;
    return primary.link.pump(primary.sock_opt.?, revents, PrimaryDevice{ .session = session });
}

/// Fold one wire frame from the primary probe into session state.
fn foldFrame(session: *Session, frame: wire.Frame) void {
    switch (frame) {
        .none, .desync => {},
        .hello => |hello| {
            session.devices.primary.replaceHello(&hello);
            session.adoptHelloModelName();
        },
        .telemetry => |t| {
            session.current = t;
            sampleLanes(session);
        },
        .hardware_info => |hw| {
            session.hardware_info = hw;
            session.have_hardware_info = true;
        },
        .engine_report => |rep| runs.applyReport(session, rep),
        .token_text => |chunk| {
            if (!session.engine.progress.abandoned) _ = session.output.push(chunk);
        },
    }
}

/// Append one column to each hero lane. Called for every telemetry frame and
/// nothing else, and always for both lanes, so column N of each is the same
/// instant: engine reports come up to three times as often. Without a run the
/// decode lane gets a 0, which draws as an empty column.
///
/// Both lanes therefore stand still while the probe is disconnected, also when
/// this Mac's engine goes on reporting.
fn sampleLanes(session: *Session) void {
    // What the run reports, not `engine.tok_s`: until a run replaces it,
    // that may be a rate typed with `--engine`.
    const progress = &session.engine.progress;
    session.tok_lane.push(if (progress.isRunning()) progress.decode_tok_s else 0);
    const util = session.current.cpu_util_pct[0];
    session.prime_lane.push(if (std.math.isFinite(util)) util else 0);
}

/// What the host-local engine says during a run goes where the primary
/// probe's reports would.
const HostSink = struct {
    session: *Session,

    pub fn report(self: HostSink, rep: proto.EngineReport) void {
        runs.applyReport(self.session, rep);
    }

    pub fn text(self: HostSink, chunk: wire.TokenText) bool {
        return self.session.output.push(chunk);
    }
};

/// Service the host-local engine, if one is running. Returns true when a
/// redraw is warranted.
pub fn pumpEngine(session: *Session, revents: i16) bool {
    if (!session.host_run.isRunning()) return false;
    return pumpEngineAt(session, revents, time_compat.nanoTimestamp());
}

fn pumpEngineAt(session: *Session, revents: i16, now_ns: i128) bool {
    switch (session.host_run.pump(revents, now_ns, HostSink{ .session = session })) {
        .quiet => return false,
        .progressed => {},
        .finished => |report| runs.applyReport(session, report),
        .failed => |reason| {
            runs.noteHostStopped(session);
            session.ui.flashFmt("engine: {s}", .{reason});
        },
    }
    return true;
}

/// Say so, once, when the host-local engine is not a ReleaseFast build.
fn warnSlowEngine(session: *Session) bool {
    const mode = session.host_run.slowBuildMode() orelse return false;
    session.ui.flashFmt("host engine is a {s} build — rebuild with -Doptimize=ReleaseFast", .{mode});
    return true;
}

const KeyOutcome = enum { idle, redraw, quit };

/// What was typed at the dashboard and is not a whole key yet.
const Keyboard = struct {
    splitter: keys.Splitter = .{},
    /// When the loop last read a key, or part of one.
    read_ns: i128 = 0,
};

/// How long an ESC that ended a read waits for the rest of an arrow key. The
/// bytes of one key arrive together, or a moment apart over a slow connection;
/// a person takes longer than this to find the next key. Escape itself does
/// nothing here, but without an end to the wait it would swallow that key.
const escape_wait_ns = 100 * std.time.ns_per_ms;

/// Acts on what was typed, if poll said something was. Called on every turn,
/// since an ESC is settled by nothing having followed it.
fn readKeys(session: *Session, keyboard: *Keyboard, revents: i16, now_ns: i128) KeyOutcome {
    var key_buf: [16]u8 = undefined;
    const typed = revents & std.posix.POLL.IN != 0;
    const n = if (typed) std.posix.read(std.posix.STDIN_FILENO, &key_buf) catch 0 else 0;
    return pressKeys(session, keyboard, key_buf[0..n], now_ns);
}

fn pressKeys(session: *Session, keyboard: *Keyboard, bytes: []const u8, now_ns: i128) KeyOutcome {
    if (bytes.len == 0) {
        if (now_ns - keyboard.read_ns >= escape_wait_ns) _ = keyboard.splitter.settle();
        return .idle;
    }
    keyboard.read_ns = now_ns;
    var outcome: KeyOutcome = .idle;
    // Keys typed ahead of a picker or a login were not meant for what is on
    // screen after it. They are followed to their ends all the same: the last
    // may be cut short here, and its tail is no command either.
    var discarding = false;
    for (bytes) |byte| {
        const input = keyboard.splitter.take(byte) orelse continue;
        if (discarding or input != .byte) continue;
        switch (input.byte) {
            'q', 'Q', 0x03 => return .quit, // quit + ^C
            'c', 'C' => {
                devices.change(session);
                outcome = .redraw;
                discarding = true;
            },
            'l', 'L' => {
                devices.loginAgain(session);
                outcome = .redraw;
                discarding = true;
            },
            's', 'S' => {
                if (session.multi == .race) {
                    session.ui.sort_race = !session.ui.sort_race;
                    session.ui.flash(if (session.ui.sort_race) "devices sorted by average speed" else "device selection order restored");
                    outcome = .redraw;
                }
            },
            'r', 'R' => {
                // `r` stops the engine on this Mac, the only one the bench can
                // stop. In split view it runs in step with the other devices,
                // and `runs.start` asks before it abandons them all.
                if (session.multi != .race and session.host_run.isRunning()) {
                    session.host_run.stop();
                    runs.noteHostStopped(session);
                    session.ui.flash("engine stopped");
                } else {
                    runs.start(session);
                }
                outcome = .redraw;
            },
            'm', 'M' => {
                _ = models.choose(session);
                outcome = .redraw;
            },
            'p', 'P' => {
                runs.editPolicies(session);
                outcome = .redraw;
            },
            'o', 'O' => {
                session.ui.show_output = !session.ui.show_output;
                // Says why the panel may stay empty.
                if (session.ui.show_output and session.prompt.len == 0) {
                    session.ui.flash("output shown — pass --prompt to get any");
                } else {
                    session.ui.flash(if (session.ui.show_output) "output shown" else "output hidden");
                }
                outcome = .redraw;
            },
            'e', 'E' => {
                session.ui.pending_export = true;
                outcome = .redraw;
            },
            else => {},
        }
    }
    return outcome;
}

const net = @import("net_compat");
const stand_in = @import("../stand_in.zig");
const RunTest = @import("test_support.zig").RunTest;
const Peer = @import("../peer.zig").Peer;

test "host dashboard checks the exact exit before accepting buffered stdout" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    // With no discovery targets and no connected probe, use local fallback.
    var session = Session.init(.{}, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    inline for (.{ 7, 0 }) |code| {
        var fixture = try RunTest.startHost(&session, RunTest.done ++ std.fmt.comptimePrint("exit {d}", .{code}));
        defer fixture.deinit();
        try RunTest.observe(&session.host_run.runner, .exited, code);
        try RunTest.finish(&session, if (code == 0) .complete else .failed);
    }
}

test "host dashboard grants a late terminal report one full finish window" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var fixture = try RunTest.startHost(&session, RunTest.done ++ "kill -STOP $$; exit 0");
    defer fixture.deinit();
    const runner = &session.host_run.runner;
    try RunTest.observe(runner, .stopped, @intFromEnum(std.posix.SIG.STOP));

    // The child has written the whole report. Simulate 299.9 s of silence
    // before reading it, then let the original idle deadline pass.
    const first = runner.deadline_ns - 100 * std.time.ns_per_ms;
    const end = first + engine_mod.Runner.finish_ns;
    _ = pumpEngineAt(&session, std.posix.POLL.IN, first);
    try std.testing.expect(runner.terminal != null and runner.term == null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, 0, first + std.time.ns_per_s);
    try std.testing.expectEqual(end, runner.deadline_ns);
    try std.testing.expect(session.engine.progress.isRunning());

    try std.posix.kill(runner.child.?.id.?, .CONT);
    try RunTest.observe(runner, .exited, 0);
    _ = pumpEngineAt(&session, 0, end - 2);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.HUP, end - 1);
    try std.testing.expectEqual(engine_mod.State.complete, session.engine.progress.state());
    try std.testing.expectEqual(32, session.engine.tok_s);
}

test "host dashboard grants exit one full finish window despite buffered stdout" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var fixture = try RunTest.startHost(&session, RunTest.done ++ "exit 0");
    defer fixture.deinit();
    const runner = &session.host_run.runner;
    try RunTest.observe(runner, .exited, 0);
    const first = runner.deadline_ns - 100 * std.time.ns_per_ms;
    const end = first + engine_mod.Runner.finish_ns;
    _ = pumpEngineAt(&session, 0, first);
    try std.testing.expect(runner.term != null and runner.terminal == null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.IN, first + std.time.ns_per_s);
    try std.testing.expect(runner.terminal != null);
    try std.testing.expectEqual(end, runner.deadline_ns);
    _ = pumpEngineAt(&session, std.posix.POLL.HUP, end - 1);
    try std.testing.expectEqual(engine_mod.State.complete, session.engine.progress.state());
    try std.testing.expectEqual(32, session.engine.tok_s);
}

test "host dashboard expires idle and finishing runs at their deadlines" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    for ([_]bool{ false, true }) |finishing| {
        const stop = "kill -STOP $$; exit 0";
        var fixture = try RunTest.startHost(&session, if (finishing) RunTest.done ++ stop else stop);
        defer fixture.deinit();
        const runner = &session.host_run.runner;
        try RunTest.observe(runner, .stopped, @intFromEnum(std.posix.SIG.STOP));
        if (finishing) _ = pumpEngineAt(&session, std.posix.POLL.IN, runner.deadline_ns - engine_mod.Runner.idle_ns);
        const end = runner.deadline_ns;
        _ = pumpEngineAt(&session, 0, end - 1);
        try std.testing.expect(session.engine.progress.isRunning());
        _ = pumpEngineAt(&session, 0, end);
        try std.testing.expectEqual(engine_mod.State.failed, session.engine.progress.state());
        try std.testing.expect(!runner.isRunning());
    }
}

test "host dashboard retires both pipes before exit and stays cancellable" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const Action = enum { resume_child, cancel, timeout };
    for (std.enums.values(Action)) |action| {
        var fixture = try RunTest.startHost(&session, RunTest.done ++
            "printf '%02048d' 0 >&2; exec 1>&- 2>&-; kill -STOP $$; exit 0");
        defer fixture.deinit();
        const pid = session.host_run.runner.child.?.id.?;
        try RunTest.observe(&session.host_run.runner, .stopped, @intFromEnum(std.posix.SIG.STOP));
        for (0..8) |_| {
            if (session.host_run.runner.stdout_fd == null and session.host_run.runner.stderr_fd == null) break;
            try RunTest.tick(&session);
        }
        try std.testing.expect(session.host_run.runner.stdout_fd == null and session.host_run.runner.stderr_fd == null);
        try std.testing.expectEqual(1024, session.host_run.runner.stderr_len);
        try std.testing.expectEqual(engine_mod.State.running, session.engine.progress.state());
        try std.testing.expectEqual(0, session.engine.tok_s);
        try std.testing.expect(!session.engine.progress.have_report);
        switch (action) {
            .resume_child => try std.posix.kill(pid, .CONT),
            .cancel => runs.abandon(&session),
            .timeout => session.host_run.runner.deadline_ns = 0,
        }
        try RunTest.finish(&session, if (action == .resume_child) .complete else .failed);
        var status: c_int = undefined;
        try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(std.c.waitpid(pid, &status, std.posix.W.NOHANG)));
    }
}

test "host dashboard drains a noisy engine while servicing a peer" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    const phone = try RunTest.connectPhone(&peers[0]);
    defer net.close(phone);
    var session = Session.init(.{}, &peers, &RunTest.targets, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    // Two MiB exceeds pipe capacity. Only a reader that keeps draining
    // past the prefix lets the child reach the terminal report.
    var fixture = try RunTest.startHost(&session,
        \\printf 'first line\n' >&2
        \\i=0
        \\while [ "$i" -lt 256 ]; do printf '%08192d' 0 >&2 || exit 9; i=$((i+1)); done
        \\
    ++ RunTest.done ++ "exit 0");
    defer fixture.deinit();
    var stderr = [_]std.posix.pollfd{pollIn(session.host_run.runner.stderr_fd.?)};
    try std.testing.expectEqual(1, try std.posix.poll(&stderr, 3000));
    try RunTest.tick(&session);
    try std.testing.expect(session.host_run.runner.stderr_len > 0);
    try std.testing.expect(session.host_run.runner.pollExit() == null);
    const bytes = std.mem.asBytes(&RunTest.final_report);
    try std.testing.expectEqual(bytes.len, try net.write(phone, bytes));
    var peer = [_]std.posix.pollfd{pollIn(peers[0].sock_opt.?)};
    try std.testing.expectEqual(1, try std.posix.poll(&peer, 1000));
    try std.testing.expect(peers[0].pump(peer[0].revents));
    try std.testing.expectEqual(engine_mod.State.complete, peers[0].engine_progress.state());
    try std.testing.expect(session.engine.progress.isRunning());
    try RunTest.finish(&session, .complete);
    try std.testing.expectEqualStrings("first line\n" ++ "0" ** 1013, session.host_run.runner.stderrText());
}

test "host dashboard rejects signals, missing or invalid measurements and broken tails" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{}, &.{}, RunTest.targets[0..1], std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    const done = RunTest.done;
    const empty = comptime blk: {
        var report = RunTest.final_report;
        report.token_index = 0;
        break :blk RunTest.emit(report);
    };
    const infinite = comptime blk: {
        var report = RunTest.final_report;
        report.decode_tok_s = std.math.inf(f32);
        break :blk RunTest.emit(report);
    };
    for ([_][]const u8{
        done ++ "kill -KILL $$",
        "exit 0",
        empty ++ "exit 0",
        infinite ++ "exit 0",
        done ++ "printf 'Rzzz123456789'; exit 0",
        done ++ "printf 'junk'; exit 0",
        done ++ done ++ "exit 0",
    }) |body| {
        var fixture = try RunTest.startHost(&session, body);
        defer fixture.deinit();
        try RunTest.finish(&session, .failed);
    }
}

test "no part of an arrow or function key is a command, however the reads split it" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    for ([_][]const u8{
        // Right, F2, F3, Ctrl-Right, Shift-F2, F3 on the Linux console, Alt-q.
        "\x1b[C", "\x1bOQ", "\x1bOR", "\x1b[1;5C", "\x1b[1;2Q", "\x1b[[C", "\x1bq",
    }) |sent| {
        for (0..sent.len) |cut| {
            var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
            // With a run going on, whatever a command would open or start is
            // refused with a message instead.
            session.progressFor(0).markStarted(64);
            var keyboard: Keyboard = .{};
            try std.testing.expectEqual(KeyOutcome.idle, pressKeys(&session, &keyboard, sent[0..cut], 1));
            try std.testing.expectEqual(KeyOutcome.idle, pressKeys(&session, &keyboard, sent[cut..], 2));
            try std.testing.expect(!session.ui.show_output);
            try std.testing.expectEqual(null, session.ui.flash_msg);
            // The next key is a command again.
            try std.testing.expectEqual(KeyOutcome.redraw, pressKeys(&session, &keyboard, "o", 3));
            try std.testing.expect(session.ui.show_output);
            try std.testing.expectEqual(KeyOutcome.quit, pressKeys(&session, &keyboard, "q", 4));
        }
    }
}

test "Escape does nothing on the dashboard, and hides no key typed after it" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    const Turn = struct { typed: []const u8, at_ns: i128, outcome: KeyOutcome = .idle };
    const wait = escape_wait_ns;
    for ([_][]const Turn{
        // Nothing followed it for as long as that takes to know.
        &.{ .{ .typed = "\x1b", .at_ns = 10 }, .{ .typed = "", .at_ns = 10 + wait }, .{ .typed = "q", .at_ns = 11 + wait, .outcome = .quit } },
        // A nanosecond too early to know, so `q` is Alt-q. The next one counts.
        &.{ .{ .typed = "\x1b", .at_ns = 10 }, .{ .typed = "", .at_ns = 9 + wait }, .{ .typed = "q", .at_ns = 10 + wait }, .{ .typed = "q", .at_ns = 11 + wait, .outcome = .quit } },
        // The loop was held up, and the rest of F2 waited for it.
        &.{ .{ .typed = "\x1b", .at_ns = 10 }, .{ .typed = "OQ", .at_ns = 10 * wait } },
        // Nobody types this far into a sequence: its end is still to come.
        &.{ .{ .typed = "\x1b[1;2", .at_ns = 10 }, .{ .typed = "", .at_ns = 10 * wait }, .{ .typed = "Q", .at_ns = 11 * wait } },
        // Ctrl-C ends it, and quits.
        &.{ .{ .typed = "\x1b[1;2", .at_ns = 10 }, .{ .typed = "\x03", .at_ns = 11, .outcome = .quit } },
        // Right, F2, and Escape twice.
        &.{ .{ .typed = "\x1b[C\x1bOQ\x1b", .at_ns = 10 }, .{ .typed = "\x1b", .at_ns = 11 }, .{ .typed = "", .at_ns = 11 + wait }, .{ .typed = "Q", .at_ns = 12 + wait, .outcome = .quit } },
    }) |turns| {
        var keyboard: Keyboard = .{};
        for (turns) |turn| try std.testing.expectEqual(turn.outcome, pressKeys(&session, &keyboard, turn.typed, turn.at_ns));
        try std.testing.expectEqual(null, session.ui.flash_msg);
    }
}

test "what was typed ahead of a picker is discarded to the end of its last key" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    for ([_][]const u8{ "c", "l" }) |opens| {
        // Neither opens anything here: a run is going on, and there is no
        // login to renew.
        var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        session.progressFor(0).markStarted(64);
        var keyboard: Keyboard = .{};
        var typed_buf: [16]u8 = undefined;
        const typed = try std.fmt.bufPrint(&typed_buf, "{s}oq\x1b[1;2", .{opens});
        try std.testing.expectEqual(KeyOutcome.redraw, pressKeys(&session, &keyboard, typed, 1));
        try std.testing.expect(!session.ui.show_output);
        try std.testing.expectEqual(KeyOutcome.idle, pressKeys(&session, &keyboard, "Q", 2));
        try std.testing.expectEqual(KeyOutcome.quit, pressKeys(&session, &keyboard, "Q", 3));
    }
}

test "comparison startup blocks reruns and changes while a peer is loading" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.progressFor(1).markStarted(64);
    try std.testing.expect(session.isAnyRunning());
    runs.start(&session);
    try std.testing.expectEqualStrings(runs.abandon_prompt, session.ui.currentFlash().?);
    runs.editPolicies(&session);
    try std.testing.expectEqualStrings("finish the current benchmark before changing params", session.ui.currentFlash().?);
    try std.testing.expect(!models.choose(&session));
    devices.change(&session);
    try std.testing.expectEqualStrings("finish the current benchmark before changing devices", session.ui.currentFlash().?);
    try std.testing.expectEqual(@as(u32, 64), peers[0].engine_progress.tokens_total);
    try std.testing.expect(peers[0].engine_progress.isRunning());
}

test "comparison keeps the completed host chart and waits for the last device" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var session = Session.init(.{ .endpoint = "tcp:8000", .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    session.progressFor(1).markStarted(64);
    var report = std.mem.zeroes(proto.EngineReport);
    report.phase = engine_mod.phase_done;
    report.token_index = 64;
    report.tokens_total = 64;
    report.decode_tok_s = 300;
    runs.applyReport(&session, report);
    try std.testing.expectEqualStrings("1/2 finished · waiting for remaining devices", session.ui.currentFlash().?);
    for (0..300) |_| foldFrame(&session, .{ .telemetry = proto.sentinelFrame(1) });
    try std.testing.expectEqual(@as(usize, 1), session.race_tok_series.count);
    try std.testing.expectEqual(@as(f32, 300), session.race_tok_series.avg());
    report.decode_tok_s = 2.5;
    _ = peers[0].applyFrame(.{ .engine_report = report });
    runs.noteComparisonProgress(&session);
    try std.testing.expectEqualStrings("comparison complete · 2 devices", session.ui.currentFlash().?);
    runs.reset(&session);
    try std.testing.expectEqual(@as(usize, 0), session.race_tok_series.count);
}

test "a comparison is over when the device it still waits for is lost, the primary too" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var peers = [_]Peer{.{ .label = "phone", .endpoint = "tcp:8001" }};
    var probe: stand_in.Probe = try .init();
    defer probe.deinit();
    const hello: proto.Hello = .{ .has_engine = 1 };
    probe.greeting = std.mem.asBytes(&hello);
    var session = Session.init(.{ .endpoint = probe.endpoint, .multi = .race }, &peers, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    defer session.deinit();
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds) != 0) return error.SocketPairFailed;
    session.devices.primary.sock_opt = fds[0];
    for (0..2) |index| session.progressFor(index).markStarted(64);
    _ = peers[0].applyFrame(.{ .engine_report = RunTest.final_report });
    runs.noteComparisonProgress(&session);
    try std.testing.expectEqualStrings("1/2 finished · waiting for remaining devices", session.ui.currentFlash().?);

    net.close(fds[1]);
    var primary = [_]std.posix.pollfd{pollIn(fds[0])};
    try std.testing.expectEqual(1, try std.posix.poll(&primary, 1000));
    try std.testing.expect(pumpPrimary(&session, primary[0].revents));
    try std.testing.expectEqual(null, session.devices.primary.sock_opt);
    try std.testing.expect(session.ui.isDisconnected());

    // Said once the footer is free of the status, ahead of the reconnect.
    session.devices.primary.link.retryNow();
    const serving = try std.Thread.spawn(.{}, stand_in.Probe.serve, .{&probe});
    const reconnected = session.tryReconnect();
    session.devices.primary.drop();
    serving.join();
    try std.testing.expectEqual(null, probe.failure);
    try std.testing.expect(reconnected);
    try std.testing.expectEqualStrings("2/2 finished · 1 failed", session.ui.currentFlash().?);

    // Lost with no run at it, the device adds nothing.
    session.ui.flash("model selected");
    losePrimary(&session);
    session.ui.clearStatus();
    try std.testing.expectEqualStrings("model selected", session.ui.currentFlash().?);
}

test "a probe's report without a usable rate is no figure, no history and no result" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    for ([_]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), -5, 0 }) |bad| {
        var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
        var report: proto.EngineReport = .{ .phase = engine_mod.phase_decode, .ts_ns = 1, .token_index = 8, .tokens_total = 64, .decode_tok_s = 30, .prefill_tok_s = 0 };
        foldFrame(&session, .{ .engine_report = report });
        report.decode_tok_s = bad;
        foldFrame(&session, .{ .engine_report = report });
        try std.testing.expectEqual(@as(f32, 30), session.engine.tok_s);

        report.phase = engine_mod.phase_done;
        report.token_index = 64;
        foldFrame(&session, .{ .engine_report = report });
        try std.testing.expectEqual(@as(f32, 0), session.engine.tok_s);
        try std.testing.expectEqual(engine_mod.State.failed, session.engine.progress.state());
        try std.testing.expectEqualStrings("engine finished without a result", session.ui.currentFlash().?);
    }
}

test "both hero lanes advance on every telemetry frame, whatever load it carries" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var session = Session.init(.{ .endpoint = "tcp:8000" }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    var frame = proto.sentinelFrame(1);
    for ([_]f32{ 40, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }, 1..) |util, ticks| {
        frame.cpu_util_pct[0] = util;
        foldFrame(&session, .{ .telemetry = frame });
        try std.testing.expectEqual(ticks, session.tok_lane.count);
        try std.testing.expectEqual(ticks, session.prime_lane.count);
    }
}

test "a rate typed with --engine is never drawn as what the engine did" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const typed: engine_mod.Engine = .{ .name = "zzz", .tok_s = 999.25 };
    var session = Session.init(.{ .endpoint = "tcp:8000", .engine = typed }, &.{}, &.{}, std.testing.allocator, std.testing.io, "/workspace", "/cache", &environ);
    // A run this dashboard did not start, met in its prefill.
    var report: proto.EngineReport = .{ .phase = engine_mod.phase_prefill, .ts_ns = 1, .token_index = 0, .tokens_total = 64, .decode_tok_s = 0, .prefill_tok_s = 0 };
    foldFrame(&session, .{ .engine_report = report });
    foldFrame(&session, .{ .telemetry = proto.sentinelFrame(1) });
    try std.testing.expect(session.engine.progress.isRunning());
    try std.testing.expectEqual(1, session.tok_lane.count);
    try std.testing.expectEqual(0, session.tok_lane.maxRecent(2));

    report.phase = engine_mod.phase_decode;
    report.token_index = 8;
    report.decode_tok_s = 30;
    foldFrame(&session, .{ .engine_report = report });
    foldFrame(&session, .{ .telemetry = proto.sentinelFrame(2) });
    try std.testing.expectEqual(2, session.tok_lane.count);
    try std.testing.expectEqual(30, session.tok_lane.maxRecent(2));
}
