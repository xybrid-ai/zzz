//! Wire protocol shared between zzzprobe (telemetry source) and
//! zzzbench (TUI client).
//!
//! Frames are length-prefixed little-endian. The probe pushes one
//! frame per sample tick; the bench pulls them as fast as the socket
//! delivers. No request/response — the probe is a fire-hose.
//!
//! Most frames are fixed-size structs, so a reader can `@bitCast`
//! without a parser. `TokenText` is the exception and the reason
//! `frameSpan` takes a buffer rather than a magic: generated text has
//! no fixed length. It stays cheap for the readers by padding its
//! payload to keep the next frame 8-aligned, and by treating an
//! over-long length as a desync rather than an allocation — so every
//! reader can still hold any legal frame in a fixed
//! `max_frame_bytes` buffer.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    // Fixed-size frames are reinterpreted in place (`@bitCast`, `@ptrCast`), so
    // the native byte order is the wire byte order. Every supported
    // host and device is little-endian; a big-endian port needs explicit
    // byte swapping first.
    if (builtin.cpu.arch.endian() != .little) @compileError("proto frames require a little-endian target");
}

pub const magic: u32 = 0x7A7A_7A50; // "zzzP" — TelemetryFrame
pub const version: u16 = 1;
/// Capability level carried in Hello. Zero means the probe supports only
/// fixed-size run requests.
pub const protocol_version: u8 = 3;

/// Lowest `Hello.proto_version` that understands `RunSpec`. Gates test
/// against this, never against `protocol_version` — bumping the level
/// for some later addition must not retroactively disqualify probes
/// that handle run specs perfectly well.
pub const run_spec_min_version: u8 = 1;

/// Lowest `Hello.proto_version` that honours `RunSpec.kernel`.
///
/// A version-1 probe reads that offset as reserved and starts the
/// engine on `auto` regardless — while the dashboard, having asked for
/// `sdot`, would label the run `sdot`. A mislabelled A/B is worse than
/// no A/B, so a pinned kernel needs its own capability level rather
/// than riding the one that gates ordinary run parameters.
pub const kernel_pin_min_version: u8 = 2;
pub const exec_min_version: u8 = 3;
pub const capability_exec: u8 = 1 << 0;
pub const capability_exec_metrics: u8 = 1 << 1;
/// The probe reports device conditions in its telemetry (`linux_flag_*`:
/// firmware throttle state, swap) and sends a frame just before an exec
/// child starts and just before its end is reported. A bench judges a
/// run's conditions only on a probe that says so; an older one is left
/// unjudged rather than passed as clean.
pub const capability_device_conditions: u8 = 1 << 2;
/// The probe ends a session whose bench has gone quiet, once that bench
/// has sent a `Heartbeat`. A bench sends them only to a probe that says
/// so: an older probe reads the frame as a desync and drops the session.
pub const capability_heartbeat: u8 = 1 << 3;

/// `Hello.platform`: which operating system the probe runs on, so the
/// bench resolves the right remote paths. "linux sysfs" telemetry alone
/// cannot tell an Android phone from a Raspberry Pi. Zero is a probe that
/// predates the field: the bench keeps its old inference for it.
pub const platform_unknown: u8 = 0;
pub const platform_android: u8 = 1;
pub const platform_linux: u8 = 2;
pub const platform_darwin: u8 = 3;

/// `Hello.source` of a Mac probe that samples its Mac: per-core load and
/// memory from the Mach host statistics, the thermal state from the
/// thermal pressure level. A Mac probe from before it sampled anything
/// says "synthetic", and its frames are placeholders.
pub const source_darwin = "darwin sysctl";

pub const hello_magic: u32 = 0x7A7A_7A48; // "zzzH" — Hello
pub const hardware_info_magic: u32 = 0x7A7A_7A49; // "zzzI" — HardwareInfo
pub const hardware_info_request_magic: u32 = 0x7A7A_7A4A; // "zzzJ" — HardwareInfoRequest
pub const engine_report_magic: u32 = 0x7A7A_7A52; // "zzzR" — EngineReport
pub const run_request_magic: u32 = 0x7A7A_7A51; // "zzzQ" — RunRequest
pub const token_text_magic: u32 = 0x7A7A_7A54; // "zzzT" — TokenText
pub const run_spec_magic: u32 = 0x7A7A_7A53; // "zzzS" — RunSpec
pub const exec_request_magic: u32 = 0x7A7A_7A45; // "zzzE" — ExecRequest
pub const raw_output_magic: u32 = 0x7A7A_7A4F; // "zzzO" — RawOutput
pub const exec_event_magic: u32 = 0x7A7A_7A56; // "zzzV" — ExecEvent
pub const exec_cancel_magic: u32 = 0x7A7A_7A43; // "zzzC" — ExecCancel
pub const exec_metrics_magic: u32 = 0x7A7A_7A4D; // "zzzM" — ExecMetrics (requested only)
pub const heartbeat_magic: u32 = 0x7A7A_7A4B; // "zzzK" — Heartbeat

/// Bits in `RunRequest.flags`. A probe ignores unsupported bits, and the
/// bench sets only bits it needs. Optional frames require an explicit request.
pub const run_flag_want_text: u32 = 1 << 0;

pub const ios_battery_pct_unavailable: u8 = std.math.maxInt(u8);
pub const ios_flag_low_power_mode: u8 = 1 << 0;

/// `TelemetryFrame.firmware_throttle`: a Raspberry Pi firmware's own
/// throttle state (`vcgencmd get_throttled`) in one byte. The low nibble
/// is what holds now; the high nibble is the same four conditions since
/// boot, the firmware's bits 16-19.
pub const firmware_under_voltage: u8 = 1 << 0;
pub const firmware_arm_capped: u8 = 1 << 1;
pub const firmware_throttled: u8 = 1 << 2;
pub const firmware_soft_temp_limit: u8 = 1 << 3;
pub const firmware_now_mask: u8 = 0x0f;
pub const firmware_since_boot_shift = 4;

/// The firmware's `get_throttled` word, packed as `firmware_throttle`.
pub fn packFirmwareThrottle(word: u32) u8 {
    const now: u8 = @intCast(word & 0xf);
    const since_boot: u8 = @intCast((word >> 16) & 0xf);
    return now | (since_boot << firmware_since_boot_shift);
}

/// Bits in `TelemetryFrame.linux_flags`. Each marks a reading as real. A
/// probe that predates them, or a device without the source, leaves the
/// bit clear, and the value reads as unknown rather than as zero.
pub const linux_flag_firmware_sampled: u8 = 1 << 0;
/// The device has the firmware interface but this user cannot open it
/// (not in `video`): its throttle state is unknown, not clean.
pub const linux_flag_firmware_unreadable: u8 = 1 << 1;
pub const linux_flag_swap_sampled: u8 = 1 << 2;
/// Pages were swapped out since the previous frame: memory pressure now.
pub const linux_flag_swapped_out: u8 = 1 << 3;
/// Pages were swapped in since the previous frame: often only pages an
/// earlier pressure pushed out, coming back as idle processes wake.
pub const linux_flag_swapped_in: u8 = 1 << 4;
/// The firmware interface is open, but this frame's read of it failed:
/// the throttle state at this sample is unknown, not clean.
pub const linux_flag_firmware_read_failed: u8 = 1 << 5;
pub const hardware_info_flag_gpu_name_read: u32 = 1 << 0;
pub const hardware_info_flag_soc_inferred: u32 = 1 << 1;
pub const hardware_info_flag_npu_unavailable: u32 = 1 << 2;

pub const IosPowerState = enum(u8) {
    unknown = 0,
    unplugged = 1,
    charging = 2,
    full = 3,
};

pub const IosThermalState = enum(u8) {
    unknown = 0,
    nominal = 1,
    fair = 2,
    serious = 3,
    critical = 4,
};

/// Sent once at the head of every connection, before the telemetry
/// stream. Carries metadata that doesn't change per-tick (device
/// model, SoC name, sampling source). Bench reads exactly one Hello,
/// then enters the frame-read loop.
///
/// Strings are fixed-size, null-padded UTF-8. A trailing 0x00 marks
/// end-of-string; if the buffer is fully used the entire field is
/// the value (no terminator required). Sized generously so we don't
/// have to bump the protocol when SoC names get longer.
pub const Hello = extern struct {
    magic: u32 = hello_magic,
    version: u16 = 1,
    _pad0: u16 = 0,

    /// e.g. "Pixel 8", "Mac", "Raspberry Pi 5"
    device_name: [32]u8 = @splat(0),
    /// e.g. "Tensor G3", "Apple M3", "BCM2712"
    soc_name: [32]u8 = @splat(0),
    /// "linux sysfs", "ios network", `source_darwin`, or "synthetic" for a
    /// probe whose frames are placeholders.
    source: [16]u8 = @splat(0),

    /// 1 if this probe was started with --engine + --model and can
    /// service a RunRequest by spawning the engine locally; 0 if it's
    /// telemetry-only. The bench reads this to decide whether to
    /// broadcast `r` keypresses to this peer (and whether to expect
    /// EngineReport frames interleaved on the socket).
    has_engine: u8 = 0,

    /// Derived from the probe's --model PATH (basename, with .gguf and
    /// known quant suffixes stripped) or set explicitly via --name FOO.
    /// Empty when the probe runs telemetry-only. The bench reads this
    /// for the title bar so the model label follows the device that
    /// actually has the file, not whatever the bench operator typed.
    model_name: [32]u8 = @splat(0),

    /// Zero means the probe supports only fixed-size run requests. Its
    /// position preserves the version-1 Hello frame layout.
    proto_version: u8 = protocol_version,

    /// CPU cores this device has, and how many of them are *not* in
    /// its slowest cluster. Zero means the probe could not tell (the
    /// synthetic macOS path, or a probe without core-count data), and
    /// the bench keeps its own default.
    ///
    /// `perf_cores`, not `total_cores`, is the thread count worth
    /// defaulting to. A Tensor G3 is 1 prime + 4 big + 4 little, and
    /// asking for all 9 spills past the 5 that matter and suppresses
    /// core pinning — measured at ~2.66x slower. A Snapdragon 8 Elite
    /// has no little cluster at all, so both figures are 8 there.
    total_cores: u8 = 0,
    perf_cores: u8 = 0,
    /// Opt-in capabilities. Zero means no optional capabilities are advertised.
    capabilities: u8 = 0,
    /// One of the `platform_*` values. Carved from what was trailing
    /// padding, so the frame stays 128 bytes and an older bench, which
    /// never read those bytes, is unaffected.
    platform: u8 = platform_unknown,
    _pad1: [2]u8 = @splat(0),

    pub fn nameSlice(buf: *const [32]u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        return buf[0..end];
    }
    pub fn sourceSlice(buf: *const [16]u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        return buf[0..end];
    }
};

