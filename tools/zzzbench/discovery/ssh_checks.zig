//! Identity checks of SSH config hosts while a picker shows them. Requested
//! rows queue for a few worker threads (`workers.max_workers`), so a host
//! that is down holds one of them for eight seconds and nothing else, and
//! the list stays live while they run. A row about to be launched goes to the
//! front of the queue.
//!
//! The picker's thread makes every call on `Checks` and is the only one that
//! touches a row. A worker knows nothing of rows: it takes the next slot off
//! the queue, fills in that slot's `result`, and marks it done; `apply`,
//! called from the picker's loop, folds done slots into their rows. `finish`
//! drops what is still queued, interrupts what is running and waits for it,
//! so no thread outlives the rows, the arena or the session it reports into.

const std = @import("std");

const device = @import("device.zig");
const ssh = @import("ssh.zig");
const ssh_transport = @import("../ssh_transport.zig");
const workers = @import("workers.zig");

/// Workers hold a pointer to it: it must not move between the first `start`
/// and `finish`.
pub const Checks = struct {
    /// Both are used by the workers too, so both must be thread-safe.
    gpa: std.mem.Allocator,
    /// Owns the slots, the queue and the text of every result.
    arena: std.mem.Allocator,
    io: std.Io,
    slots: []Slot,

    /// Guards the fields down to `answered`, and every slot's `phase`.
    mutex: std.Io.Mutex = .init,
    /// Slots in the order their rows were requested, but for those `askNext`
    /// moved up. A slot is queued at most once, so there is room for all of
    /// them and never for more.
    queue: []*Slot,
    /// How many slots were ever queued, taken by a worker, and answered.
    queued: usize = 0,
    taken: usize = 0,
    answered: usize = 0,
    /// Signalled when a slot is queued, and when `stop` is set.
    work_waits: std.Io.Condition = .init,
    /// Signalled when a slot is done.
    answer_waits: std.Io.Condition = .init,

    /// The workers, started as rows are requested. The picker's thread's own.
    threads: [workers.max_workers]std.Thread = undefined,
    thread_count: usize = 0,
    /// Set by `finish`: running checks end within about 100 ms.
    stop: std.atomic.Value(bool) = .init(false),

    /// Asks one host what it is. Tests answer in its place.
    ask: *const fn (std.mem.Allocator, std.mem.Allocator, std.Io, []const u8, ssh_transport.Limits) error{ OutOfMemory, Canceled }!ssh.Check = ssh.check,
    /// Starts one worker. Tests refuse in its place.
    spawn: *const fn (*Checks) std.Thread.SpawnError!std.Thread = spawnWorker,

    const Phase = enum {
        idle,
        queued,
        running,
        done,
        applied,
    };

    const Slot = struct {
        /// The row this slot checks, by index into the picker's rows.
        index: usize,
        host: []const u8,
        phase: Phase = .idle,
        /// The worker's while `running`, the picker's thread's once `done`.
        result: ssh.Check = .{ .state = device.state_unchecked },
    };

    /// A slot for every SSH config row ssh can reach on its own. Rows
    /// behind a ProxyCommand get none: they are asked at launch.
    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        io: std.Io,
        candidates: []const device.Candidate,
    ) !Checks {
        var count: usize = 0;
        for (candidates) |candidate| count += @intFromBool(checkable(candidate));
        const slots = try arena.alloc(Slot, count);
        var next: usize = 0;
        for (candidates, 0..) |candidate, index| {
            if (!checkable(candidate)) continue;
            slots[next] = .{ .index = index, .host = ssh.hostOf(candidate.id) };
            next += 1;
        }
        return .{ .gpa = gpa, .arena = arena, .io = io, .slots = slots, .queue = try arena.alloc(*Slot, count) };
    }

    fn checkable(candidate: device.Candidate) bool {
        return candidate.source == .ssh_config and candidate.route != .command and
            std.mem.eql(u8, candidate.transport_state, device.state_unchecked);
    }

    fn slotFor(self: *Checks, index: usize) ?*Slot {
        for (self.slots) |*slot| {
            if (slot.index == index) return slot;
        }
        return null;
    }

    fn phaseOf(self: *Checks, slot: *const Slot) Phase {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return slot.phase;
    }

    /// The slot of the row at `index` if its check can still be requested:
    /// null when it has none, was requested before, or `finish` was called.
    fn unasked(self: *Checks, index: usize) ?*Slot {
        const slot = self.slotFor(index) orelse return null;
        return if (self.phaseOf(slot) == .idle and !self.stop.load(.acquire)) slot else null;
    }

    /// Queue the row at `index` for its check, unless it has no slot or was
    /// queued before. Without a single worker to take it, it stays
    /// unchecked and can be requested again.
    pub fn start(self: *Checks, candidates: []device.Candidate, index: usize) void {
        const slot = self.unasked(index) orelse return;
        if (self.hire() > 0) self.enqueue(candidates, slot);
    }

    pub fn startAll(self: *Checks, candidates: []device.Candidate) void {
        for (self.slots) |slot| self.start(candidates, slot.index);
    }

    /// Have the row at `index` asked before all the others still queued. One
    /// that is not queued is left as it is.
    pub fn askNext(self: *Checks, index: usize) void {
        const slot = self.slotFor(index) orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const waiting = self.queue[self.taken..self.queued];
        const at = std.mem.indexOfScalar(*Slot, waiting, slot) orelse return;
        std.mem.copyBackwards(*Slot, waiting[1 .. at + 1], waiting[0..at]);
        waiting[0] = slot;
    }

    /// Start a worker for one more row, unless one is free for it or there
    /// are enough. Returns how many there are: with fewer than wanted, the
    /// queue only takes longer.
    fn hire(self: *Checks) usize {
        if (self.thread_count < self.threads.len and self.thread_count <= self.unanswered()) {
            if (self.spawn(self)) |thread| {
                self.threads[self.thread_count] = thread;
                self.thread_count += 1;
            } else |_| {}
        }
        return self.thread_count;
    }

    fn unanswered(self: *Checks) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queued - self.answered;
    }

    fn enqueue(self: *Checks, candidates: []device.Candidate, slot: *Slot) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue[self.queued] = slot;
        self.queued += 1;
        slot.phase = .queued;
        // With a worker for every row not yet answered, this one is taken
        // at once; `apply` sees to the others when their turn comes.
        const at_once = self.queued - self.answered <= self.thread_count;
        candidates[slot.index].transport_state = if (at_once) device.state_checking else device.state_queued;
        self.work_waits.signal(self.io);
    }

    fn spawnWorker(self: *Checks) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, work, .{self});
    }

    fn work(self: *Checks) void {
        while (self.take()) |slot| self.check(slot);
    }

    /// The next slot in the queue, waiting for one; null once `finish` was
    /// called, whatever is still queued.
    fn take(self: *Checks) ?*Slot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stop.load(.acquire)) {
            if (self.taken < self.queued) {
                const slot = self.queue[self.taken];
                self.taken += 1;
                slot.phase = .running;
                return slot;
            }
            self.work_waits.waitUncancelable(self.io, &self.mutex);
        }
        return null;
    }

    fn check(self: *Checks, slot: *Slot) void {
        slot.result = self.ask(self.gpa, self.arena, self.io, slot.host, .{ .interrupted = &self.stop }) catch
            // Nothing was learned about the host: launching it asks it again.
            .{ .state = device.state_unchecked, .selectable = true };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.phase = .done;
        self.answered += 1;
        self.answer_waits.signal(self.io);
    }

    /// Bring the rows up to date with their checks: the answers of those
    /// done, and which queued ones have had their turn come. True when a
    /// row changed.
    pub fn apply(self: *Checks, candidates: []device.Candidate) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var changed = false;
        for (self.slots) |*slot| {
            const row = &candidates[slot.index];
            switch (slot.phase) {
                .idle, .queued, .applied => continue,
                .running => {
                    if (std.mem.eql(u8, row.transport_state, device.state_checking)) continue;
                    row.transport_state = device.state_checking;
                },
                .done => {
                    ssh.apply(row, slot.result, .alias);
                    slot.phase = .applied;
                },
            }
            changed = true;
        }
        return changed;
    }

    /// Whether the row at `index` has a check requested and not yet folded in.
    pub fn busy(self: *Checks, index: usize) bool {
        const slot = self.slotFor(index) orelse return false;
        return switch (self.phaseOf(slot)) {
            .idle, .applied => false,
            .queued, .running, .done => true,
        };
    }

    /// Check the rows at `indices` and wait for them: the scripted paths
    /// (`zzzbench devices`, `--devices`), which have no list to keep live.
    pub fn runNow(self: *Checks, candidates: []device.Candidate, indices: []const usize) void {
        for (indices) |index| {
            const slot = self.unasked(index) orelse continue;
            _ = self.hire();
            self.enqueue(candidates, slot);
        }
        // No thread to be had, so nobody else takes from the queue: this
        // one asks, host by host.
        if (self.thread_count == 0) while (self.taken < self.queued) self.check(self.take() orelse break);
        for (indices) |index| self.waitFor(self.slotFor(index) orelse continue);
        _ = self.apply(candidates);
    }

    fn waitFor(self: *Checks, slot: *const Slot) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (slot.phase == .queued or slot.phase == .running) self.answer_waits.waitUncancelable(self.io, &self.mutex);
    }

    /// Drop every check still queued, interrupt those running and wait for
    /// them. Their rows go back to `unchecked`, and no check starts again.
    pub fn finish(self: *Checks, candidates: []device.Candidate) void {
        {
            // Under the mutex: a worker is either before its look at `stop`
            // or already waiting to be woken.
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stop.store(true, .release);
            self.work_waits.broadcast(self.io);
        }
        for (self.threads[0..self.thread_count]) |thread| thread.join();
        self.thread_count = 0;
        // The workers are gone: the queue is this thread's alone.
        for (self.queue[self.taken..self.queued]) |slot| {
            slot.phase = .idle;
            candidates[slot.index].transport_state = device.state_unchecked;
        }
        self.queued = self.taken;
        _ = self.apply(candidates);
    }
};

