//! Runs a comparison's repetitions on a probe, one at a time.

const exec_client = @import("../exec_client.zig");
const tty = @import("../tty.zig");
const run = @import("run.zig");

/// Runs one repetition on the probe. Each has a run ID of its own, so a late
/// frame of a cancelled one is not taken for the next one's.
pub const ProbeTransport = struct {
    connection: *exec_client.Connection,
    run_id: u64,
    telemetry_available: bool = true,
    /// Says why a run is waiting for the device. The live view leaves it
    /// unset: its row already shows the run as started and unfinished.
    busy_notice: ?exec_client.Wait.Notice = null,
    /// Time this comparison has waited for the device so far, the digests
    /// included: one limit for the whole comparison.
    busy_waited_ms: u64 = 0,
    /// The live view's `q`, so a stopped comparison stops waiting.
    busy_stop: ?exec_client.Wait.Stop = null,

    pub fn transport(self: *ProbeTransport) run.Transport {
        return .{ .context = self, .execute = execute };
    }

    fn execute(
        context: *anyopaque,
        invocation: run.Invocation,
        sink: exec_client.Sink,
    ) anyerror!exec_client.Outcome {
        const self: *ProbeTransport = @ptrCast(@alignCast(context));
        self.run_id += 1;
        return exec_client.runWhenFree(self.connection, .{
            .run_id = self.run_id,
            .timeout_ms = invocation.timeout_ms,
            .argv = invocation.argv,
            .environment = invocation.environment,
            // The probe ends a slow run. This is for a probe that has stopped
            // answering.
            .client_deadline_ms = invocation.timeout_ms + 30_000,
            // Version-3 probes ignore this reserved request bit; their
            // outcome keeps metrics null. New probes emit an extra frame.
            .metrics = true,
            .telemetry_available = self.telemetry_available,
        }, sink, .{ .notice = self.busy_notice, .waited_ms = &self.busy_waited_ms, .stop = self.busy_stop });
    }

    /// Says each wait on stderr, in one line. `label`, the device's name, must
    /// outlive the comparison.
    pub fn waitingNotice(label: *const []const u8) exec_client.Wait.Notice {
        return .{ .context = @ptrCast(@constCast(label)), .waiting = printWaiting };
    }

    fn printWaiting(context: *anyopaque, wait: exec_client.Wait) void {
        const label: *const []const u8 = @ptrCast(@alignCast(context));
        tty.diag(
            "zzzbench compare: {f} is running another bench's measurement; asking again every {d} s for up to {d} min\n",
            .{ tty.safe(label.*), wait.retry_ms / 1000, wait.limit_ms / 60_000 },
        );
    }
};