comptime {
    std.debug.assert(@sizeOf(Hello) == 128);
    // Every pre-existing field keeps its offset; `platform` sits in the
    // first byte of the old three-byte tail.
    std.debug.assert(@offsetOf(Hello, "proto_version") == 121);
    std.debug.assert(@offsetOf(Hello, "capabilities") == 124);
    std.debug.assert(@offsetOf(Hello, "platform") == 125);
}

/// Optional probe metadata sent immediately after Hello by probes
/// that can discover stable hardware names. Benches treat its absence
/// as normal and fall back to Hello.soc_name.
pub const HardwareInfo = extern struct {
    magic: u32 = hardware_info_magic,
    version: u16 = 1,
    _pad0: u16 = 0,

    /// OS product identifier, e.g. "iPhone15,2".
    machine: [16]u8 = @splat(0),
    /// SoC marketing name when known. May be inferred from machine.
    soc_name: [32]u8 = @splat(0),
    /// Metal device name, when MTLCreateSystemDefaultDevice reports one.
    gpu_name: [32]u8 = @splat(0),
    /// NPU/ANE identity when a supported source exists; empty otherwise.
    npu_name: [32]u8 = @splat(0),
    /// hardware_info_flag_* bitset describing source/availability.
    flags: u32 = 0,
    _pad1: [4]u8 = @splat(0),

    pub fn machineSlice(buf: *const [16]u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        return buf[0..end];
    }

    pub fn nameSlice(buf: *const [32]u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        return buf[0..end];
    }
};

comptime {
    std.debug.assert(@sizeOf(HardwareInfo) == 128);
}

/// Streamed to stdout by `zzz bench-run` when `--report-binary` is set.
/// The bench spawns the engine, captures its stdout pipe, and reads one EngineReport
/// per emit. Fixed-size so the bench can `@bitCast` without a
/// parser, same pattern as TelemetryFrame.
///
/// Phases:
///   0   prefill in progress
///   1   decode in progress
///   2   done — final report; engine is about to exit
pub const EngineReport = extern struct {
    magic: u32 = engine_report_magic,
    version: u16 = 1,
    phase: u8 = 0,
    _pad0: u8 = 0,

    /// Nanoseconds since the engine process started.
    ts_ns: u64,

    /// 0..tokens_total during decode; 0 during prefill.
    token_index: u32,
    /// Total decode tokens this run will produce. 0 during prefill.
    tokens_total: u32,

    /// Running average tok/s for the current phase. Updated every
    /// emit so the bench sparkline animates as the run progresses.
    decode_tok_s: f32,
    /// Final prefill tok/s, set once when prefill completes; 0 before.
    prefill_tok_s: f32,

    _pad1: [32]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(EngineReport) == 64);
}

/// Sent bench → probe to opt into the optional HardwareInfo metadata
/// frame. Probes emit HardwareInfo only after this request, so a reader
/// never receives a HardwareInfo frame it did not ask for.
pub const HardwareInfoRequest = extern struct {
    magic: u32 = hardware_info_request_magic,
    version: u16 = 1,
    _pad0: u16 = 0,
    _reserved: [24]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(HardwareInfoRequest) == 32);
}

/// Sent bench → probe: the bench is still there. A probe advertising
/// `capability_heartbeat` that has had one ends the session after
/// `idle_timeout_ms` with nothing at all from the bench, taking the run
/// with it, so a bench that vanished — a laptop asleep, a dropped network,
/// a stopped process — does not leave a benchmark going on a device nobody is
/// reading. A session's end of input says the same thing faster; this is
/// for the bench that goes quiet without one, which an SSH server notices
/// only when TCP gives up, minutes later.
pub const Heartbeat = extern struct {
    magic: u32 = heartbeat_magic,
    version: u16 = 1,
    _pad0: u16 = 0,
    /// How long the probe may hear nothing from the bench. The probe
    /// clamps it (`heartbeat_idle_min_ms`, `heartbeat_idle_max_ms`).
    idle_timeout_ms: u32,
    _reserved: u32 = 0,
};

/// A probe will not end a session sooner than this, whatever a bench
/// asks: a Wi-Fi hiccup should not cost a run.
pub const heartbeat_idle_min_ms: u32 = 2_000;
pub const heartbeat_idle_max_ms: u32 = 10 * 60 * 1000;

comptime {
    std.debug.assert(@sizeOf(Heartbeat) == 16);
}

/// Sent bench → probe to ask the probe to spawn its configured
/// engine subprocess. The probe replies by interleaving EngineReport
/// frames onto the same TCP stream as TelemetryFrame; the bench
/// dispatches by leading magic. RunRequest is fixed-size so the
/// probe can `@bitCast` without a parser, same as the other frames.
///
/// Reserved bytes leave room for future per-run parameters (token
/// budget, model selection if a probe ever carries multiple) without
/// bumping the version. A probe with has_engine=0 must drop any
/// RunRequest it receives — the bench gates on the Hello flag, but
/// don't trust client behavior.
pub const RunRequest = extern struct {
    magic: u32 = run_request_magic,
    version: u16 = 1,
    _pad0: u16 = 0,
    /// `run_flag_*` bitset. Unsupported flags are treated as reserved
    /// bytes and do not change the request's meaning.
    flags: u32 = 0,
    _reserved: [20]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(RunRequest) == 32);
}