test "only SSH config rows that ssh reaches by itself get a check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const candidates = [_]device.Candidate{
        .{ .platform = .host, .id = "localhost", .name = "Mac", .transport = "local" },
        .{ .platform = .linux, .id = "ssh:pi", .name = "pi", .transport = "ssh", .transport_state = "ready" },
        .{ .platform = .linux, .id = "ssh:nas", .name = "nas", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config },
        .{ .platform = .linux, .id = "ssh:orb", .name = "orb", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config, .route = .command },
        .{ .platform = .linux, .id = "ssh:example", .name = "example", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config, .route = .jump },
    };
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    try std.testing.expectEqual(@as(usize, 2), checks.slots.len);
    try std.testing.expectEqualStrings("nas", checks.slots[0].host);
    try std.testing.expectEqualStrings("example", checks.slots[1].host);
    try std.testing.expect(!checks.busy(2));
}

fn fakeSsh(dir: std.testing.TmpDir, body: []const u8) ![:0]const u8 {
    const io = std.testing.io;
    const file = try dir.dir.createFile(io, "ssh", .{ .permissions = .fromMode(0o700) });
    try file.writeStreamingAll(io, body);
    file.close(io);
    return dir.dir.realPathFileAlloc(io, "ssh", std.testing.allocator);
}

