//! The event loop: poll the probe sockets, the keyboard and the engine pipe;
//! fold what arrives into the session; redraw on event edges.
//!
//! It is one thread, and nothing it calls between two polls may wait long. The
//! exceptions are what the operator asked for and watches — a picker, a model
//! on its way to a device, a login — and a lost probe being connected again:
//! one that accepts and says nothing holds the loop for the time
//! `wire.connectAndReadHello` gives its Hello, about a second, or
//! `ssh_transport.hello_timeout_ns` over SSH.

const builtin = @import("builtin");
const std = @import("std");
const proto = @import("proto");
const time_compat = @import("time_compat");
const tui = @import("tuiz");

const cli = @import("../cli.zig");
const devices = @import("devices.zig");
const engine_mod = @import("../engine.zig");
const models = @import("models.zig");
const runs = @import("runs.zig");
const ssh_login = @import("../ssh_login.zig");
const theme = @import("../ui/theme.zig");
const tty = @import("../tty.zig");
const wire = @import("../wire.zig");
const Session = @import("session.zig").Session;

/// Poll ceiling, so flash messages expire and the screen stays
/// responsive even when every probe is silent.
const poll_timeout_ms: i32 = 100;

/// Fallback size when the winsize ioctl fails (non-tty stdout, odd
/// harness), so piped runs still produce readable output.
const default_winsize = std.posix.winsize{ .col = 86, .row = 24, .xpixel = 0, .ypixel = 0 };

/// The dashboard's hold on the terminal, released while a login lets ssh
/// ask on it (`ssh_login.Terminal`) and taken back after.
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
    // Connect peers at startup. Failures aren't fatal — a peer just
    // starts disconnected and the reconnect loop retries it, so
    // `--probe pixel:… --probe pi:…` launches with the Pi unplugged.
    for (session.devices.peers) |*p| p.tryReconnect();

    // Raw mode degrades cleanly when stdin isn't a tty (e.g. piped):
    // the bench runs without keybinds rather than failing.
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

    // `--model` runs here rather than before `run`, so its sync screen
    // paints inside the alternate screen. Ahead of it, the frames
    // would home the cursor and erase the operator's actual terminal.
    // Peers get a moment to hand over their Hello first: the sink plan
    // asks each device whether it can take a model, and a peer still
    // mid-handshake would be refused.
    if (session.pending_model.len > 0) {
        session.devices.settlePeers(session.io);
        try models.chooseNamed(session, session.pending_model);
    }

    // First paint before any telemetry lands: the sentinel frame fills
    // the data slots, so the layout appears as one piece the moment the
    // alt screen opens instead of popping in with the first frame.
    try session.render(view);

    // Built per iteration: [sock?, peer socks…, stdin?, engine stdout?,
    // engine stderr?]. Slot meanings shift with which fds are active,
    // so indices are tracked by name rather than by constant.
    var pfds: [cli.max_peers + 4]std.posix.pollfd = undefined;
    var peer_pfd_idx: [cli.max_peers]?usize = @splat(null);
    var prev_flash_active = false;

    main_loop: while (true) {
        var dirty = false;

        if (tui.terminal.takeResize()) {
            if (tui.terminal.size()) |ws| {
                const next = tui.Viewport.fromWinsize(ws, theme.limits);
                if (next.cols != view.cols or next.rows != view.rows) {
                    view = next;
                    // Clear the previous, larger frame's ghost cells in
                    // case the terminal just shrank.
                    try tty.write(tui.terminal.home_and_clear_below);
                    dirty = true;
                }
            }
        }

        if (session.tryReconnect()) dirty = true;
        if (devices.remindLogin(session)) dirty = true;

        // Peer reconnects run on their own clocks, so a slow-returning
        // Pi doesn't gate retries on the Mac. No flash on success —
        // the row going from "disconnected" to live tells the story.
        for (session.devices.peers) |*p| {
            if (p.sock_opt == null) {
                const before = p.have_hello;
                p.tryReconnect();
                if (p.sock_opt != null and !before) dirty = true;
            }
        }

        var npfd: usize = 0;
        // The socket slot is conditional: while disconnected we still
        // want stdin (so `q` quits) and the engine fd (a local run
        // keeps publishing tok/s with no probe attached).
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

        // EINTR (e.g. SIGWINCH landing during the syscall) is not
        // surfaced here — std.posix.poll auto-restarts on it, so its
        // error set is {NetworkSubsystemFailed, SystemResources,
        // Unexpected}. All three mean the kernel-side poll loop is
        // wedged; restarting the bench is the right move.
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
        // A peer's Hello lands asynchronously, and it is what carries
        // that device's core count, so the sweep goes here rather than
        // inside `Peer.pump` — which has no session to write into.
        // Unconditional, not gated on `dirty`: a peer that connected
        // during startup has its Hello in hand before anything sets
        // that flag, and gating meant `r` or `p` pressed first would
        // use the seed thread count instead of the device's own.
        session.devices.adoptPeerCoreCounts();

        // An SSH session quiet past `silence_ns` is lost, whatever ssh
        // thinks: drop it and reconnect, which also ends ssh. Checked after
        // the pumps, so data waiting after a long stall — the model picker
        // holds this loop — counts before silence does.
        const now_ns = time_compat.nanoTimestamp();
        const primary = &session.devices.primary;
        if (primary.sock_opt != null and wire.silentTooLong(primary.endpoint, primary.link.last_heard_ns, now_ns)) {
            session.scheduleReconnect();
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

        // Drain stderr first, so error context the child wrote before
        // exiting is captured before we tear it down.
        // Keep pumping on poll timeouts after stdout EOF to collect exit.
        if (pumpEngine(session, if (engine_idx) |idx| pfds[idx].revents else 0)) dirty = true;
        // After the engine pump, not before: a successful run makes the
        // banner and the final report readable in the same iteration,
        // and `runs.applyReport` flashes `engine done`. Warning first
        // meant the build-mode warning was overwritten before it could
        // be read — on the exact path where it matters most.
        if (warnSlowEngine(session)) dirty = true;

        if (stdin_idx) |idx| {
            if (pfds[idx].revents & std.posix.POLL.IN != 0) {
                switch (readKeys(session)) {
                    .quit => break :main_loop,
                    .redraw => dirty = true,
                    .idle => {},
                }
            }
        }

        // Redraw on event edges only: a frame arrived, a key was
        // pressed, or the flash banner expired (so it actually
        // disappears when its timer runs out, not on the probe's next
        // frame). Skipping silent ticks keeps CPU near zero while the
        // probe is paused.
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
        self.session.scheduleReconnect();
    }
};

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
        // Probe-side engine spawn: the bench reads tok/s from the
        // probe's forwarded EngineReport stream instead of running
        // the engine itself. Same history the local-engine path
        // drives, different source.
        .engine_report => |rep| runs.applyReport(session, rep),
        .token_text => |chunk| {
            if (!session.engine.progress.abandoned) _ = session.output.push(chunk);
        },
    }
}