/// Variable-length bench → probe request. The payload is model bytes followed
/// by prompt bytes and 8-byte alignment padding. `run_now=0` changes the
/// selected model and returns an updated Hello; `run_now=1` also starts it.
pub const RunSpec = extern struct {
    pub const header_bytes: usize = 32;
    pub const max_model_path: usize = 1024;
    pub const max_prompt: usize = 512;
    pub const max_payload: usize = max_model_path + max_prompt;
    pub const flag_run_now: u16 = 1 << 0;
    pub const flag_want_text: u16 = 1 << 1;

    magic: u32 = run_spec_magic,
    version: u16 = 1,
    flags: u16 = 0,
    byte_len: u32 = 0,
    threads: u32 = 4,
    n_prompt: u32 = 16,
    n_generate: u32 = 32,
    model_len: u16 = 0,
    prompt_len: u16 = 0,
    /// Q4_0 GEMV dispatcher, as `run_policy.Kernel`'s tag. Zero selects
    /// `auto` when the sender leaves this optional field unset.
    kernel: u8 = 0,
    _reserved: [3]u8 = @splat(0),

    pub const Values = struct {
        model: []const u8,
        prompt: []const u8 = "",
        threads: u32 = 4,
        n_prompt: u32 = 16,
        n_generate: u32 = 32,
        kernel: u8 = 0,
        run_now: bool = false,
        want_text: bool = false,
    };

    pub fn payloadSpan(byte_len: u32) usize {
        return std.mem.alignForward(usize, byte_len, 8);
    }

    pub fn encode(buf: []u8, values: Values) ![]const u8 {
        if (values.model.len == 0 or values.model.len > max_model_path) return error.InvalidRunSpec;
        if (values.prompt.len > max_prompt) return error.InvalidRunSpec;
        if (values.threads == 0 or values.n_prompt == 0 or values.n_generate == 0) return error.InvalidRunSpec;
        const payload_len = values.model.len + values.prompt.len;
        const total = header_bytes + payloadSpan(@intCast(payload_len));
        if (buf.len < total) return error.NoSpaceLeft;

        const header = RunSpec{
            .flags = (if (values.run_now) flag_run_now else 0) |
                (if (values.want_text) flag_want_text else 0),
            .byte_len = @intCast(payload_len),
            .threads = values.threads,
            .n_prompt = values.n_prompt,
            .n_generate = values.n_generate,
            .model_len = @intCast(values.model.len),
            .prompt_len = @intCast(values.prompt.len),
            .kernel = values.kernel,
        };
        const header_data: *const [header_bytes]u8 = @ptrCast(&header);
        @memcpy(buf[0..header_bytes], header_data);
        @memcpy(buf[header_bytes..][0..values.model.len], values.model);
        @memcpy(buf[header_bytes + values.model.len ..][0..values.prompt.len], values.prompt);
        @memset(buf[header_bytes + payload_len .. total], 0);
        return buf[0..total];
    }

    pub fn decode(frame: []const u8) !Values {
        if (frame.len < header_bytes) return error.InvalidRunSpec;
        if (std.mem.readInt(u32, frame[0..4], .little) != run_spec_magic) return error.InvalidRunSpec;
        if (std.mem.readInt(u16, frame[4..6], .little) != 1) return error.InvalidRunSpec;
        const byte_len = std.mem.readInt(u32, frame[8..12], .little);
        if (byte_len > max_payload) return error.InvalidRunSpec;
        const total = header_bytes + payloadSpan(byte_len);
        if (frame.len != total) return error.InvalidRunSpec;
        const model_len = std.mem.readInt(u16, frame[24..26], .little);
        const prompt_len = std.mem.readInt(u16, frame[26..28], .little);
        if (model_len == 0 or model_len > max_model_path or prompt_len > max_prompt) return error.InvalidRunSpec;
        if (@as(u32, model_len) + @as(u32, prompt_len) != byte_len) return error.InvalidRunSpec;
        const threads = std.mem.readInt(u32, frame[12..16], .little);
        const n_prompt = std.mem.readInt(u32, frame[16..20], .little);
        const n_generate = std.mem.readInt(u32, frame[20..24], .little);
        if (threads == 0 or n_prompt == 0 or n_generate == 0) return error.InvalidRunSpec;
        const flags = std.mem.readInt(u16, frame[6..8], .little);
        const payload = frame[header_bytes..][0..byte_len];
        return .{
            .model = payload[0..model_len],
            .prompt = payload[model_len..][0..prompt_len],
            .threads = threads,
            .n_prompt = n_prompt,
            .n_generate = n_generate,
            // Not validated: a bench newer than this probe may name a
            // kernel it has never heard of, and the reader turns an
            // unknown value into `auto` rather than refusing the frame.
            .kernel = frame[28],
            .run_now = flags & flag_run_now != 0,
            .want_text = flags & flag_want_text != 0,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(RunSpec) == RunSpec.header_bytes);
    std.debug.assert(@offsetOf(RunSpec, "byte_len") == 8);
    // `decode` reads this one by offset, like every other field.
    std.debug.assert(@offsetOf(RunSpec, "kernel") == 28);
}

/// Bounded direct-process request. The payload is a sequence of
/// little-endian u16 length prefixes followed by the bytes for each
/// argv item, then each KEY=VALUE environment override. Nothing in the
/// payload is shell text and no terminators are placed on the wire.
pub const ExecRequest = extern struct {
    pub const flag_metrics: u16 = 1 << 0;
    pub const header_bytes: usize = 32;
    pub const argv_count_max: usize = 32;
    pub const env_count_max: usize = 16;
    pub const max_payload: usize = 8 * 1024;
    pub const timeout_ms_max: u32 = 60 * 60 * 1000;

    magic: u32 = exec_request_magic,
    version: u16 = 1,
    flags: u16 = 0,
    byte_len: u32 = 0,
    timeout_ms: u32 = 0,
    run_id: u64 = 0,
    argv_count: u16 = 0,
    env_count: u16 = 0,
    _reserved: u32 = 0,

    pub const Values = struct {
        run_id: u64,
        timeout_ms: u32,
        argv: []const []const u8,
        env: []const []const u8 = &.{},
        metrics: bool = false,
    };

    pub const Decoded = struct {
        run_id: u64,
        timeout_ms: u32,
        metrics: bool = false,
        argv_count: u8,
        env_count: u8,
        argv_items: [argv_count_max][]const u8,
        env_items: [env_count_max][]const u8,

        pub fn argv(self: *const Decoded) []const []const u8 {
            return self.argv_items[0..self.argv_count];
        }

        pub fn env(self: *const Decoded) []const []const u8 {
            return self.env_items[0..self.env_count];
        }
    };

    pub fn payloadSpan(byte_len: u32) usize {
        return std.mem.alignForward(usize, byte_len, 8);
    }

    pub fn encode(buf: []u8, values: Values) ![]const u8 {
        try validateValues(values);
        const byte_len = try encodedPayloadLen(values.argv, values.env);
        const total = header_bytes + payloadSpan(@intCast(byte_len));
        if (buf.len < total) return error.NoSpaceLeft;

        const header = ExecRequest{
            .flags = if (values.metrics) flag_metrics else 0,
            .byte_len = @intCast(byte_len),
            .timeout_ms = values.timeout_ms,
            .run_id = values.run_id,
            .argv_count = @intCast(values.argv.len),
            .env_count = @intCast(values.env.len),
        };
        const header_data: *const [header_bytes]u8 = @ptrCast(&header);
        @memcpy(buf[0..header_bytes], header_data);
        var cursor = header_bytes;
        cursor = encodeItems(buf, cursor, values.argv);
        cursor = encodeItems(buf, cursor, values.env);
        std.debug.assert(cursor == header_bytes + byte_len);
        @memset(buf[cursor..total], 0);
        return buf[0..total];
    }

    /// Run ID without validating the rest of the request. A rejection
    /// has to name the run it rejected, and the reason it is being
    /// rejected may be that the request did not decode.
    pub fn peekRunId(frame: []const u8) ?u64 {
        if (frame.len < header_bytes) return null;
        const run_id = std.mem.readInt(u64, frame[16..24], .little);
        return if (run_id == 0) null else run_id;
    }

    pub fn decode(frame: []const u8, decoded: *Decoded) !void {
        if (frame.len < header_bytes) return error.InvalidExecRequest;
        if (std.mem.readInt(u32, frame[0..4], .little) != exec_request_magic) {
            return error.InvalidExecRequest;
        }
        if (std.mem.readInt(u16, frame[4..6], .little) != 1) {
            return error.InvalidExecRequest;
        }
        const byte_len = std.mem.readInt(u32, frame[8..12], .little);
        if (byte_len > max_payload) return error.InvalidExecRequest;
        if (frame.len != header_bytes + payloadSpan(byte_len)) {
            return error.InvalidExecRequest;
        }
        const argv_count = std.mem.readInt(u16, frame[24..26], .little);
        const env_count = std.mem.readInt(u16, frame[26..28], .little);
        if (argv_count == 0 or argv_count > argv_count_max) {
            return error.InvalidExecRequest;
        }
        if (env_count > env_count_max) return error.InvalidExecRequest;

        decoded.run_id = std.mem.readInt(u64, frame[16..24], .little);
        decoded.timeout_ms = std.mem.readInt(u32, frame[12..16], .little);
        decoded.metrics = std.mem.readInt(u16, frame[6..8], .little) & flag_metrics != 0;
        decoded.argv_count = @intCast(argv_count);
        decoded.env_count = @intCast(env_count);
        if (decoded.run_id == 0) return error.InvalidExecRequest;
        if (decoded.timeout_ms == 0 or decoded.timeout_ms > timeout_ms_max) {
            return error.InvalidExecRequest;
        }

        var cursor: usize = header_bytes;
        const payload_end = header_bytes + byte_len;
        cursor = try decodeItems(
            frame,
            cursor,
            payload_end,
            decoded.argv_items[0..argv_count],
        );
        cursor = try decodeItems(
            frame,
            cursor,
            payload_end,
            decoded.env_items[0..env_count],
        );
        if (cursor != payload_end) return error.InvalidExecRequest;
        if (!validArgument(decoded.argv_items[0])) return error.InvalidExecRequest;
        for (decoded.argv()) |item| {
            if (std.mem.indexOfScalar(u8, item, 0) != null) {
                return error.InvalidExecRequest;
            }
        }
        for (decoded.env()) |item| {
            if (!validEnvironment(item)) return error.InvalidExecRequest;
        }
    }

    fn validateValues(values: Values) !void {
        if (values.run_id == 0) return error.InvalidExecRequest;
        if (values.timeout_ms == 0 or values.timeout_ms > timeout_ms_max) {
            return error.InvalidExecRequest;
        }
        if (values.argv.len == 0 or values.argv.len > argv_count_max) {
            return error.InvalidExecRequest;
        }
        if (values.env.len > env_count_max) return error.InvalidExecRequest;
        if (!validArgument(values.argv[0])) return error.InvalidExecRequest;
        for (values.argv) |item| {
            if (std.mem.indexOfScalar(u8, item, 0) != null) {
                return error.InvalidExecRequest;
            }
        }
        for (values.env) |item| {
            if (!validEnvironment(item)) return error.InvalidExecRequest;
        }
    }

    fn encodedPayloadLen(argv: []const []const u8, env: []const []const u8) !usize {
        var byte_len: usize = 0;
        for (argv) |item| byte_len = try encodedPayloadLenAdd(byte_len, item.len);
        for (env) |item| byte_len = try encodedPayloadLenAdd(byte_len, item.len);
        if (byte_len > max_payload) return error.InvalidExecRequest;
        return byte_len;
    }

    fn encodedPayloadLenAdd(byte_len: usize, item_len: usize) !usize {
        if (item_len > std.math.maxInt(u16)) return error.InvalidExecRequest;
        const with_prefix = std.math.add(usize, byte_len, 2) catch {
            return error.InvalidExecRequest;
        };
        return std.math.add(usize, with_prefix, item_len) catch {
            return error.InvalidExecRequest;
        };
    }

    fn encodeItems(buf: []u8, start: usize, items: []const []const u8) usize {
        var cursor = start;
        for (items) |item| {
            std.mem.writeInt(u16, buf[cursor..][0..2], @intCast(item.len), .little);
            cursor += 2;
            @memcpy(buf[cursor..][0..item.len], item);
            cursor += item.len;
        }
        return cursor;
    }

    fn decodeItems(
        frame: []const u8,
        start: usize,
        payload_end: usize,
        items: [][]const u8,
    ) !usize {
        var cursor = start;
        for (items) |*item| {
            if (cursor + 2 > payload_end) return error.InvalidExecRequest;
            const item_len = std.mem.readInt(u16, frame[cursor..][0..2], .little);
            cursor += 2;
            if (cursor + item_len > payload_end) return error.InvalidExecRequest;
            item.* = frame[cursor..][0..item_len];
            cursor += item_len;
        }
        return cursor;
    }

    fn validArgument(argument: []const u8) bool {
        return argument.len > 0 and std.mem.indexOfScalar(u8, argument, 0) == null;
    }

    fn validEnvironment(environment: []const u8) bool {
        if (std.mem.indexOfScalar(u8, environment, 0) != null) return false;
        const equals = std.mem.indexOfScalar(u8, environment, '=') orelse return false;
        if (equals == 0) return false;
        if (!validEnvironmentStart(environment[0])) return false;
        for (environment[1..equals]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
        }
        return true;
    }

    fn validEnvironmentStart(byte: u8) bool {
        return std.ascii.isAlphabetic(byte) or byte == '_';
    }
};

comptime {
    std.debug.assert(@sizeOf(ExecRequest) == ExecRequest.header_bytes);
    std.debug.assert(@offsetOf(ExecRequest, "byte_len") == 8);
}

/// One stdout or stderr chunk from a direct child. A run numbers its
/// chunks from 0, across both streams, so a reader can tell when one is
/// missing, repeated or out of order.
pub const RawOutput = extern struct {
    pub const header_bytes: usize = 24;
    pub const max_payload: usize = 4 * 1024;

    magic: u32 = raw_output_magic,
    version: u16 = 1,
    stream: Stream = .stdout,
    flags: u8 = 0,
    byte_len: u32 = 0,
    seq: u32 = 0,
    run_id: u64 = 0,

    pub const Stream = enum(u8) { stdout = 1, stderr = 2 };

    pub const Values = struct {
        run_id: u64,
        seq: u32,
        stream: Stream,
        bytes: []const u8,
    };

    pub fn payloadSpan(byte_len: u32) usize {
        return std.mem.alignForward(usize, byte_len, 8);
    }

    pub fn encode(buf: []u8, values: Values) ![]const u8 {
        if (values.run_id == 0 or values.bytes.len > max_payload) {
            return error.InvalidRawOutput;
        }
        const total = header_bytes + payloadSpan(@intCast(values.bytes.len));
        if (buf.len < total) return error.NoSpaceLeft;
        const header = RawOutput{
            .stream = values.stream,
            .byte_len = @intCast(values.bytes.len),
            .seq = values.seq,
            .run_id = values.run_id,
        };
        const header_data: *const [header_bytes]u8 = @ptrCast(&header);
        @memcpy(buf[0..header_bytes], header_data);
        @memcpy(buf[header_bytes..][0..values.bytes.len], values.bytes);
        @memset(buf[header_bytes + values.bytes.len .. total], 0);
        return buf[0..total];
    }

    pub fn decode(frame: []const u8) !Values {
        if (frame.len < header_bytes) return error.InvalidRawOutput;
        if (std.mem.readInt(u32, frame[0..4], .little) != raw_output_magic) {
            return error.InvalidRawOutput;
        }
        if (std.mem.readInt(u16, frame[4..6], .little) != 1) {
            return error.InvalidRawOutput;
        }
        const byte_len = std.mem.readInt(u32, frame[8..12], .little);
        if (byte_len > max_payload) return error.InvalidRawOutput;
        if (frame.len != header_bytes + payloadSpan(byte_len)) {
            return error.InvalidRawOutput;
        }
        const stream = std.enums.fromInt(Stream, frame[6]) orelse {
            return error.InvalidRawOutput;
        };
        const run_id = std.mem.readInt(u64, frame[16..24], .little);
        if (run_id == 0) return error.InvalidRawOutput;
        return .{
            .run_id = run_id,
            .seq = std.mem.readInt(u32, frame[12..16], .little),
            .stream = stream,
            .bytes = frame[header_bytes..][0..byte_len],
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(RawOutput) == RawOutput.header_bytes);
    std.debug.assert(@offsetOf(RawOutput, "byte_len") == 8);
}

pub const ExecEvent = extern struct {
    magic: u32 = exec_event_magic,
    version: u16 = 1,
    kind: Kind,
    reason: Reason = .none,
    run_id: u64,
    elapsed_ns: u64 = 0,
    exit_code: i32 = 0,
    signal: u16 = 0,
    _reserved: u16 = 0,

    pub const Kind = enum(u8) { accepted = 1, rejected = 2, exited = 3, cancelled = 4 };
    pub const Reason = enum(u8) {
        none = 0,
        disabled = 1,
        busy = 2,
        invalid_request = 3,
        spawn_failed = 4,
        timeout = 5,
        output_limit = 6,
        client_cancel = 7,
        client_disconnect = 8,
        io_error = 9,
    };
};

pub const ExecCancel = extern struct {
    magic: u32 = exec_cancel_magic,
    version: u16 = 1,
    _pad0: u16 = 0,
    run_id: u64,
    _reserved: u64 = 0,
};

/// Optional whole-process diagnostics, sent before the terminal ExecEvent.
/// Emitted only when ExecRequest.flag_metrics is set. Missing data is
/// represented by flags, never by numeric zero.
pub const ExecMetrics = extern struct {
    pub const flag_usage: u16 = 1 << 0;
    pub const flag_frequency: u16 = 1 << 1;
    pub const policies_max = 8;
    pub const bins_max = 32;

    pub const Bin = extern struct { khz: u32 = 0, _pad: u32 = 0, ticks: u64 = 0 };
    pub const Policy = extern struct {
        id: u16 = 0,
        count: u16 = 0,
        _pad: u32 = 0,
        bins: [bins_max]Bin = @splat(.{}),
    };

    magic: u32 = exec_metrics_magic,
    version: u16 = 1,
    flags: u16 = 0,
    run_id: u64 = 0,
    user_ns: u64 = 0,
    system_ns: u64 = 0,
    minor_faults: u64 = 0,
    major_faults: u64 = 0,
    max_rss_bytes: u64 = 0,
    /// Window surrounding spawn and reap, including counter-read overhead.
    frequency_window_ns: u64 = 0,
    policy_count: u16 = 0,
    _pad: [6]u8 = @splat(0),
    policies: [policies_max]Policy = @splat(.{}),

    pub fn valid(self: *const ExecMetrics) bool {
        if (self.version != 1 or self.policy_count > policies_max) return false;
        for (self.policies[0..self.policy_count]) |policy| {
            if (policy.count > bins_max) return false;
        }
        return true;
    }
};

comptime {
    // Written out rather than derived from the field types or the `*_max`
    // counts, so a change to either shows here.
    std.debug.assert(@sizeOf(ExecMetrics.Bin) == 16);
    std.debug.assert(@offsetOf(ExecMetrics.Bin, "ticks") == 8);
    std.debug.assert(@sizeOf(ExecMetrics.Policy) == 520);
    std.debug.assert(@offsetOf(ExecMetrics.Policy, "count") == 2);
    std.debug.assert(@offsetOf(ExecMetrics.Policy, "bins") == 8);
    std.debug.assert(@sizeOf(ExecMetrics) == 4232);
    std.debug.assert(@offsetOf(ExecMetrics, "flags") == 6);
    std.debug.assert(@offsetOf(ExecMetrics, "run_id") == 8);
    std.debug.assert(@offsetOf(ExecMetrics, "user_ns") == 16);
    std.debug.assert(@offsetOf(ExecMetrics, "frequency_window_ns") == 56);
    std.debug.assert(@offsetOf(ExecMetrics, "policy_count") == 64);
    std.debug.assert(@offsetOf(ExecMetrics, "policies") == 72);
}

test "exec metrics are opt-in and bounded without changing the lifecycle frame" {
    var buf: [max_frame_bytes]u8 align(8) = undefined;
    var decoded: ExecRequest.Decoded = undefined;
    var frame = try ExecRequest.encode(&buf, .{ .run_id = 1, .timeout_ms = 100, .argv = &.{"/bin/true"} });
    try ExecRequest.decode(frame, &decoded);
    try std.testing.expect(!decoded.metrics);
    frame = try ExecRequest.encode(&buf, .{ .run_id = 1, .timeout_ms = 100, .argv = &.{"/bin/true"}, .metrics = true });
    try ExecRequest.decode(frame, &decoded);
    try std.testing.expect(decoded.metrics);
    var metrics: ExecMetrics = .{ .run_id = 1 };
    try std.testing.expectEqual(@as(usize, @sizeOf(ExecMetrics)), frameSpan(std.mem.asBytes(&metrics)).total);
    try std.testing.expect(metrics.valid());
    metrics.policy_count = ExecMetrics.policies_max + 1;
    try std.testing.expect(!metrics.valid());
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ExecEvent));
}