test "a host that answers becomes ready, keeping the alias it was listed under" {
    const ssh_store = @import("../ssh_store.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try fakeSsh(tmp, "#!/bin/sh\nprintf '" ++ ssh_store.marker ++ "\\nRaspberry Pi 5 Model B\\nraspberrypi,5-model-b brcm,bcm2712\\naarch64\\nexample\\nLinux\\n'\n");
    defer std.testing.allocator.free(path);
    ssh_transport.setIo(std.testing.io);
    ssh_transport.setClient(.{ .path = path, .failure = null });
    defer ssh_transport.setClient(.{});
    var candidates = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:example-pi", .name = "example-pi", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config, .address = "pi@example:22" },
    };
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.runNow(&candidates, &.{0});
    try std.testing.expectEqualStrings("ready", candidates[0].transport_state);
    try std.testing.expectEqualStrings("example-pi", candidates[0].name);
    try std.testing.expectEqualStrings("BCM2712", candidates[0].soc);
    try std.testing.expectEqualStrings("Raspberry Pi 5 Model B", candidates[0].detail);
    try std.testing.expect(candidates[0].selectable and !checks.busy(0));
}

test "closing the picker interrupts a check that is still waiting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try fakeSsh(tmp, "#!/bin/sh\nexec sleep 30\n");
    defer std.testing.allocator.free(path);
    ssh_transport.setIo(std.testing.io);
    ssh_transport.setClient(.{ .path = path, .failure = null });
    defer ssh_transport.setClient(.{});
    var candidates = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:slow", .name = "slow", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config },
    };
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    checks.startAll(&candidates);
    try std.testing.expectEqualStrings(device.state_checking, candidates[0].transport_state);
    try std.testing.expect(checks.busy(0));
    const process = @import("../process.zig");
    const started = process.now();
    checks.finish(&candidates);
    try std.testing.expect(process.now() - started < 3 * std.time.ns_per_s);
    try std.testing.expectEqualStrings(device.state_unchecked, candidates[0].transport_state);
    try std.testing.expect(candidates[0].selectable);
}

