//! Fixtures for the tests of a session: an engine that is a shell script, a
//! probe that is the other end of a socket pair, and SSH devices whose every
//! ssh command is a script.

const std = @import("std");
const contract = @import("engine_contract");
const net = @import("net_compat");
const proto = @import("proto");
const time_compat = @import("time_compat");

const engine_mod = @import("../engine.zig");
const events = @import("events.zig");
const model_catalog = @import("../model_catalog.zig");
const model_sync = @import("../model_sync.zig");
const models = @import("models.zig");
const runs = @import("runs.zig");
const ssh_store = @import("../ssh_store.zig");
const ssh_transport = @import("../ssh_transport.zig");
const Peer = @import("../peer.zig").Peer;
const Session = @import("session.zig").Session;

pub const RunTest = struct {
    pub const EngineFixture = struct {
        directory: std.testing.TmpDir,
        path: [:0]const u8,
        pub fn deinit(self: *EngineFixture) void {
            std.testing.allocator.free(self.path);
            self.directory.cleanup();
        }
    };

    pub fn engineFixture() !EngineFixture {
        return scriptedEngine("exit 0");
    }

    pub fn scriptedEngine(body: []const u8) !EngineFixture {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        const file = try directory.dir.createFile(std.testing.io, "engine", .{ .permissions = .fromMode(0o755) });
        defer file.close(std.testing.io);
        const script = try std.mem.replaceOwned(u8, std.testing.allocator, @embedFile("../testdata/engine-v1.sh"), "@TARGET@", contract.native_target);
        defer std.testing.allocator.free(script);
        const commands = try std.mem.replaceOwned(u8, std.testing.allocator, script, "exit 0", body);
        defer std.testing.allocator.free(commands);
        try file.writeStreamingAll(std.testing.io, commands);
        const path = try directory.dir.realPathFileAlloc(std.testing.io, "engine", std.testing.allocator);
        return .{ .directory = directory, .path = path };
    }

    // Encode the public report as a shell printf argument so bench-run
    // itself owns the pipes and exit status. No subprocess or model.
    pub const final_report: proto.EngineReport = .{
        .phase = engine_mod.phase_done,
        .ts_ns = std.time.ns_per_s,
        .token_index = 32,
        .tokens_total = 32,
        .decode_tok_s = 32,
        .prefill_tok_s = 128,
    };

    pub const done = emit(final_report);

    pub fn emit(comptime report: proto.EngineReport) []const u8 {
        comptime {
            @setEvalBranchQuota(50000);
            var command: []const u8 = "printf '";
            for (std.mem.asBytes(&report)) |byte| command = command ++ std.fmt.comptimePrint("\\{o:0>3}", .{byte});
            return command ++ "'; ";
        }
    }

    pub fn startHost(session: *Session, body: []const u8) !EngineFixture {
        var fixture = try scriptedEngine(body);
        errdefer fixture.deinit();
        session.host_run.engine_bin = fixture.path;
        session.host_run.engine_model = model.path;
        runs.start(session);
        try std.testing.expect(session.host_run.isRunning());
        return fixture;
    }

    // Observe this exact child without reaping it or reading its output.
    pub fn observe(runner: *engine_mod.Runner, expected: enum { exited, stopped }, status: c_int) !void {
        const wait = @cImport({
            @cInclude("sys/wait.h");
        });
        const pid = runner.child.?.id.?;
        const deadline = time_compat.nanoTimestamp() + 3 * std.time.ns_per_s;
        while (time_compat.nanoTimestamp() < deadline) {
            var info = std.mem.zeroes(wait.siginfo_t);
            try std.testing.expectEqual(0, wait.waitid(wait.P_PID, @intCast(pid), &info, wait.WEXITED | wait.WSTOPPED | wait.WNOWAIT | wait.WNOHANG));
            if (info.si_pid == pid) {
                try std.testing.expectEqual(if (expected == .exited) @as(c_int, wait.CLD_EXITED) else wait.CLD_STOPPED, info.si_code);
                try std.testing.expectEqual(status, info.si_status);
                return;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.ChildTimeout;
    }

    pub fn tick(session: *Session) !void {
        const runner = session.host_run.runner;
        var fds = [_]std.posix.pollfd{ events.pollIn(runner.stdout_fd orelse -1), events.pollIn(runner.stderr_fd orelse -1) };
        _ = try std.posix.poll(&fds, 10);
        _ = events.pumpEngine(session, fds[0].revents);
    }

    pub fn finish(session: *Session, expected: engine_mod.State) !void {
        const deadline = time_compat.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (session.host_run.isRunning()) {
            if (time_compat.nanoTimestamp() >= deadline) return error.ChildTimeout;
            try tick(session);
        }
        try std.testing.expectEqual(expected, session.engine.progress.state());
        try std.testing.expectEqual(@as(f32, if (expected == .complete) 32 else 0), session.engine.tok_s);
        try std.testing.expect(session.host_run.runner.stdout_fd == null and session.host_run.runner.stderr_fd == null);
    }

    pub const model: model_catalog.Model = .{
        .path = "/models/selected.gguf",
        .name = "selected",
        .quant = "Q4_0",
        .architecture = "qwen3",
        .parameter_count = 600_000_000,
        .size_bytes = 400_000_000,
        .source = .workspace,
    };
    pub const targets = [_]model_sync.Target{ .{ .kind = .host, .id = "localhost" }, .{ .kind = .android, .id = "test-phone" } };

    pub fn choose(session: *Session) bool {
        var painter: models.SyncPainter = .{};
        models.apply(session, models.planSinks(session), model, &painter) catch return false;
        return true;
    }

    pub fn cancel(session: *Session) bool {
        session.ui.flash("model selection cancelled");
        return false;
    }

    pub fn connectPhone(peer: *Peer) !std.posix.fd_t {
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &fds) != 0) {
            return error.SocketPairFailed;
        }
        peer.sock_opt = fds[0];
        _ = peer.applyFrame(.{ .hello = .{ .has_engine = 1, .proto_version = proto.kernel_pin_min_version } });
        return fds[1];
    }

    pub fn expectFrame(fd: std.posix.fd_t, expected: []const u8) !void {
        var received: [proto.max_frame_bytes]u8 = undefined;
        var count: usize = 0;
        while (count < expected.len) {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 1000));
            const n = try std.posix.read(fd, received[count..expected.len]);
            try std.testing.expect(n > 0);
            count += n;
        }
        try std.testing.expectEqualSlices(u8, expected, received[0..count]);
    }

    pub fn expectNoRequest(fd: std.posix.fd_t) !void {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pfd, 0));
    }
};