comptime {
    std.debug.assert(@sizeOf(ExecEvent) == 32);
    // Readers check these two bytes before they trust the typed fields.
    std.debug.assert(@offsetOf(ExecEvent, "kind") == 6);
    std.debug.assert(@offsetOf(ExecEvent, "reason") == 7);
    std.debug.assert(@offsetOf(ExecEvent, "run_id") == 8);
    std.debug.assert(@offsetOf(ExecEvent, "elapsed_ns") == 16);
    std.debug.assert(@offsetOf(ExecEvent, "exit_code") == 24);
    std.debug.assert(@offsetOf(ExecEvent, "signal") == 28);
    std.debug.assert(@sizeOf(ExecCancel) == 24);
    std.debug.assert(@offsetOf(ExecCancel, "run_id") == 8);
}

/// Derive a tweet-friendly model display name from a .gguf path.
/// Strips the directory, the `.gguf` extension, and known quant
/// suffixes iteratively (so `Sample-0.6B-Q4_0.gguf` resolves to
/// `Sample-0.6B`). Returns the input unchanged if it doesn't match the
/// expected shape — a `--name FOO` override on zzzprobe is the escape
/// hatch. Used by zzzprobe to populate Hello.model_name and by
/// zzzbench to derive a title-bar fallback when its `--engine-model`
/// path is set but no probe Hello carries a name.
pub fn deriveModelName(path: []const u8) []const u8 {
    var name = stem(path);
    var changed = true;
    while (changed) {
        changed = false;
        for (quant_suffixes) |s| {
            if (std.mem.endsWith(u8, name, s)) {
                name = name[0 .. name.len - s.len];
                changed = true;
                // Break so each outer pass strips at most one suffix —
                // makes the loop deterministic regardless of list
                // order. Stacked quant tags still all
                // peel off because the outer `while (changed)` runs
                // again after each strip.
                break;
            }
        }
    }
    return name;
}

/// The quant tag a `.gguf` filename carries (`Sample-0.6B-Q4_K_M.gguf`
/// → `Q4_K_M`), or null when the name has none. Reads the same
/// vocabulary `deriveModelName` strips, so the display name and the
/// quant label can never disagree about where the name ends.
///
/// Filename beats header inspection here on purpose: a `_M` mix is
/// several ggml types at once, and picking the most common one by
/// element count can mislabel a mixed-format model. Preserve the
/// quantization label chosen by the file producer.
pub fn quantFromPath(path: []const u8) ?[]const u8 {
    const name = stem(path);
    for (quant_suffixes) |s| {
        if (std.mem.endsWith(u8, name, s)) return s[1..];
    }
    return null;
}

/// Basename with the `.gguf` extension removed.
fn stem(path: []const u8) []const u8 {
    var name = path;
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name = name[slash + 1 ..];
    if (std.mem.endsWith(u8, name, ".gguf")) name = name[0 .. name.len - ".gguf".len];
    return name;
}

/// Quant tags a `.gguf` filename may carry, leading `-` included so
/// both the stripper and the reader match on the same boundary.
const quant_suffixes = [_][]const u8{
    "-Q2_K",   "-Q3_K_S", "-Q3_K_M", "-Q3_K_L",
    "-Q4_0",   "-Q4_K_S", "-Q4_K_M", "-Q5_K_S",
    "-Q5_K_M", "-Q6_K",   "-Q8_0",   "-IQ3_XXS",
    "-IQ4_NL", "-IQ4_XS",
};

/// Header of the one variable-length frame on the wire: a run of
/// decoded token text, emitted by the engine and forwarded verbatim by
/// the probe.
///
/// Every other frame is a fixed-size struct whose length the magic
/// alone determines. Text has no such length — a token piece is 1 byte
/// or 12 — and padding it into fixed chunks would mean sending 128
/// bytes per ~5-byte token, at one frame per token, which is the rate
/// the panel needs to animate. So this frame carries its own length.
///
/// Two properties keep that from costing the readers anything:
///
///   * `payloadSpan` rounds the payload up to a multiple of 8, so the
///     head of the next frame stays 8-aligned in a shared read buffer.
///     Every fixed frame is already a multiple of 8; this keeps the
///     invariant that `extractFrame`'s `@alignCast` relies on.
///   * `byte_len` above `max_payload` is a desync, not an allocation.
///     A corrupt length can therefore never ask a reader for more than
///     `max_frame_bytes`, which every read buffer is sized to hold.
pub const TokenText = extern struct {
    /// Ceiling on one frame's text. Sized to hold any single token
    /// piece with room to coalesce a burst, while keeping the whole
    /// frame small enough that every read buffer can stay a fixed
    /// array on the stack — including on the Android probe, which
    /// allocates nothing on the read path.
    pub const max_payload: usize = 512;
    pub const header_bytes: usize = 16;

    /// Set on the last frame of a run, so a reader can tell "the model
    /// stopped" from "the next chunk has not arrived yet".
    pub const flag_final: u16 = 1 << 0;

    magic: u32 = token_text_magic,
    version: u16 = 1,
    /// `TokenText.flag_*` bitset.
    flags: u16 = 0,
    /// 0-based index of this chunk within its run. A gap means text
    /// was dropped rather than silently reordered.
    seq: u32 = 0,
    /// Payload bytes that follow the header. The frame on the wire is
    /// `header_bytes + payloadSpan(byte_len)` long; bytes past
    /// `byte_len` are padding and carry no text.
    byte_len: u32 = 0,

    /// Wire bytes a payload of `byte_len` occupies, including the
    /// alignment padding that keeps the following frame 8-aligned.
    pub fn payloadSpan(byte_len: u32) usize {
        return std.mem.alignForward(usize, byte_len, 8);
    }
};

comptime {
    std.debug.assert(@sizeOf(TokenText) == TokenText.header_bytes);
    std.debug.assert(TokenText.header_bytes % 8 == 0);
    // `frameSpan` reads byte_len by offset, before it can cast.
    std.debug.assert(@offsetOf(TokenText, "byte_len") == 12);
}