test "a check that runs out of memory leaves its host unchecked, not refused" {
    const failing_io = @import("../failing_io.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ssh_transport.setClient(.{ .path = "/usr/bin/ssh", .failure = null });
    defer ssh_transport.setClient(.{});
    var candidates = [_]device.Candidate{
        .{ .platform = .linux, .id = "ssh:example-pi", .name = "example-pi", .transport = "ssh", .transport_state = device.state_unchecked, .source = .ssh_config },
    };
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), failing_io.spawn(error.OutOfMemory), &candidates);
    defer checks.finish(&candidates);
    checks.runNow(&candidates, &.{0});
    try std.testing.expect(candidates[0].unchecked() and candidates[0].selectable);
}

/// Twenty SSH config rows and the crowd that answers for their hosts.
const Twenty = struct {
    const count = 20;
    const names = [count][]const u8{
        "ssh:pi-0",  "ssh:pi-1",  "ssh:pi-2",  "ssh:pi-3",  "ssh:pi-4",  "ssh:pi-5",  "ssh:pi-6",  "ssh:pi-7",  "ssh:pi-8",  "ssh:pi-9",
        "ssh:pi-10", "ssh:pi-11", "ssh:pi-12", "ssh:pi-13", "ssh:pi-14", "ssh:pi-15", "ssh:pi-16", "ssh:pi-17", "ssh:pi-18", "ssh:pi-19",
    };
    const every: [count]usize = blk: {
        var indices: [count]usize = undefined;
        for (&indices, 0..) |*index, i| index.* = i;
        break :blk indices;
    };

    var crowd: workers.TestCrowd = undefined;

    fn rows() [count]device.Candidate {
        crowd = .{ .io = std.testing.io, .expected = count };
        var candidates: [count]device.Candidate = undefined;
        for (&candidates, names) |*candidate, id| candidate.* = .{
            .platform = .linux,
            .id = id,
            .name = ssh.hostOf(id),
            .transport = "ssh",
            .transport_state = device.state_unchecked,
            .source = .ssh_config,
        };
        return candidates;
    }

    /// Stands in for `ssh.check`: the host's SoC is its own name.
    fn ask(_: std.mem.Allocator, _: std.mem.Allocator, _: std.Io, host: []const u8, limits: ssh_transport.Limits) error{ OutOfMemory, Canceled }!ssh.Check {
        crowd.visit(host, limits) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.Interrupted => .{ .state = device.state_unchecked, .selectable = true },
            error.Timeout => .{ .state = "unreachable" },
        };
        return .{ .state = "ready", .selectable = true, .soc = host };
    }

    fn rowOf(host: []const u8) usize {
        for (names, 0..) |id, index| {
            if (std.mem.eql(u8, ssh.hostOf(id), host)) return index;
        }
        unreachable;
    }

    fn refuseThread(_: *Checks) std.Thread.SpawnError!std.Thread {
        return error.ThreadQuotaExceeded;
    }

    fn countIn(candidates: []const device.Candidate, state: []const u8) usize {
        var found: usize = 0;
        for (candidates) |candidate| found += @intFromBool(std.mem.eql(u8, candidate.transport_state, state));
        return found;
    }

    fn expectAllAnswered(candidates: []const device.Candidate) !void {
        for (candidates, names) |candidate, id| {
            try std.testing.expectEqualStrings(id, candidate.id);
            try std.testing.expectEqualStrings("ready", candidate.transport_state);
            try std.testing.expectEqualStrings(ssh.hostOf(id), candidate.soc);
        }
    }
};