/// Alpha over SSH, this Mac, and beta over SSH, with a script standing in for
/// each ssh command. Both models are the same 24 bytes, so one digest answers
/// for them.
pub const SelectTest = struct {
    /// The smallest GGUF: version 3, no tensors, no metadata.
    pub const gguf = "GGUF" ++ "\x03\x00\x00\x00" ++ "\x00" ** 16;
    pub const hashed = "echo 'a4e5e156ddec27e286f75328784d7106b60a4eb1d246e950a001a3f944fbda99  -'";
    /// A shell that says nothing: the model directory cannot be prepared.
    pub const no_answer = "exit 0";

    pub fn slot(comptime path: []const u8) []const u8 {
        return "printf '" ++ ssh_store.marker ++ "\\n" ++ path ++ "\\n24\\n/dev/sda1 9 1 8 1%% /srv\\n'";
    }

    pub const targets = [_]model_sync.Target{
        .{ .kind = .ssh, .id = "ssh:alpha" },
        .{ .kind = .host, .id = "localhost" },
        .{ .kind = .ssh, .id = "ssh:beta" },
    };

    directory: std.testing.TmpDir,
    /// The workspace, with `First-1B` and `Other-2B` in its catalogue.
    root: [:0]const u8,
    environ: std.process.Environ.Map,
    peers: [2]Peer = .{ .{ .label = "Mac", .endpoint = "tcp:7779" }, .{ .label = "beta", .endpoint = "ssh:beta:/srv/zzz" } },
    session: Session = undefined,
    /// The far ends of the connections to alpha and beta.
    probes: [2]std.posix.fd_t = undefined,

    /// A session on the first `count` devices. `self` stays where it is until
    /// `deinit`: the session points into it.
    pub fn init(self: *SelectTest, io: std.Io, gpa: std.mem.Allocator, count: usize) !void {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        try directory.dir.createDirPath(std.testing.io, "fixtures/models");
        for ([_][]const u8{ "First-1B", "Other-2B" }) |name| {
            var path_buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buf, "fixtures/models/{s}-Q4_0.gguf", .{name});
            try directory.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = gguf });
        }
        const root = try directory.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        self.* = .{ .directory = directory, .root = root, .environ = .init(std.testing.allocator) };
        ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
        self.session = Session.init(
            .{ .multi = .race, .endpoint = "ssh:alpha:/srv/zzz", .engine_bin = "/host/engine" },
            self.peers[0 .. count - 1],
            targets[0..count],
            gpa,
            io,
            root,
            root,
            &self.environ,
        );
        try self.connectAlpha();
        self.probes[1] = try RunTest.connectPhone(&self.peers[1]);
    }

    pub fn connectAlpha(self: *SelectTest) !void {
        var alpha: Peer = .{ .label = "alpha", .endpoint = "ssh:alpha:/srv/zzz" };
        self.probes[0] = try RunTest.connectPhone(&alpha);
        self.session.devices.primary.sock_opt = alpha.sock_opt;
        self.session.devices.primary.hello_buf = std.mem.toBytes(alpha.helloPtr().*);
    }

    pub fn deinit(self: *SelectTest) void {
        self.session.deinit();
        for (&self.peers) |*peer| peer.deinit();
        for (self.probes) |fd| if (fd >= 0) net.close(fd);
        ssh_transport.setClient(.{});
        self.environ.deinit();
        std.testing.allocator.free(self.root);
        self.directory.cleanup();
    }

    /// Choose a file of the catalogue from memory that is gone after.
    pub fn choose(self: *SelectTest, comptime name: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer scratch.deinit();
        const path = try std.fs.path.join(scratch.allocator(), &.{ self.root, "fixtures/models", name ++ "-Q4_0.gguf" });
        const model = try model_catalog.inspect(scratch.allocator(), scratch.allocator(), path, .workspace);
        var painter: models.SyncPainter = .{};
        try models.apply(&self.session, models.planSinks(&self.session), model, &painter);
    }

    /// Every string the session runs a model by names `name`.
    pub fn expectRunning(self: *SelectTest, comptime name: []const u8) !void {
        const file = name ++ "-Q4_0.gguf";
        try std.testing.expectEqualStrings("/alpha/" ++ file, self.session.devices.model_paths[0]);
        try std.testing.expectEqualStrings("", self.session.devices.model_paths[1]);
        try std.testing.expectEqualStrings(if (self.session.devices.peers.len == 2) "/beta/" ++ file else "", self.session.devices.model_paths[2]);
        try std.testing.expectEqualStrings(self.root, self.session.host_run.engine_model[0..self.root.len]);
        try std.testing.expectEqualStrings("/fixtures/models/" ++ file, self.session.host_run.engine_model[self.root.len..]);
    }

    pub fn expectChosen(self: *SelectTest, comptime name: []const u8) !void {
        const model = self.session.selection.current().?;
        try std.testing.expectEqualStrings(name, model.name);
        try std.testing.expectEqualStrings(self.root, model.path[0..self.root.len]);
        try std.testing.expectEqualStrings("/fixtures/models/" ++ name ++ "-Q4_0.gguf", model.path[self.root.len..]);
    }

    /// The probe on `fd` is next asked for `path`, to load it or to run it.
    pub fn expectSpec(self: *SelectTest, fd: std.posix.fd_t, path: []const u8, run_now: bool) !void {
        const policy = self.session.devices.policyFor(0);
        var spec_buf: [proto.max_frame_bytes]u8 align(8) = undefined;
        try RunTest.expectFrame(fd, try proto.RunSpec.encode(&spec_buf, .{
            .model = path,
            .prompt = "",
            .threads = policy.threads,
            .n_prompt = policy.n_prompt,
            .n_generate = policy.n_generate,
            .run_now = run_now,
            .want_text = false,
        }));
    }
};