/// Largest frame any reader must be able to hold whole.
pub const max_frame_bytes: usize = @max(
    @max(
        TokenText.header_bytes + TokenText.max_payload,
        RunSpec.header_bytes + RunSpec.max_payload,
    ),
    @max(
        ExecRequest.header_bytes + ExecRequest.max_payload,
        RawOutput.header_bytes + RawOutput.max_payload,
    ),
);

comptime {
    std.debug.assert(max_frame_bytes >= @sizeOf(TelemetryFrame));
    std.debug.assert(max_frame_bytes >= @sizeOf(Hello));
    std.debug.assert(max_frame_bytes >= @sizeOf(ExecMetrics));
}

/// How much of a frame is present at the head of `buf`.
pub const FrameSpan = union(enum) {
    /// Not enough bytes to know the length yet — read more.
    need_more,
    /// Unknown magic, or a length no valid frame could carry. Caller
    /// treats this as a wire desync (consistent with readFrame's
    /// BadMagic path) and resyncs by reconnecting.
    desync,
    /// Total bytes of the frame at `buf[0..]`, including its header.
    total: usize,
};

/// Magic-dispatch helper, and the single place that knows how long a
/// frame is. Fixed frames answer from the magic alone; the variable
/// one needs its header read first, which is why this takes the buffer
/// rather than a `u32`.
pub fn frameSpan(buf: []const u8) FrameSpan {
    if (buf.len < 4) return .need_more;
    const m = std.mem.readInt(u32, buf[0..4], .little);
    if (fixedFrameSize(m)) |n| return .{ .total = n };
    const header_bytes: usize, const len_at: usize, const max_payload: usize = switch (m) {
        token_text_magic => .{
            TokenText.header_bytes,
            @offsetOf(TokenText, "byte_len"),
            TokenText.max_payload,
        },
        run_spec_magic => .{
            RunSpec.header_bytes,
            @offsetOf(RunSpec, "byte_len"),
            RunSpec.max_payload,
        },
        exec_request_magic => .{
            ExecRequest.header_bytes,
            @offsetOf(ExecRequest, "byte_len"),
            ExecRequest.max_payload,
        },
        raw_output_magic => .{
            RawOutput.header_bytes,
            @offsetOf(RawOutput, "byte_len"),
            RawOutput.max_payload,
        },
        else => return .desync,
    };
    if (buf.len < header_bytes) return .need_more;
    // Read the length field out of the bytes rather than casting to
    // the struct: the length has to be knowable before we've decided
    // the buffer holds a whole frame, and a reader may be looking at
    // an unaligned tail. The offset comes from the struct rather than
    // a literal — the two variable-length frames do not carry it in
    // the same place, and a wrong offset reads as a desync loop on the
    // wire, not as a compile error.
    const byte_len = std.mem.readInt(u32, buf[len_at..][0..4], .little);
    if (byte_len > max_payload) return .desync;
    return .{ .total = header_bytes + std.mem.alignForward(usize, byte_len, 8) };
}

/// Size of the fixed-length frames, or null for a magic that is either
/// variable-length or unknown. Prefer `frameSpan` unless you genuinely
/// only care about the fixed set (e.g. sizing a struct-shaped buffer).
pub fn fixedFrameSize(m: u32) ?usize {
    return switch (m) {
        magic => @sizeOf(TelemetryFrame),
        hello_magic => @sizeOf(Hello),
        hardware_info_magic => @sizeOf(HardwareInfo),
        hardware_info_request_magic => @sizeOf(HardwareInfoRequest),
        engine_report_magic => @sizeOf(EngineReport),
        run_request_magic => @sizeOf(RunRequest),
        exec_event_magic => @sizeOf(ExecEvent),
        exec_metrics_magic => @sizeOf(ExecMetrics),
        exec_cancel_magic => @sizeOf(ExecCancel),
        heartbeat_magic => @sizeOf(Heartbeat),
        else => null,
    };
}

/// One sample tick. Fixed size so probe + bench can `@bitCast` without
/// a parser. Counts/temps use sentinel values when unavailable on the
/// host (see field comments).
pub const TelemetryFrame = extern struct {
    magic: u32 = magic,
    version: u16 = version,
    /// Raspberry Pi: the ARM clock its firmware measured (`vcgencmd
    /// measure_clock arm`), MHz. A firmware cap shows here and never in
    /// `cpu_freq_mhz`, which is the kernel's request. 0 = not sampled.
    /// Carved from what was padding, like the fields at offsets 105-106:
    /// every older probe sends zero, and an older bench never reads them.
    arm_clock_mhz: u16 = 0,

    /// Monotonic nanoseconds since probe start.
    ts_ns: u64,

    // CPU — Pixel 8 / Tensor G3 has 1 prime + 4 big + 4 little. We
    // model the upper bound (8 cores) and use NaN for absent slots. A Mac
    // (`source_darwin`) sends clusters instead: slot 0 is its performance
    // cores' average load, slot 1 its efficiency cores'.
    cpu_util_pct: [8]f32, // 0..100, NaN if absent
    cpu_freq_mhz: [8]u32, // 0 if absent

    /// GPU utilisation 0..100, NaN if no GPU sampling on this host.
    gpu_util_pct: f32,

    /// Resident RAM of the inference process, MB. 0 = no process attached.
    proc_rss_mb: u32,
    /// Total system RAM in use, MB.
    sys_used_mb: u32,
    /// Total system RAM, MB.
    sys_total_mb: u32,

    /// Skin and SoC thermal zones in milli-celsius. INT32_MIN if absent.
    skin_temp_mc: i32,
    soc_temp_mc: i32,

    /// 1 while the device says it is throttling: iOS and a Mac from their
    /// thermal state (serious or critical), a Raspberry Pi from its
    /// firmware's current bits. 0 otherwise, and always 0 from probes with no
    /// such signal (Android).
    throttling: u8,
    /// `firmware_*` bits; meaningful only with `linux_flag_firmware_sampled`.
    firmware_throttle: u8 = 0,
    /// `linux_flag_*` bits.
    linux_flags: u8 = 0,
    _pad1: u8 = 0,

    /// Live decode tok/s. NaN until the bench publishes a measurement
    /// back to the probe (future: bidirectional). For now the probe
    /// just emits 0 and the bench overlays its own number.
    decode_tok_s: f32,
    /// Live prefill tok/s. Same caveat.
    prefill_tok_s: f32,

    /// Instantaneous power draw in milliwatts. `maxInt(u32)` is the
    /// sentinel for "not sampled" — picked so a real zero-watt
    /// reading (briefly possible during a `batterystats` reset)
    /// doesn't collide with the absent value. The synthetic probe
    /// path on macOS emits sample values here.
    power_mw: u32,

    /// iOS memory headroom before Jetsam pressure, MB. `maxInt(u32)` means
    /// the host cannot sample it; 0 means sampled and currently no headroom.
    mem_available_mb: u32 = std.math.maxInt(u32),

    /// iOS extension fields. These reuse the v1 trailing frame padding
    /// without changing frame size; other probes leave them at sentinels,
    /// except `ios_thermal_state`, which a Mac fills from its thermal
    /// pressure level: Apple's thermal states are the same on both.
    ios_battery_pct: u8 = ios_battery_pct_unavailable, // 0..100, 255 absent
    ios_power_state: u8 = @intFromEnum(IosPowerState.unknown),
    ios_thermal_state: u8 = @intFromEnum(IosThermalState.unknown),
    ios_flags: u8 = 0,
};

comptime {
    // Locking the size catches accidental field churn — bump `version`
    // when changing the layout.
    std.debug.assert(@sizeOf(TelemetryFrame) == 128);
    // Every field that predates the firmware ones keeps its offset; those
    // sit in what was padding.
    std.debug.assert(@offsetOf(TelemetryFrame, "arm_clock_mhz") == 6);
    std.debug.assert(@offsetOf(TelemetryFrame, "ts_ns") == 8);
    std.debug.assert(@offsetOf(TelemetryFrame, "throttling") == 104);
    std.debug.assert(@offsetOf(TelemetryFrame, "firmware_throttle") == 105);
    std.debug.assert(@offsetOf(TelemetryFrame, "linux_flags") == 106);
    std.debug.assert(@offsetOf(TelemetryFrame, "decode_tok_s") == 108);
    std.debug.assert(@offsetOf(TelemetryFrame, "mem_available_mb") == 120);
}

/// A frame with every field set to its "absent" sentinel — NaN for
/// floats, 0 for unsigned counters, INT32_MIN for signed temps. Used
/// by the probe on real-data hosts (Linux/Android) as the per-tick
/// baseline before sysfs.fillFrame overlays whatever it can read.
/// Fields the host doesn't expose (GPU%, thermal zones blocked by
/// SELinux on shell, power on devices without batterystats access)
/// stay sentinel and render as "—" in the bench, instead of carrying
/// stale synthetic numbers that mislead screencap viewers.
pub fn sentinelFrame(ts_ns: u64) TelemetryFrame {
    return .{
        .ts_ns = ts_ns,
        .cpu_util_pct = @splat(std.math.nan(f32)),
        .cpu_freq_mhz = @splat(0),
        .gpu_util_pct = std.math.nan(f32),
        .proc_rss_mb = 0,
        .sys_used_mb = 0,
        .sys_total_mb = 0,
        .skin_temp_mc = std.math.minInt(i32),
        .soc_temp_mc = std.math.minInt(i32),
        .throttling = 0,
        .decode_tok_s = std.math.nan(f32),
        .prefill_tok_s = std.math.nan(f32),
        .power_mw = std.math.maxInt(u32),
        .mem_available_mb = std.math.maxInt(u32),
        .ios_battery_pct = ios_battery_pct_unavailable,
        .ios_power_state = @intFromEnum(IosPowerState.unknown),
        .ios_thermal_state = @intFromEnum(IosThermalState.unknown),
        .ios_flags = 0,
    };
}

/// Write one frame to a stream.
pub fn writeFrame(writer: anytype, frame: *const TelemetryFrame) !void {
    const bytes: *const [@sizeOf(TelemetryFrame)]u8 = @ptrCast(frame);
    try writer.writeAll(bytes);
}

/// Read one frame from a stream. Errors on EOF or magic/version mismatch.
pub fn readFrame(reader: anytype) !TelemetryFrame {
    var frame: TelemetryFrame = undefined;
    const bytes: *[@sizeOf(TelemetryFrame)]u8 = @ptrCast(&frame);
    try reader.readSliceAll(bytes);
    if (frame.magic != magic) return error.BadMagic;
    if (frame.version != version) return error.VersionMismatch;
    return frame;
}