test "twenty rows are asked eight at a time, in the order they were requested" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    Twenty.crowd.passes = 0;
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Twenty.ask;
    // From the last row to the first: the queue follows requests, not rows.
    for (0..Twenty.count) |i| checks.start(&candidates, Twenty.count - 1 - i);
    try std.testing.expectEqual(@as(usize, 8), Twenty.countIn(&candidates, device.state_checking));
    try std.testing.expectEqual(@as(usize, 12), Twenty.countIn(&candidates, device.state_queued));
    for (candidates[0..12]) |candidate| try std.testing.expectEqualStrings(device.state_queued, candidate.transport_state);
    for (0..Twenty.count) |index| try std.testing.expect(checks.busy(index) and candidates[index].unchecked());

    // One answer makes room for one more host. The first eight arrive in any
    // order, and the last of them to do so is the one that answers.
    try Twenty.crowd.waitArrived(8);
    const answered = Twenty.rowOf(Twenty.crowd.names[7]);
    try std.testing.expect(answered >= 12);
    Twenty.crowd.allow(1);
    try Twenty.crowd.waitArrived(9);
    try std.testing.expect(checks.apply(&candidates));
    try std.testing.expectEqualStrings("ready", candidates[answered].transport_state);
    try std.testing.expectEqualStrings(device.state_checking, candidates[11].transport_state);
    try std.testing.expectEqual(@as(usize, 11), Twenty.countIn(&candidates, device.state_queued));
    try std.testing.expect(!checks.busy(answered) and checks.busy(11) and checks.busy(0));
    try std.testing.expect(!checks.apply(&candidates));

    Twenty.crowd.allow(Twenty.count);
    checks.runNow(&candidates, &Twenty.every);
    try std.testing.expectEqual(@as(usize, 8), Twenty.crowd.most_present);
    // Each host has answered into its own row.
    try Twenty.expectAllAnswered(&candidates);
    for (Twenty.crowd.names[8..Twenty.count], 0..) |host, i| {
        try std.testing.expectEqualStrings(ssh.hostOf(Twenty.names[11 - i]), host);
    }
    for (0..Twenty.count) |index| try std.testing.expect(!checks.busy(index));
}