/// Append one column to each hero lane.
///
/// Driven by telemetry arrivals and nothing else, which is what
/// puts the two lanes on a shared time axis: the probe ticks at a
/// fixed rate, so column N means the same instant in both, and a
/// spike in load can be read directly against the throughput above
/// it. Sampling each lane on its own source's arrival instead
/// would scroll them at different speeds — engine reports come
/// three times faster than telemetry on a quick host.
///
/// Both lanes are pushed every tick even when a lane has nothing
/// to say. A zero draws as an empty column, which is the honest
/// reading of "no run in progress", and it keeps the two rings the
/// same length; skipping the push would slide them out of step and
/// silently break the alignment the layout promises.
///
/// The corollary is that both lanes freeze while the probe is
/// disconnected, even though a host-local engine may still be
/// reporting and still moving the headline figure. That is
/// deliberate: without telemetry there is no clock to place those
/// samples on, and appending them anyway would put the two lanes
/// at different instants for the same column — the one property
/// the layout exists to guarantee. The title bar says
/// `reconnecting` throughout, which is the honest account of why
/// the chart is not moving.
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

fn readKeys(session: *Session) KeyOutcome {
    var key_buf: [16]u8 = undefined;
    const n = std.posix.read(std.posix.STDIN_FILENO, &key_buf) catch 0;
    var outcome: KeyOutcome = .idle;
    for (key_buf[0..n]) |b| {
        switch (b) {
            'q', 'Q', 0x03 => return .quit, // quit + ^C
            'c', 'C' => {
                devices.change(session);
                // The device set and descriptors may have changed. Discard
                // any other keys buffered before the picker opened.
                return .redraw;
            },
            'l', 'L' => {
                devices.loginAgain(session);
                // ssh may have had the terminal: discard what was typed there.
                return .redraw;
            },
            's', 'S' => {
                if (session.multi == .race) {
                    session.ui.sort_race = !session.ui.sort_race;
                    session.ui.flash(if (session.ui.sort_race) "devices sorted by average speed" else "device selection order restored");
                    outcome = .redraw;
                }
            },
            'r', 'R' => {
                // The host-local engine is the only one the bench can
                // stop directly — probe-spawned engines run their
                // lifecycle on the device. Pressing `r` while a local
                // one is alive toggles it off; pressing `r` during a
                // probe-spawned run is a no-op on the probe, which
                // doesn't restart until phase=2 lands. Split view
                // keeps the Mac in step with the phones instead, and
                // `runs.start` asks twice before abandoning them all.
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
                // Say why the panel is empty at the moment it is
                // opened, rather than leaving the user to conclude the
                // toggle is broken.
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