test "fixedFrameSize dispatch" {
    try std.testing.expectEqual(@as(?usize, @sizeOf(TelemetryFrame)), fixedFrameSize(magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(Hello)), fixedFrameSize(hello_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(HardwareInfo)), fixedFrameSize(hardware_info_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(HardwareInfoRequest)), fixedFrameSize(hardware_info_request_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(EngineReport)), fixedFrameSize(engine_report_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(RunRequest)), fixedFrameSize(run_request_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(ExecEvent)), fixedFrameSize(exec_event_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(ExecCancel)), fixedFrameSize(exec_cancel_magic));
    try std.testing.expectEqual(@as(?usize, @sizeOf(Heartbeat)), fixedFrameSize(heartbeat_magic));
    try std.testing.expectEqual(@as(?usize, null), fixedFrameSize(run_spec_magic));
    try std.testing.expectEqual(@as(?usize, null), fixedFrameSize(exec_request_magic));
    try std.testing.expectEqual(@as(?usize, null), fixedFrameSize(raw_output_magic));
    try std.testing.expectEqual(@as(?usize, null), fixedFrameSize(0xDEAD_BEEF));
    // Variable-length: the magic alone cannot answer.
    try std.testing.expectEqual(@as(?usize, null), fixedFrameSize(token_text_magic));
}

test "frameSpan needs the header before it can size a text frame" {
    var buf: [proto_test_buf]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, buf[0..4], token_text_magic, .little);

    try std.testing.expectEqual(FrameSpan.need_more, frameSpan(buf[0..2]));
    try std.testing.expectEqual(FrameSpan.need_more, frameSpan(buf[0 .. TokenText.header_bytes - 1]));

    // 5 bytes of text pad out to an 8-byte span, so the frame after it
    // stays 8-aligned in a shared read buffer.
    std.mem.writeInt(u32, buf[12..16], 5, .little);
    try std.testing.expectEqual(
        FrameSpan{ .total = TokenText.header_bytes + 8 },
        frameSpan(&buf),
    );
    try std.testing.expectEqual(@as(usize, 0), frameSpan(&buf).total % 8);

    // An empty chunk is legal and occupies just its header.
    std.mem.writeInt(u32, buf[12..16], 0, .little);
    try std.testing.expectEqual(
        FrameSpan{ .total = TokenText.header_bytes },
        frameSpan(&buf),
    );
}

test "frameSpan treats an oversized length as desync, never as an allocation" {
    var buf: [proto_test_buf]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, buf[0..4], token_text_magic, .little);
    std.mem.writeInt(u32, buf[12..16], @intCast(TokenText.max_payload + 1), .little);
    try std.testing.expectEqual(FrameSpan.desync, frameSpan(&buf));

    std.mem.writeInt(u32, buf[12..16], std.math.maxInt(u32), .little);
    try std.testing.expectEqual(FrameSpan.desync, frameSpan(&buf));

    // The bound is what lets every reader hold a whole frame in a
    // fixed buffer.
    std.mem.writeInt(u32, buf[12..16], @intCast(TokenText.max_payload), .little);
    try std.testing.expectEqual(
        FrameSpan{ .total = TokenText.header_bytes + TokenText.max_payload },
        frameSpan(&buf),
    );
    try std.testing.expect(TokenText.header_bytes + TokenText.max_payload <= max_frame_bytes);
}

test "frameSpan rejects unknown magic" {
    var buf: [proto_test_buf]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, buf[0..4], 0xDEAD_BEEF, .little);
    try std.testing.expectEqual(FrameSpan.desync, frameSpan(&buf));
}

const proto_test_buf = max_frame_bytes;

test "HardwareInfo fits in 128 bytes and slices names" {
    var hw = HardwareInfo{ .flags = hardware_info_flag_gpu_name_read | hardware_info_flag_soc_inferred };
    const machine = "iPhone15,2";
    const soc = "A16 Bionic";
    const gpu = "Apple A16 GPU";
    @memcpy(hw.machine[0..machine.len], machine);
    @memcpy(hw.soc_name[0..soc.len], soc);
    @memcpy(hw.gpu_name[0..gpu.len], gpu);

    try std.testing.expectEqual(@as(usize, 128), @sizeOf(HardwareInfo));
    try std.testing.expectEqualStrings(machine, HardwareInfo.machineSlice(&hw.machine));
    try std.testing.expectEqualStrings(soc, HardwareInfo.nameSlice(&hw.soc_name));
    try std.testing.expectEqualStrings(gpu, HardwareInfo.nameSlice(&hw.gpu_name));
    try std.testing.expectEqual(hardware_info_flag_gpu_name_read | hardware_info_flag_soc_inferred, hw.flags);
}

test "RunRequest defaults" {
    const r = RunRequest{};
    try std.testing.expectEqual(run_request_magic, r.magic);
    try std.testing.expectEqual(@as(u16, 1), r.version);
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(RunRequest));
}

test "RunSpec packs a model and prompt into one bounded frame" {
    var buf: [max_frame_bytes]u8 align(8) = undefined;
    const spec: RunSpec.Values = .{
        .model = "/data/local/tmp/models/qwen.gguf",
        .prompt = "The capital of France is",
        .threads = 6,
        .n_prompt = 512,
        .n_generate = 128,
        .run_now = true,
        .want_text = true,
    };

    const encoded = try RunSpec.encode(&buf, spec);
    try std.testing.expectEqual(FrameSpan{ .total = encoded.len }, frameSpan(encoded));
    const decoded = try RunSpec.decode(encoded);
    try std.testing.expectEqualStrings(spec.model, decoded.model);
    try std.testing.expectEqualStrings(spec.prompt, decoded.prompt);
    try std.testing.expectEqual(spec.threads, decoded.threads);
    try std.testing.expectEqual(spec.n_prompt, decoded.n_prompt);
    try std.testing.expectEqual(spec.n_generate, decoded.n_generate);
    try std.testing.expect(decoded.run_now);
    try std.testing.expect(decoded.want_text);
}

test "RunSpec carries a kernel choice without growing or bumping version" {
    var buf: [max_frame_bytes]u8 align(8) = undefined;
    const encoded = try RunSpec.encode(&buf, .{ .model = "m.gguf", .kernel = 2 });
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(RunSpec));
    try std.testing.expectEqual(@as(u8, 2), (try RunSpec.decode(encoded)).kernel);

    // An unset optional kernel field selects `auto`.
    const default_kernel = try RunSpec.encode(&buf, .{ .model = "m.gguf" });
    try std.testing.expectEqual(@as(u8, 0), (try RunSpec.decode(default_kernel)).kernel);
}

test "RunSpec rejects inconsistent and oversized payload lengths" {
    var buf: [max_frame_bytes]u8 align(8) = @splat(0);
    const encoded = try RunSpec.encode(&buf, .{ .model = "model.gguf" });
    std.mem.writeInt(u16, buf[24..26], 99, .little);
    try std.testing.expectError(error.InvalidRunSpec, RunSpec.decode(encoded));

    std.mem.writeInt(u32, buf[8..12], @intCast(RunSpec.max_payload + 1), .little);
    try std.testing.expectEqual(FrameSpan.desync, frameSpan(&buf));
}

test "ExecRequest round-trips bounded argv and environment without shell text" {
    var frame_buf: [max_frame_bytes]u8 align(8) = undefined;
    const encoded = try ExecRequest.encode(&frame_buf, .{
        .run_id = 42,
        .timeout_ms = 5_000,
        .argv = &.{ "/data/local/tmp/llama-bench", "model with spaces.gguf", "-o", "json" },
        .env = &.{ "LD_LIBRARY_PATH=/data/local/tmp/lib", "OMP_NUM_THREADS=8" },
    });
    try std.testing.expectEqual(FrameSpan{ .total = encoded.len }, frameSpan(encoded));

    var decoded: ExecRequest.Decoded = undefined;
    try ExecRequest.decode(encoded, &decoded);
    try std.testing.expectEqual(@as(u64, 42), decoded.run_id);
    try std.testing.expectEqual(@as(u32, 5_000), decoded.timeout_ms);
    try std.testing.expectEqual(@as(usize, 4), decoded.argv().len);
    try std.testing.expectEqualStrings("model with spaces.gguf", decoded.argv()[1]);
    try std.testing.expectEqual(@as(usize, 2), decoded.env().len);
    try std.testing.expectEqualStrings("OMP_NUM_THREADS=8", decoded.env()[1]);
}

test "ExecRequest rejects malformed commands before process execution" {
    var frame_buf: [max_frame_bytes]u8 align(8) = undefined;
    try std.testing.expectError(error.InvalidExecRequest, ExecRequest.encode(&frame_buf, .{
        .run_id = 1,
        .timeout_ms = 1,
        .argv = &.{},
    }));
    try std.testing.expectError(error.InvalidExecRequest, ExecRequest.encode(&frame_buf, .{
        .run_id = 1,
        .timeout_ms = 1,
        .argv = &.{"bad\x00command"},
    }));
    try std.testing.expectError(error.InvalidExecRequest, ExecRequest.encode(&frame_buf, .{
        .run_id = 1,
        .timeout_ms = 1,
        .argv = &.{"true"},
        .env = &.{"NOT-AN-ENV=value"},
    }));

    var oversized_argv: [ExecRequest.argv_count_max + 1][]const u8 = @splat("x");
    try std.testing.expectError(error.InvalidExecRequest, ExecRequest.encode(&frame_buf, .{
        .run_id = 1,
        .timeout_ms = 1,
        .argv = &oversized_argv,
    }));
}

test "RawOutput carries one bounded stream chunk and rejects oversized lengths" {
    var frame_buf: [max_frame_bytes]u8 align(8) = undefined;
    const encoded = try RawOutput.encode(&frame_buf, .{
        .run_id = 7,
        .seq = 9,
        .stream = .stderr,
        .bytes = "warning\n",
    });
    const decoded = try RawOutput.decode(encoded);
    try std.testing.expectEqual(@as(u64, 7), decoded.run_id);
    try std.testing.expectEqual(@as(u32, 9), decoded.seq);
    try std.testing.expectEqual(RawOutput.Stream.stderr, decoded.stream);
    try std.testing.expectEqualStrings("warning\n", decoded.bytes);

    std.mem.writeInt(u32, frame_buf[8..12], @intCast(RawOutput.max_payload + 1), .little);
    try std.testing.expectEqual(FrameSpan.desync, frameSpan(&frame_buf));
}

test "exec event and cancellation remain fixed frames" {
    const event = ExecEvent{
        .kind = .exited,
        .reason = .timeout,
        .run_id = 99,
        .elapsed_ns = 123,
        .exit_code = -1,
    };
    const cancel = ExecCancel{ .run_id = 99 };
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ExecEvent));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(ExecCancel));
    try std.testing.expectEqual(@as(?usize, 32), fixedFrameSize(event.magic));
    try std.testing.expectEqual(@as(?usize, 24), fixedFrameSize(cancel.magic));
}

