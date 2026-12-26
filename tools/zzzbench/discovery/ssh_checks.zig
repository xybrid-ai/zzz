//! Identity checks of SSH config hosts while a picker shows them: one
//! thread per host, so a host that is down costs its own row eight seconds
//! and nothing else, and the list stays live while they run.
//!
//! A check never writes to the rows the picker draws. It fills its own
//! slot, and `apply`, called from the picker's loop, folds finished slots
//! into the rows; the picker thread is the only one that touches a row.
//! `finish` interrupts what is still running and waits for it, so no
//! thread outlives the rows, the arena or the session it reports into.

const std = @import("std");

const device = @import("device.zig");
const ssh = @import("ssh.zig");

pub const Checks = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    slots: []Slot,
    /// Set by `finish`: running checks end within about 100 ms.
    stop: std.atomic.Value(bool) = .init(false),

    const idle: u8 = 0;
    const running: u8 = 1;
    const done: u8 = 2;
    const applied: u8 = 3;

    const Slot = struct {
        /// The row this slot checks, by index into the picker's rows.
        index: usize,
        host: []const u8,
        phase: std.atomic.Value(u8) = .init(idle),
        result: ssh.Check = .{ .state = device.state_unchecked },
        thread: ?std.Thread = null,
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
        return .{ .gpa = gpa, .arena = arena, .io = io, .slots = slots };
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

    /// Start checking the row at `index`, unless it has no slot or its
    /// check has already started.
    pub fn start(self: *Checks, candidates: []device.Candidate, index: usize) void {
        const slot = self.slotFor(index) orelse return;
        if (slot.phase.load(.acquire) != idle or self.stop.load(.acquire)) return;
        slot.phase.store(running, .release);
        slot.thread = std.Thread.spawn(.{}, work, .{ self, slot }) catch {
            slot.phase.store(idle, .release);
            return;
        };
        candidates[index].transport_state = device.state_checking;
    }

    pub fn startAll(self: *Checks, candidates: []device.Candidate) void {
        for (self.slots) |slot| self.start(candidates, slot.index);
    }

    fn work(self: *Checks, slot: *Slot) void {
        slot.result = ssh.check(self.gpa, self.arena, self.io, slot.host, .{ .interrupted = &self.stop }) catch
            // Nothing was learned about the host: launching it asks it again.
            .{ .state = device.state_unchecked, .selectable = true };
        slot.phase.store(done, .release);
    }

    /// Fold finished checks into their rows. True when a row changed.
    pub fn apply(self: *Checks, candidates: []device.Candidate) bool {
        var changed = false;
        for (self.slots) |*slot| {
            if (slot.phase.load(.acquire) != done) continue;
            if (slot.thread) |thread| thread.join();
            slot.thread = null;
            ssh.apply(&candidates[slot.index], slot.result, .alias);
            slot.phase.store(applied, .release);
            changed = true;
        }
        return changed;
    }

    /// Whether the row at `index` has a check started and not yet folded in.
    pub fn busy(self: *Checks, index: usize) bool {
        const slot = self.slotFor(index) orelse return false;
        const phase = slot.phase.load(.acquire);
        return phase == running or phase == done;
    }

    /// Check the rows at `indices` and wait for them: the scripted paths
    /// (`zzzbench devices`, `--devices`), which have no list to keep live.
    pub fn runNow(self: *Checks, candidates: []device.Candidate, indices: []const usize) void {
        for (indices) |index| self.start(candidates, index);
        for (indices) |index| {
            const slot = self.slotFor(index) orelse continue;
            if (slot.thread) |thread| thread.join();
            slot.thread = null;
        }
        _ = self.apply(candidates);
    }

    /// Interrupt every check still running and wait for it. Rows of
    /// interrupted checks go back to `unchecked`.
    pub fn finish(self: *Checks, candidates: []device.Candidate) void {
        self.stop.store(true, .release);
        for (self.slots) |*slot| {
            if (slot.thread) |thread| thread.join();
            slot.thread = null;
        }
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
    const ssh_transport = @import("../ssh_transport.zig");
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
    const ssh_transport = @import("../ssh_transport.zig");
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
    const ssh_process = @import("../ssh_process.zig");
    const started = ssh_process.now();
    checks.finish(&candidates);
    try std.testing.expect(ssh_process.now() - started < 3 * std.time.ns_per_s);
    try std.testing.expectEqualStrings(device.state_unchecked, candidates[0].transport_state);
    try std.testing.expect(candidates[0].selectable);
}

test "a check that runs out of memory leaves its host unchecked, not refused" {
    const ssh_transport = @import("../ssh_transport.zig");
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