test "a queued row can be moved ahead of the others, which keep their order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    Twenty.crowd.passes = 0;
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Twenty.ask;
    checks.askNext(4);
    checks.startAll(&candidates);
    try Twenty.crowd.waitArrived(8);
    checks.askNext(19);
    checks.askNext(12);
    // The first in the queue, one being asked, and one without a check.
    checks.askNext(12);
    checks.askNext(0);
    checks.askNext(Twenty.count);
    Twenty.crowd.allow(Twenty.count);
    checks.runNow(&candidates, &Twenty.every);
    try Twenty.expectAllAnswered(&candidates);
    for ([_]usize{ 12, 19, 8, 9, 10, 11, 13, 14, 15, 16, 17, 18 }, Twenty.crowd.names[8..Twenty.count]) |row, host| {
        try std.testing.expectEqual(row, Twenty.rowOf(host));
    }
}

test "a scripted check of more rows than workers completes every one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Twenty.ask;
    checks.runNow(&candidates, &Twenty.every);
    try std.testing.expectEqual(@as(usize, 8), Twenty.crowd.most_present);
    try Twenty.expectAllAnswered(&candidates);
}

test "closing the picker drops queued hosts unasked and leaves their rows unchecked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    Twenty.crowd.passes = 0;
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    checks.ask = Twenty.ask;
    checks.startAll(&candidates);
    try Twenty.crowd.waitArrived(8);
    checks.finish(&candidates);
    try std.testing.expectEqual(@as(usize, 8), Twenty.crowd.arrived);
    for (&candidates, 0..) |candidate, index| {
        try std.testing.expectEqualStrings(device.state_unchecked, candidate.transport_state);
        try std.testing.expect(candidate.selectable and !checks.busy(index));
    }
    // Closed is closed: nothing starts again, and closing twice is fine.
    checks.start(&candidates, 0);
    checks.runNow(&candidates, &Twenty.every);
    checks.finish(&candidates);
    try std.testing.expectEqual(@as(usize, 20), Twenty.countIn(&candidates, device.state_unchecked));
    try std.testing.expectEqual(@as(usize, 8), Twenty.crowd.arrived);
}

test "a machine out of threads leaves a row to be asked again, and a scripted check asks without one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Twenty.ask;
    checks.spawn = Twenty.refuseThread;
    checks.start(&candidates, 3);
    try std.testing.expectEqualStrings(device.state_unchecked, candidates[3].transport_state);
    try std.testing.expect(!checks.busy(3) and candidates[3].selectable);
    // Alone on this thread, each host answers before the next is asked.
    Twenty.crowd.expected = 1;
    checks.runNow(&candidates, &Twenty.every);
    try std.testing.expectEqual(@as(usize, 1), Twenty.crowd.most_present);
    try Twenty.expectAllAnswered(&candidates);
}

test "the workers a machine has threads for serve every row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates = Twenty.rows();
    var checks = try Checks.init(std.testing.allocator, arena.allocator(), std.testing.io, &candidates);
    defer checks.finish(&candidates);
    checks.ask = Twenty.ask;
    checks.spawn = struct {
        fn threeAtMost(self: *Checks) std.Thread.SpawnError!std.Thread {
            return if (self.thread_count < 3) Checks.spawnWorker(self) else error.ThreadQuotaExceeded;
        }
    }.threeAtMost;
    Twenty.crowd.expected = 3;
    checks.runNow(&candidates, &Twenty.every);
    try std.testing.expectEqual(@as(usize, 3), Twenty.crowd.most_present);
    try Twenty.expectAllAnswered(&candidates);
}

fn initChecks(arena: std.mem.Allocator, candidates: []const device.Candidate) !void {
    const checks = try Checks.init(std.testing.allocator, arena, std.testing.io, candidates);
    try std.testing.expectEqual(checks.slots.len, checks.queue.len);
}

test "checks that cannot be set up for want of memory are not no checks" {
    const failing_allocator = @import("../failing_allocator.zig");
    const candidates = Twenty.rows();
    try failing_allocator.checkEachInArena(initChecks, .{@as([]const device.Candidate, &candidates)});
}