test "Hello advertises additive protocol support without changing size" {
    const current = Hello{};
    try std.testing.expectEqual(protocol_version, current.proto_version);
    // Ordinary run parameters stayed at level 1 when the kernel pin
    // took level 2: a probe that handles RunSpec perfectly well must
    // not be disqualified by a capability it does not need.
    try std.testing.expect(run_spec_min_version < kernel_pin_min_version);
    try std.testing.expect(protocol_version > kernel_pin_min_version);
    try std.testing.expectEqual(@as(u8, 0), current.capabilities);
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(Hello));

    var minimal = std.mem.zeroes(Hello);
    minimal.magic = hello_magic;
    minimal.version = 1;
    try std.testing.expectEqual(@as(u8, 0), minimal.proto_version);
    // Zero core counts mean "unknown".
    try std.testing.expectEqual(@as(u8, 0), minimal.total_cores);
    try std.testing.expectEqual(@as(u8, 0), minimal.perf_cores);
}

test "HardwareInfoRequest defaults" {
    const r = HardwareInfoRequest{};
    try std.testing.expectEqual(hardware_info_request_magic, r.magic);
    try std.testing.expectEqual(@as(u16, 1), r.version);
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(HardwareInfoRequest));
}

test "Hello has_engine fits in 128 bytes" {
    const h = Hello{ .has_engine = 1 };
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(Hello));
    try std.testing.expectEqual(@as(u8, 1), h.has_engine);
}

test "Hello model_name round-trip" {
    var h = Hello{};
    const name = "Sample-0.6B";
    @memcpy(h.model_name[0..name.len], name);
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(Hello));
    try std.testing.expectEqualStrings(name, Hello.nameSlice(&h.model_name));
}

test "deriveModelName strips path + extension + stacked quant suffixes" {
    try std.testing.expectEqualStrings("Sample", deriveModelName("Sample-Q4_0-Q8_0.gguf"));
    try std.testing.expectEqualStrings("Sample-0.6B", deriveModelName("/data/local/tmp/Sample-0.6B-Q4_0.gguf"));
    try std.testing.expectEqualStrings("Llama-3.2-1B-Instruct", deriveModelName("Llama-3.2-1B-Instruct-Q4_K_M.gguf"));
    try std.testing.expectEqualStrings("gemma-3-1b-it", deriveModelName("gemma-3-1b-it-Q6_K.gguf"));
    try std.testing.expectEqualStrings("plain", deriveModelName("plain.gguf"));
    try std.testing.expectEqualStrings("noext", deriveModelName("noext"));
    // Community quants beyond the K-quant series.
    try std.testing.expectEqualStrings("phi-3-mini", deriveModelName("phi-3-mini-Q2_K.gguf"));
    try std.testing.expectEqualStrings("mistral-7b", deriveModelName("mistral-7b-IQ4_NL.gguf"));
    try std.testing.expectEqualStrings("tinyllama", deriveModelName("tinyllama-IQ3_XXS.gguf"));
}

test "quantFromPath reads the tag deriveModelName strips" {
    try std.testing.expectEqualStrings("Q4_K_M", quantFromPath("Llama-3.2-1B-Instruct-Q4_K_M.gguf").?);
    try std.testing.expectEqualStrings("Q6_K", quantFromPath("/models/gemma-3-1b-it-Q6_K.gguf").?);
    // A standard quantization suffix can be read without opening the model.
    try std.testing.expectEqualStrings("Q4_0", quantFromPath("Sample-0.6B-Q4_0.gguf").?);
    // Names with no tag fall through so the caller can inspect the header.
    try std.testing.expectEqual(@as(?[]const u8, null), quantFromPath("Sample-8B.gguf"));
    try std.testing.expectEqual(@as(?[]const u8, null), quantFromPath("plain.gguf"));
}

test "frame round-trip" {
    var buf: [@sizeOf(TelemetryFrame)]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    const out = TelemetryFrame{
        .ts_ns = 12345,
        .cpu_util_pct = .{ 10, 20, 30, 40, 50, 60, 70, 80 },
        .cpu_freq_mhz = .{ 900, 900, 900, 900, 900, 900, 900, 900 },
        .gpu_util_pct = 0,
        .proc_rss_mb = 412,
        .sys_used_mb = 4096,
        .sys_total_mb = 12288,
        .skin_temp_mc = 34_200,
        .soc_temp_mc = 41_800,
        .throttling = 0,
        .decode_tok_s = 20.41,
        .prefill_tok_s = 820.0,
        .power_mw = 3100,
        .ios_battery_pct = 87,
        .ios_power_state = @intFromEnum(IosPowerState.charging),
        .ios_thermal_state = @intFromEnum(IosThermalState.fair),
        .ios_flags = ios_flag_low_power_mode,
    };
    try writeFrame(&writer, &out);

    var reader: std.Io.Reader = .fixed(writer.buffered());
    const back = try readFrame(&reader);
    try std.testing.expectEqual(@as(u64, 12345), back.ts_ns);
    try std.testing.expectEqual(@as(u32, 412), back.proc_rss_mb);
    try std.testing.expectEqual(@as(u8, 87), back.ios_battery_pct);
    try std.testing.expectEqual(@as(u8, @intFromEnum(IosPowerState.charging)), back.ios_power_state);
    try std.testing.expectEqual(@as(u8, @intFromEnum(IosThermalState.fair)), back.ios_thermal_state);
    try std.testing.expectEqual(@as(u8, ios_flag_low_power_mode), back.ios_flags);
}

// Unrecognized filename metadata belongs to the producer, not this parser.
test "model names preserve unrecognized filename suffixes" {
    const path = "/models/Sample-Q4_0-custom.gguf";
    try std.testing.expectEqualStrings("Sample-Q4_0-custom", deriveModelName(path));
    try std.testing.expectEqual(@as(?[]const u8, null), quantFromPath(path));
}

test "firmware fields ride the old padding: a legacy frame reads as unsampled" {
    // Every older probe zero-filled bytes 6-7 and 105-107.
    var legacy = sentinelFrame(1);
    const bytes: *[@sizeOf(TelemetryFrame)]u8 = @ptrCast(&legacy);
    @memset(bytes[6..8], 0);
    @memset(bytes[105..108], 0);
    try std.testing.expectEqual(@as(u16, 0), legacy.arm_clock_mhz);
    try std.testing.expectEqual(@as(u8, 0), legacy.linux_flags & linux_flag_firmware_sampled);
    try std.testing.expectEqual(@as(u8, 0), legacy.linux_flags & linux_flag_swap_sampled);

    var pi = sentinelFrame(1);
    pi.arm_clock_mhz = 2400;
    pi.firmware_throttle = packFirmwareThrottle(0x80008);
    pi.linux_flags = linux_flag_firmware_sampled;
    const pi_bytes: *const [@sizeOf(TelemetryFrame)]u8 = @ptrCast(&pi);
    try std.testing.expectEqual(@as(u16, 2400), std.mem.readInt(u16, pi_bytes[6..8], .little));
    try std.testing.expectEqual(@as(u8, 0x88), pi_bytes[105]);
    try std.testing.expectEqual(linux_flag_firmware_sampled, pi_bytes[106]);
}

test "the firmware word packs as now in the low nibble, since boot in the high" {
    try std.testing.expectEqual(@as(u8, 0x00), packFirmwareThrottle(0));
    // Soft temperature limit active and since boot.
    try std.testing.expectEqual(@as(u8, 0x88), packFirmwareThrottle(0x80008));
    // Under-voltage once, since cleared: since boot only.
    try std.testing.expectEqual(@as(u8, 0x10), packFirmwareThrottle(0x10000));
    // Every bit the firmware defines, nothing beyond them.
    try std.testing.expectEqual(@as(u8, 0xff), packFirmwareThrottle(0xffff_ffff));
}

test "Hello.platform rides the old padding: legacy bytes read as unknown" {
    // A version-1 probe zero-filled bytes 125..127; the field must read
    // as "unknown" so the bench falls back to its old inference.
    var legacy: [@sizeOf(Hello)]u8 align(@alignOf(Hello)) = @splat(0);
    const tail: *Hello = @ptrCast(@alignCast(&legacy));
    try std.testing.expectEqual(platform_unknown, tail.platform);

    var linux = Hello{};
    linux.platform = platform_linux;
    const bytes: *const [@sizeOf(Hello)]u8 = @ptrCast(&linux);
    try std.testing.expectEqual(platform_linux, bytes[125]);
    try std.testing.expectEqual(@as(u8, 0), bytes[126]);
    try std.testing.expectEqual(@as(u8, 0), bytes[127]);
}

/// Checks a frame against bytes written out from the documented layout, both
/// ways. A round trip alone would accept a layout changed on both sides.
fn expectWireBytes(expected: []const u8, frame: anytype) !void {
    const T = @TypeOf(frame);
    try std.testing.expectEqual(FrameSpan{ .total = @sizeOf(T) }, frameSpan(expected));
    try std.testing.expectEqualSlices(u8, expected, std.mem.asBytes(&frame));
    try std.testing.expectEqualDeep(frame, std.mem.bytesToValue(T, expected[0..@sizeOf(T)]));
}

test "session frames match their documented bytes" {
    var hello: Hello = .{
        .has_engine = 1,
        .proto_version = 3,
        .total_cores = 9,
        .perf_cores = 5,
        .capabilities = capability_exec | capability_heartbeat,
        .platform = platform_linux,
    };
    @memcpy(hello.device_name[0..10], "Test Board");
    @memcpy(hello.soc_name[0..8], "Test SoC");
    // A full field carries no terminator.
    @memcpy(&hello.source, "sixteen byte src");
    @memcpy(hello.model_name[0..7], "Demo-1B");
    try expectWireBytes(
        "Hzzz" ++ "\x01\x00" ++ "\x00\x00" ++
            "Test Board" ++ "\x00" ** 22 ++
            "Test SoC" ++ "\x00" ** 24 ++
            "sixteen byte src" ++
            "\x01" ++ "Demo-1B" ++ "\x00" ** 25 ++
            "\x03" ++ "\x09" ++ "\x05" ++ "\x09" ++ "\x02" ++ "\x00\x00",
        hello,
    );

    var hardware: HardwareInfo = .{ .flags = hardware_info_flag_soc_inferred | hardware_info_flag_npu_unavailable };
    @memcpy(hardware.machine[0..8], "test-1,1");
    @memcpy(hardware.soc_name[0..8], "Test SoC");
    @memcpy(hardware.gpu_name[0..8], "Test GPU");
    @memcpy(hardware.npu_name[0..8], "Test NPU");
    try expectWireBytes(
        "Izzz" ++ "\x01\x00" ++ "\x00\x00" ++
            "test-1,1" ++ "\x00" ** 8 ++
            "Test SoC" ++ "\x00" ** 24 ++
            "Test GPU" ++ "\x00" ** 24 ++
            "Test NPU" ++ "\x00" ** 24 ++
            "\x06\x00\x00\x00" ++ "\x00" ** 4,
        hardware,
    );

    try expectWireBytes("Jzzz" ++ "\x01\x00" ++ "\x00" ** 26, HardwareInfoRequest{});
    try expectWireBytes(
        "Kzzz" ++ "\x01\x00" ++ "\x00\x00" ++ "\x30\x75\x00\x00" ++ "\x00" ** 4,
        Heartbeat{ .idle_timeout_ms = 30_000 },
    );
}

test "telemetry matches its documented bytes" {
    try expectWireBytes(
        "Pzzz" ++ "\x01\x00" ++ "\x60\x09" ++ // arm_clock_mhz
            "\x08\x07\x06\x05\x04\x03\x02\x01" ++ // ts_ns
            "\x00\x00\x48\x42" ++ "\x00" ** 24 ++ "\x00\x00\xc8\x42" ++ // cpu_util_pct
            "\xe8\x03\x00\x00" ++ "\x00" ** 24 ++ "\xd0\x07\x00\x00" ++ // cpu_freq_mhz
            "\x00\x00\x80\x3e" ++ // gpu_util_pct
            "\x9c\x01\x00\x00" ++ "\x00\x10\x00\x00" ++ "\x00\x20\x00\x00" ++ // memory, MB
            "\x00\x00\x00\x80" ++ "\x48\xa3\x00\x00" ++ // skin absent, soc_temp_mc
            "\x01" ++ "\x88" ++ "\x05" ++ "\x00" ++ // throttling, firmware, linux_flags
            "\x00\x00\xa0\x41" ++ "\x00\x00\x80\x43" ++ // decode_tok_s, prefill_tok_s
            "\x1c\x0c\x00\x00" ++ "\xff\xff\xff\xff" ++ // power_mw, mem_available_mb absent
            "\x57" ++ "\x02" ++ "\x03" ++ "\x01", // iOS fields
        TelemetryFrame{
            .arm_clock_mhz = 2400,
            .ts_ns = 0x0102_0304_0506_0708,
            .cpu_util_pct = .{ 50, 0, 0, 0, 0, 0, 0, 100 },
            .cpu_freq_mhz = .{ 1000, 0, 0, 0, 0, 0, 0, 2000 },
            .gpu_util_pct = 0.25,
            .proc_rss_mb = 412,
            .sys_used_mb = 4096,
            .sys_total_mb = 8192,
            .skin_temp_mc = std.math.minInt(i32),
            .soc_temp_mc = 41_800,
            .throttling = 1,
            .firmware_throttle = 0x88,
            .linux_flags = linux_flag_firmware_sampled | linux_flag_swap_sampled,
            .decode_tok_s = 20,
            .prefill_tok_s = 256,
            .power_mw = 3100,
            .ios_battery_pct = 87,
            .ios_power_state = @intFromEnum(IosPowerState.charging),
            .ios_thermal_state = @intFromEnum(IosThermalState.serious),
            .ios_flags = ios_flag_low_power_mode,
        },
    );
}

test "run frames match their documented bytes" {
    try expectWireBytes(
        "Qzzz" ++ "\x01\x00" ++ "\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x00" ** 20,
        RunRequest{ .flags = run_flag_want_text },
    );
    try expectWireBytes(
        "Rzzz" ++ "\x01\x00" ++ "\x02" ++ "\x00" ++
            "\x00\xca\x9a\x3b\x00\x00\x00\x00" ++
            "\x20\x00\x00\x00" ++ "\x40\x00\x00\x00" ++
            "\x00\x00\x20\x41" ++ "\x00\x00\xc8\x42" ++ "\x00" ** 32,
        EngineReport{
            .phase = 2,
            .ts_ns = 1_000_000_000,
            .token_index = 32,
            .tokens_total = 64,
            .decode_tok_s = 10,
            .prefill_tok_s = 100,
        },
    );
    try expectWireBytes(
        "Tzzz" ++ "\x01\x00" ++ "\x01\x00" ++ "\x07\x00\x00\x00" ++ "\x00\x00\x00\x00",
        TokenText{ .flags = TokenText.flag_final, .seq = 7 },
    );

    const spec_bytes = "Szzz" ++ "\x01\x00" ++ "\x03\x00" ++ // flags: run now, want text
        "\x08\x00\x00\x00" ++ "\x06\x00\x00\x00" ++ // byte_len, threads
        "\x00\x02\x00\x00" ++ "\x80\x00\x00\x00" ++ // n_prompt, n_generate
        "\x06\x00" ++ "\x02\x00" ++ "\x02" ++ "\x00" ** 3 ++ // lengths, kernel
        "m.gguf" ++ "Hi";
    var buf: [max_frame_bytes]u8 align(8) = undefined;
    try std.testing.expectEqualSlices(u8, spec_bytes, try RunSpec.encode(&buf, .{
        .model = "m.gguf",
        .prompt = "Hi",
        .threads = 6,
        .n_prompt = 512,
        .n_generate = 128,
        .kernel = 2,
        .run_now = true,
        .want_text = true,
    }));
    const spec = try RunSpec.decode(spec_bytes);
    try std.testing.expectEqualStrings("m.gguf", spec.model);
    try std.testing.expectEqualStrings("Hi", spec.prompt);
    try std.testing.expectEqual(6, spec.threads);
    try std.testing.expectEqual(512, spec.n_prompt);
    try std.testing.expectEqual(128, spec.n_generate);
    try std.testing.expectEqual(2, spec.kernel);
    try std.testing.expect(spec.run_now and spec.want_text);
}

test "exec frames match their documented bytes" {
    var buf: [max_frame_bytes]u8 align(8) = undefined;
    const request_bytes = "Ezzz" ++ "\x01\x00" ++ "\x01\x00" ++ // flags: metrics
        "\x15\x00\x00\x00" ++ "\x88\x13\x00\x00" ++ // byte_len, timeout_ms
        "\x08\x07\x06\x05\x04\x03\x02\x01" ++ // run_id
        "\x02\x00" ++ "\x01\x00" ++ "\x00" ** 4 ++ // argv_count, env_count
        "\x09\x00" ++ "/bin/true" ++ "\x01\x00" ++ "x" ++ "\x05\x00" ++ "A=b c" ++
        "\x00" ** 3; // the 21 payload bytes pad to 24
    try std.testing.expectEqualSlices(u8, request_bytes, try ExecRequest.encode(&buf, .{
        .run_id = 0x0102_0304_0506_0708,
        .timeout_ms = 5000,
        .argv = &.{ "/bin/true", "x" },
        .env = &.{"A=b c"},
        .metrics = true,
    }));
    var request: ExecRequest.Decoded = undefined;
    try ExecRequest.decode(request_bytes, &request);
    try std.testing.expectEqual(0x0102_0304_0506_0708, request.run_id);
    try std.testing.expectEqual(5000, request.timeout_ms);
    try std.testing.expect(request.metrics);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/true", "x" }), request.argv());
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"A=b c"}), request.env());

    const output_bytes = "Ozzz" ++ "\x01\x00" ++ "\x02" ++ "\x00" ++ // stream: stderr
        "\x05\x00\x00\x00" ++ "\x0a\x00\x00\x00" ++ // byte_len, seq
        "\x2a\x00\x00\x00\x00\x00\x00\x00" ++ "warn\n" ++ "\x00" ** 3;
    const output: RawOutput.Values = .{ .run_id = 42, .seq = 10, .stream = .stderr, .bytes = "warn\n" };
    try std.testing.expectEqualSlices(u8, output_bytes, try RawOutput.encode(&buf, output));
    try std.testing.expectEqualDeep(output, try RawOutput.decode(output_bytes));

    try expectWireBytes(
        "Vzzz" ++ "\x01\x00" ++ "\x03" ++ "\x05" ++ // kind: exited, reason: timeout
            "\x2a\x00\x00\x00\x00\x00\x00\x00" ++ "\x15\xcd\x5b\x07\x00\x00\x00\x00" ++
            "\xff\xff\xff\xff" ++ "\x09\x00" ++ "\x00\x00",
        ExecEvent{ .kind = .exited, .reason = .timeout, .run_id = 42, .elapsed_ns = 123_456_789, .exit_code = -1, .signal = 9 },
    );
    try expectWireBytes(
        "Czzz" ++ "\x01\x00" ++ "\x00\x00" ++ "\x2a\x00\x00\x00\x00\x00\x00\x00" ++ "\x00" ** 8,
        ExecCancel{ .run_id = 42 },
    );
}

test "exec metrics match their documented bytes" {
    var metrics: ExecMetrics = .{
        .flags = ExecMetrics.flag_usage | ExecMetrics.flag_frequency,
        .run_id = 42,
        .user_ns = 1,
        .system_ns = 2,
        .minor_faults = 3,
        .major_faults = 4,
        .max_rss_bytes = 5,
        .frequency_window_ns = 6,
        .policy_count = 2,
    };
    metrics.policies[0].id = 4;
    metrics.policies[0].count = 2;
    metrics.policies[0].bins[0] = .{ .khz = 300_000, .ticks = 7 };
    metrics.policies[0].bins[1] = .{ .khz = 600_000, .ticks = 8 };
    metrics.policies[1].id = 6;
    metrics.policies[1].count = 1;
    metrics.policies[1].bins[0] = .{ .khz = 900_000, .ticks = 0x0102_0304_0506_0708 };
    const bytes = "Mzzz" ++ "\x01\x00" ++ "\x03\x00" ++
        "\x2a" ++ "\x00" ** 7 ++
        "\x01" ++ "\x00" ** 7 ++ "\x02" ++ "\x00" ** 7 ++
        "\x03" ++ "\x00" ** 7 ++ "\x04" ++ "\x00" ** 7 ++ "\x05" ++ "\x00" ** 7 ++
        "\x06" ++ "\x00" ** 7 ++
        "\x02\x00" ++ "\x00" ** 6 ++
        "\x04\x00" ++ "\x02\x00" ++ "\x00" ** 4 ++
        "\xe0\x93\x04\x00" ++ "\x00" ** 4 ++ "\x07" ++ "\x00" ** 7 ++
        "\xc0\x27\x09\x00" ++ "\x00" ** 4 ++ "\x08" ++ "\x00" ** 7 ++
        "\x00" ** (30 * 16) ++
        "\x06\x00" ++ "\x01\x00" ++ "\x00" ** 4 ++
        "\xa0\xbb\x0d\x00" ++ "\x00" ** 4 ++ "\x08\x07\x06\x05\x04\x03\x02\x01" ++
        "\x00" ** (31 * 16) ++
        "\x00" ** (6 * 520);
    try expectWireBytes(bytes, metrics);
    try std.testing.expect(metrics.valid());
}
