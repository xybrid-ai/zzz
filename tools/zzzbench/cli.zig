//! Command-line parsing for zzzbench.
//!
//! `parse` decides, a `Diagnostic` says what is wrong, and the caller reports
//! it.
//!
//! A command's payload holds what that command reads and nothing else, and
//! `rules` says which flags each one takes. What is typed for one command
//! and accepted by another is refused here, before anything is contacted.

const std = @import("std");
const net = @import("net_compat");

const comparison = @import("comparison/plan.zig");
const engine_mod = @import("engine.zig");
const run_policy = @import("run_policy.zig");
const logos = @import("ui/logos.zig");
const peer_mod = @import("peer.zig");
const ssh_transport = @import("ssh_transport.zig");
const stand_in = @import("stand_in.zig");
const tty = @import("tty.zig");
const wire = @import("wire.zig");

/// Devices beside the primary. More do not fit a terminal of ordinary height.
pub const max_peers: usize = 4;
const max_engine_dirs: usize = 8;
/// Engines `--vs` can name, besides the `zzz` baseline.
const max_comparators: usize = 4;

/// The engine every ratio is taken against.
pub const baseline_engine_id = "zzz";

/// Where a probe on a phone is after `adb forward tcp:7779 tcp:7779`.
pub const default_endpoint = "tcp:7779";

/// What a command line asks for. Every string borrows from the arguments.
pub const Command = union(enum) {
    help,
    /// `--logos`: whether this build has artwork; no probe, no dashboard.
    logos,
    dashboard: Dashboard,
    /// `--vs` without the word `compare`: a comparison shown on a screen.
    comparison_screen: Comparison,
    compare: Compare,
    devices: DeviceList,
    models: ModelList,
    engines: EngineList,
    ssh_check: SshCheck,
    /// `--probe-test`: what each probe answers, without the TUI.
    probe_test: ProbeTest,
};

const CommandName = std.meta.Tag(Command);

pub const Dashboard = struct {
    /// The primary device's probe, as typed. With discovery it stays the
    /// primary; with neither, the primary is at `default_endpoint`.
    endpoint: ?[]const u8 = null,
    probes: Probes = .{},
    /// Null connects only to what was typed.
    discovery: ?Discovery = null,
    workload: Workload = .{},
    /// `--model NAME|PATH`: choose without the picker, for scripted
    /// captures. Empty leaves the choice to `m`.
    model: []const u8 = "",
    engine_bin: []const u8 = "",
    engine_model: []const u8 = "",
    /// `--engine` and `--compare`: rates typed by hand, for display. Only
    /// the dashboard has them, so neither can reach a measured result.
    engine: engine_mod.Engine = .{ .name = "zzz", .tok_s = 0 },
    compare: ?engine_mod.Engine = null,
    /// `--logo NAME`: the mark of the credit plate (`ui/logos.zig`). Empty
    /// means no plate.
    logo: []const u8 = "",
    logo_at: LogoAt = .right,
    /// `--credit TEXT`: the plate's middle line. Defaults to the mark's
    /// own label when unset.
    credit: []const u8 = "",
    multi: Multi = .bands,
    /// `--show-output`: start with the OUTPUT panel open. Off by
    /// default; `[o]` toggles it either way.
    show_output: bool = false,
};

/// One device, the `zzz` baseline and the engines measured against it.
pub const Comparison = struct {
    endpoint: []const u8 = default_endpoint,
    /// Never empty: a comparison has no picker to leave the choice to.
    model: []const u8,
    /// `--vs ID[,ID...]`: engine manifests, at least one, all different and
    /// none of them the baseline.
    comparators: Comparators = .{},
    /// Measured repetitions per engine, excluding the warm-up.
    reps: u8 = 3,
    /// How the repetitions of every engine become one number.
    stat: comparison.Stat = .mean,
    workload: Workload = .{},
    engine_dirs: EngineDirs = .{},
    /// `--engine-bin`. `main` puts what it finds in its place when it is
    /// empty, and says in `engine_bin_override` whether the user named it, on
    /// the command line or in the environment: an adapter that replaces the
    /// built-in `zzz` keeps its own executable unless they did.
    engine_bin: []const u8 = "",
    engine_bin_override: bool = false,
};

pub const Compare = struct { comparison: Comparison, json: bool = false };
pub const DeviceList = struct { platform: PlatformFilter = .all, json: bool = false };
pub const ModelList = struct { json: bool = false };
pub const EngineList = struct { engine_dirs: EngineDirs = .{}, json: bool = false };
pub const SshCheck = struct { host: []const u8, json: bool = false };

/// `endpoint`, `probes` and `discovery` as in `Dashboard`.
pub const ProbeTest = struct {
    endpoint: ?[]const u8 = null,
    probes: Probes = .{},
    discovery: ?Discovery = null,
};

/// Which devices to look for, and which of those found to open: with neither
/// `devices` nor `select_all` the picker asks, and `parse` refuses both.
pub const Discovery = struct {
    platform: PlatformFilter = .all,
    devices: []const u8 = "",
    select_all: bool = false,
    /// `--replace-probe`: stop a probe another workspace left on an
    /// Android device's port instead of refusing to start. Without it,
    /// a terminal session asks and anything else refuses.
    replace_probe: bool = false,
};

/// What every engine in a run is asked to do.
pub const Workload = struct {
    /// Null is a placeholder the device is allowed to overwrite with its
    /// own core count; a value the operator typed is not.
    threads: ?u32 = null,
    n_prompt: u32 = 16,
    n_generate: u32 = 32,
    /// `--kernel`: request a kernel-selection mode for each device.
    /// Scope depends on the supplied engine; a selected mode may not
    /// affect every operation. `auto` leaves selection to the engine.
    kernel: run_policy.Kernel = .auto,
    /// `--prompt TEXT`: what the engine is asked to continue, which changes how
    /// many tokens it prefills. Empty leaves it on its synthetic sequence.
    prompt: []const u8 = "",

    pub fn policy(self: Workload) run_policy.RunPolicy {
        const defaults: run_policy.RunPolicy = .{};
        return .{
            .threads = self.threads orelse defaults.threads,
            .n_prompt = self.n_prompt,
            .n_generate = self.n_generate,
            .kernel = self.kernel,
        };
    }
};

/// `--probe LABEL:ENDPOINT`: a device beside the primary.
pub const Probe = struct { label: []const u8, endpoint: []const u8 };

pub const Probes = Repeated(Probe, max_peers);
const Comparators = Repeated([]const u8, max_comparators);
const EngineDirs = Repeated([]const u8, max_engine_dirs);

/// The values of a flag that may be given more than once, in that order.
fn Repeated(comptime T: type, comptime max: usize) type {
    return struct {
        const Self = @This();

        buffer: [max]T = undefined,
        len: usize = 0,

        /// Borrows from `self`.
        pub fn slice(self: *const Self) []const T {
            return self.buffer[0..self.len];
        }

        fn append(self: *Self, value: T) error{Full}!void {
            if (self.len == max) return error.Full;
            self.buffer[self.len] = value;
            self.len += 1;
        }
    };
}

/// How the process ends, for the scripts that run it. docs/usage.md
/// documents the codes.
pub const ExitStatus = enum(u8) {
    success = 0,
    /// The work was done and its answer is a failure: a check that did not
    /// hold, a run that broke off, a comparison in which no engine has a rate.
    failed = 1,
    /// Nothing to answer with: bad usage, or something the command needs is
    /// missing, unreadable or refused.
    setup = 2,
    interrupted = 130,

    /// The status behind an exit code a command worked out for itself.
    pub fn fromCode(code: u8) ExitStatus {
        return std.enums.fromInt(ExitStatus, code) orelse .failed;
    }
};

/// Printed by `zzzbench --help`. Lists the documented options; a test
/// checks that every option named here is one `rules` has.
pub const usage =
    \\Usage:
    \\  zzzbench [OPTIONS]                Discover devices and open the dashboard
    \\  zzzbench [OPTIONS] ENDPOINT       Connect to a running probe, e.g. tcp:7779
    \\  zzzbench devices [--json]         List available devices
    \\  zzzbench models [--json]          List catalogued models
    \\  zzzbench engines [--json]         List engine adapters
    \\  zzzbench compare ENDPOINT --model PATH --vs ID [OPTIONS]
    \\                                    Benchmark zzz against other engines
    \\  zzzbench ssh check HOST [--json]  Check an SSH host's process cleanup and liveness
    \\  zzzbench --probe-test [ENDPOINT]  Check that a probe answers, without the dashboard
    \\
    \\A command goes first, and an option it does not take is refused. ENDPOINT is
    \\tcp:PORT, tcp:HOST:PORT, ssh:HOST, ssh:HOST:DIR, or a socket path with a slash.
    \\
    \\Devices (dashboard, --probe-test):
    \\  --platform all|android|host|linux Limit discovery, also for `devices`; linux means SSH hosts
    \\  --devices ID[,ID...]              Select devices without the picker
    \\  --all                             Select every available device, up to five
    \\  --replace-probe                   Stop another workspace's probe on an Android phone
    \\  --probe LABEL:ENDPOINT            Add a device whose probe is running
    \\
    \\Run (dashboard, comparisons):
    \\  --model NAME|PATH                 Model from the catalogue; a comparison takes a path
    \\  --threads N                       Engine threads
    \\  --n-prompt-tokens N               Prompt tokens (default 16)
    \\  --n-generate-tokens N             Generated tokens (default 32)
    \\  --prompt TEXT                     Generate from text instead of benchmark tokens
    \\  --kernel auto|sdot|vector|scalar  CPU kernel to ask the engine for (default auto)
    \\  --engine-bin PATH                 Host engine executable
    \\
    \\Display (dashboard):
    \\  --show-output                     Show generated text
    \\  --engine NAME:RATE                Engine name and tok/s shown until a run replaces it
    \\  --compare NAME:RATE               Known tok/s to show beside the engine's
    \\
    \\Compare (`compare`, or the dashboard with --vs):
    \\  --vs ID[,ID...]                   Engines measured against zzz, up to four
    \\  --reps N                          Measured repetitions per engine, 1 to 16 (default 3)
    \\  --stat mean|best                  How repetitions become one number (default mean)
    \\  --engine-dir DIR                  Additional adapter manifest directory, also for `engines`
    \\
    \\  -h, --help                        Show this help
    \\
    \\Guide: https://github.com/xybrid-ai/zzz/blob/main/docs/usage.md
    \\
;
/// `linux` is the hosts listed in `ssh_hosts`.
pub const PlatformFilter = enum { all, android, ios, host, linux };

pub const LogoAt = enum { right, left, top };

/// How several devices are laid out: `bands` shows the primary large and lists
/// the rest beneath it, `race` gives each an equal column.
pub const Multi = enum { bands, race };

/// Every flag but help, which `isHelp` reads ahead of them.
const Flag = enum {
    @"--platform",
    @"--auto",
    @"--auto-android",
    @"--auto-ios",
    @"--devices",
    @"--all",
    @"--replace-probe",
    @"--probe",
    @"--model",
    @"--threads",
    @"--n-prompt-tokens",
    @"--n-generate-tokens",
    @"--prompt",
    @"--kernel",
    @"--engine-bin",
    @"--engine-model",
    @"--show-output",
    @"--engine",
    @"--compare",
    @"--multi",
    @"--logo",
    @"--logo-at",
    @"--credit",
    @"--vs",
    @"--reps",
    @"--stat",
    @"--engine-dir",
    @"--json",
    @"--probe-test",
    @"--logos",
};

const CommandSet = std.EnumSet(CommandName);

const Rule = struct {
    takes_value: bool,
    accepted_by: CommandSet,

    fn value(accepted_by: []const CommandName) Rule {
        return .{ .takes_value = true, .accepted_by = .initMany(accepted_by) };
    }

    fn bare(accepted_by: []const CommandName) Rule {
        return .{ .takes_value = false, .accepted_by = .initMany(accepted_by) };
    }
};

const opens_devices = [_]CommandName{ .dashboard, .probe_test };
const runs_engines = [_]CommandName{ .dashboard, .comparison_screen, .compare };
const compares = [_]CommandName{ .comparison_screen, .compare };

/// Which commands take each flag, and whether the argument after it is its
/// value. A command only takes what it reads.
const rules: std.EnumArray(Flag, Rule) = .init(.{
    .@"--platform" = .value(&opens_devices ++ .{.devices}),
    .@"--auto" = .bare(&opens_devices),
    .@"--auto-android" = .bare(&opens_devices ++ .{.devices}),
    .@"--auto-ios" = .bare(&opens_devices ++ .{.devices}),
    .@"--devices" = .value(&opens_devices),
    .@"--all" = .bare(&opens_devices),
    .@"--replace-probe" = .bare(&opens_devices),
    .@"--probe" = .value(&opens_devices),
    .@"--model" = .value(&runs_engines),
    .@"--threads" = .value(&runs_engines),
    .@"--n-prompt-tokens" = .value(&runs_engines),
    .@"--n-generate-tokens" = .value(&runs_engines),
    .@"--prompt" = .value(&runs_engines),
    .@"--kernel" = .value(&runs_engines),
    .@"--engine-bin" = .value(&runs_engines),
    .@"--engine-model" = .value(&.{.dashboard}),
    .@"--show-output" = .bare(&.{.dashboard}),
    .@"--engine" = .value(&.{.dashboard}),
    .@"--compare" = .value(&.{.dashboard}),
    .@"--multi" = .value(&.{.dashboard}),
    .@"--logo" = .value(&.{.dashboard}),
    .@"--logo-at" = .value(&.{.dashboard}),
    .@"--credit" = .value(&.{.dashboard}),
    .@"--vs" = .value(&compares),
    .@"--reps" = .value(&compares),
    .@"--stat" = .value(&compares),
    .@"--engine-dir" = .value(&compares ++ .{.engines}),
    .@"--json" = .bare(&.{ .compare, .devices, .models, .engines, .ssh_check }),
    .@"--probe-test" = .bare(&.{.probe_test}),
    .@"--logos" = .bare(&.{.logos}),
});

const takes_endpoint: CommandSet = .initMany(&runs_engines ++ .{.probe_test});

/// Why `parse` refused. Each is reported on one line, and `report()` is the
/// only thing here that touches stderr.
pub const Diagnostic = union(enum) {
    none,
    bad_ssh_check,
    bad_engine_spec: []const u8,
    bad_compare_spec: []const u8,
    bad_probe_spec: []const u8,
    too_many_probes: usize,
    missing_value: []const u8,
    unknown_option: []const u8,
    /// `value` is what follows the flag, if it takes one.
    flag_not_accepted: struct { flag: Flag, command: CommandName, value: []const u8 },
    word_not_accepted: struct { word: []const u8, command: CommandName },
    unknown_word: []const u8,
    /// It begins as an endpoint does, and nothing could be at it.
    bad_endpoint: []const u8,
    second_endpoint: struct { first: []const u8, second: []const u8, command: CommandName },
    /// A command word that is not the first argument. `first` is one that is.
    late_command: struct { late: CommandName, first: ?CommandName },
    devices_and_all,
    model_required,
    comparators_required,
    bad_platform: []const u8,
    bad_logo: []const u8,
    logo_has_no_plate: []const u8,
    bad_logo_at: []const u8,
    bad_multi: []const u8,
    /// Not a number from 1 to `max`.
    bad_number: struct { flag: Flag, value: []const u8, max: u32 },
    bad_kernel: []const u8,
    too_many_engine_dirs: usize,
    too_many_comparators: usize,
    bad_stat: []const u8,
    unknown_comparator: []const u8,
    baseline_comparator: []const u8,
    duplicate_comparator: []const u8,

    pub fn report(self: Diagnostic) void {
        tty.diag("{f}", .{self});
    }

    pub fn format(self: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .none => {},
            .bad_ssh_check => try w.writeAll("zzzbench: expected zzzbench ssh check HOST [--json]; HOST is an SSH alias or [user@]hostname, with any port or IPv6 address in ~/.ssh/config\n"),
            .bad_engine_spec => |s| try w.print("zzzbench: bad --engine '{f}', expected " ++ engine_mod.spec_format ++ "\n", .{tty.safe(s)}),
            .bad_compare_spec => |s| try w.print("zzzbench: bad --compare '{f}', expected " ++ engine_mod.spec_format ++ "\n", .{tty.safe(s)}),
            .bad_probe_spec => |s| try w.print("zzzbench: bad --probe spec '{f}', expected LABEL:ENDPOINT, such as phone:tcp:17880\n", .{tty.safe(s)}),
            .too_many_probes => |n| try w.print("zzzbench: too many --probe entries (max {d})\n", .{n}),
            .missing_value => |flag| try w.print("zzzbench: {s} requires a value\n", .{flag}),
            .unknown_option => |flag| try w.print("zzzbench: unknown option '{f}'\n", .{tty.safe(flag)}),
            .flag_not_accepted => |refused| {
                const flag = @tagName(refused.flag);
                const comparing = refused.command == .comparison_screen or refused.command == .compare;
                if (comparing and refused.flag == .@"--probe") {
                    const probe = peer_mod.parseSpec(refused.value);
                    return w.print(
                        "zzzbench compare: runs one device at a time — pass it as the endpoint" ++
                            " (zzzbench{s} {f} ...), not as --probe\n",
                        .{
                            if (refused.command == .compare) " compare" else "",
                            tty.safe(if (probe != null and endpointForm(probe.?.endpoint) == .whole) probe.?.endpoint else "ENDPOINT"),
                        },
                    );
                }
                if (refused.command == .dashboard and (refused.flag == .@"--reps" or refused.flag == .@"--stat")) {
                    return w.print("zzzbench: {s} needs --vs ID, the engine to compare with\n", .{flag});
                }
                try w.print("zzzbench: {s} is not accepted by {s}; ", .{ flag, commandLabel(refused.command) });
                switch (refused.flag) {
                    .@"--vs" => try w.writeAll("it starts a comparison\n"),
                    .@"--probe-test", .@"--logos" => try w.writeAll("it is a command of its own\n"),
                    else => {
                        try w.writeAll("it goes with ");
                        try writeCommands(w, rules.get(refused.flag).accepted_by);
                        try w.writeAll("\n");
                    },
                }
            },
            .word_not_accepted => |refused| {
                try w.print("zzzbench: '{f}' is not accepted by {s}; an endpoint goes with ", .{ tty.safe(refused.word), commandLabel(refused.command) });
                try writeCommands(w, takes_endpoint);
                try w.writeAll("\n");
            },
            .unknown_word => |word| {
                try w.print("zzzbench: unknown command or endpoint '{f}'; an endpoint is tcp:[HOST:]PORT", .{tty.safe(word)});
                const tcp = lacksTcp(word);
                if (tcp) try w.print(", such as tcp:{f}", .{tty.safe(word)});
                try w.writeAll(", ssh:HOST[:DIR], or a socket path with a slash");
                // With a colon it is more likely one of the others, mistyped.
                if (!tcp and word.len > 0 and std.mem.indexOfScalar(u8, word, ':') == null) try w.print(", such as ./{f}", .{tty.safe(word)});
                try w.writeAll("\n");
            },
            .bad_endpoint => |word| {
                try w.print("zzzbench: bad endpoint '{f}', expected ", .{tty.safe(word)});
                if (std.mem.startsWith(u8, word, tcp_prefix)) {
                    try w.writeAll("tcp:PORT or tcp:HOST:PORT, with a port from 1 to 65535\n");
                } else if (ssh_transport.isSsh(word)) {
                    try w.writeAll("ssh:HOST or ssh:HOST:DIR, with an absolute DIR\n");
                } else try w.print("a socket path of at most {d} bytes\n", .{socket_path_max});
            },
            .second_endpoint => |both| try w.print("zzzbench: two endpoints, '{f}' and '{f}'; {s}\n", .{
                tty.safe(both.first),
                tty.safe(both.second),
                if (both.command == .dashboard or both.command == .probe_test)
                    "add the second with --probe LABEL:ENDPOINT"
                else
                    "a comparison runs one device at a time",
            }),
            .late_command => |both| if (both.first) |first| try w.print(
                "zzzbench: two commands, {s} and {s}; run one at a time\n",
                .{ commandLabel(first), commandLabel(both.late) },
            ) else try w.print("zzzbench: a command goes first: zzzbench {s}\n", .{switch (both.late) {
                .compare => "compare ENDPOINT --model PATH --vs ID [OPTIONS]",
                .devices => "devices [OPTIONS]",
                .models => "models [OPTIONS]",
                .engines => "engines [OPTIONS]",
                .ssh_check => "ssh check HOST [--json]",
                // No word names these.
                .help, .logos, .dashboard, .comparison_screen, .probe_test => unreachable,
            }}),
            .devices_and_all => try w.writeAll("zzzbench: --devices names the devices to open and --all opens every one; use one of them\n"),
            .model_required => try w.writeAll("zzzbench compare: --model PATH is required (the path on the device)\n"),
            .comparators_required => try w.writeAll("zzzbench compare: --vs ID is required, e.g. --vs llamacpp\n"),
            .bad_platform => |s| try w.print("zzzbench: bad --platform '{f}', expected all, android, ios, host, or linux\n", .{tty.safe(s)}),
            .bad_logo => |s| if (logos.catalog.len == 0) {
                try w.print("zzzbench: artwork is not included in this build; omit --logo '{f}'.\n", .{tty.safe(s)});
            } else {
                try w.print("zzzbench: unknown --logo '{f}'. Available: ", .{tty.safe(s)});
                try logos.writeIds(w);
                try w.writeAll("\n");
            },
            .logo_has_no_plate => |s| try w.print(
                "zzzbench: --logo '{f}' has no plate-sized art — it is too detailed to" ++
                    " shrink beside the headline number. See it with --logos.\n",
                .{tty.safe(s)},
            ),
            .bad_logo_at => |s| try w.print("zzzbench: bad --logo-at '{f}', expected right, left, or top\n", .{tty.safe(s)}),
            .bad_multi => |s| try w.print("zzzbench: bad --multi '{f}', expected bands or race\n", .{tty.safe(s)}),
            .bad_kernel => |s| try w.print("zzzbench: bad --kernel '{f}', expected auto|sdot|vector|scalar\n", .{tty.safe(s)}),
            .too_many_engine_dirs => |count| try w.print("zzzbench: too many --engine-dir entries (max {d})\n", .{count}),
            .too_many_comparators => |count| try w.print("zzzbench: too many --vs engines (max {d})\n", .{count}),
            .bad_stat => |s| try w.print("zzzbench: bad --stat '{f}', expected mean or best\n", .{tty.safe(s)}),
            .unknown_comparator => |s| try w.print(
                "zzzbench: --vs '{f}' is empty; expected engine ids, e.g. --vs llamacpp\n",
                .{tty.safe(s)},
            ),
            .baseline_comparator => |s| try w.print(
                "zzzbench: --vs '{f}' is the baseline every ratio is taken against;" ++
                    " name a different engine\n",
                .{tty.safe(s)},
            ),
            .duplicate_comparator => |s| try w.print("zzzbench: --vs '{f}' named twice — one arm per engine\n", .{tty.safe(s)}),
            .bad_number => |bad| try w.print(
                "zzzbench: {s} takes a number from 1 to {d} (got '{f}')\n",
                .{ @tagName(bad.flag), bad.max, tty.safe(bad.value) },
            ),
        }
    }
};

fn commandLabel(command: CommandName) []const u8 {
    return switch (command) {
        .help => "help",
        .logos => "--logos",
        .dashboard => "the dashboard",
        .comparison_screen => "a --vs comparison",
        .compare => "compare",
        .devices => "devices",
        .models => "models",
        .engines => "engines",
        .ssh_check => "ssh check",
        .probe_test => "--probe-test",
    };
}

/// `a, b and c`.
fn writeCommands(w: *std.Io.Writer, commands: CommandSet) std.Io.Writer.Error!void {
    var left = commands.count();
    var it = commands.iterator();
    while (it.next()) |command| : (left -= 1) {
        try w.writeAll(commandLabel(command));
        if (left > 1) try w.writeAll(if (left == 2) " and " else ", ");
    }
}

const Refused = error{Refused};

/// Decide what `args`, argv[0] included, asks for. When it is refused, `diag`
/// says why; the caller decides whether and how to report it. Both borrow the
/// strings of `args`.
pub fn parse(args: []const []const u8, diag: *Diagnostic) Refused!Command {
    const arguments = args[@min(args.len, 1)..];
    const selected = try select(arguments, diag);
    if (selected.command == .help) return .help;

    var given: Given = .{};
    var i = selected.words;
    while (i < arguments.len) : (i += 1) {
        const read = readFlag(arguments[i]) orelse {
            try given.takeWord(selected.command, arguments[i], diag);
            continue;
        };
        const rule = rules.get(read.flag);
        const value: ?[]const u8 = read.value orelse if (rule.takes_value and i + 1 < arguments.len) arguments[i + 1] else null;
        if (!rule.accepted_by.contains(selected.command)) {
            return refuse(diag, .{ .flag_not_accepted = .{ .flag = read.flag, .command = selected.command, .value = value orelse "" } });
        }
        if (rule.takes_value and value == null) return refuse(diag, .{ .missing_value = @tagName(read.flag) });
        if (rule.takes_value and read.value == null) i += 1;
        try given.takeFlag(read.flag, value orelse "", diag);
    }
    return given.command(selected.command, diag);
}

fn refuse(diag: *Diagnostic, reason: Diagnostic) Refused {
    diag.* = reason;
    return error.Refused;
}

/// The command, and how many words at the start name it. Settled before any
/// flag is judged, so the order they come in makes no difference, and a
/// request for help wins over whatever is wrong with the rest.
const Selected = struct { command: CommandName, words: usize };

fn select(arguments: []const []const u8, diag: *Diagnostic) Refused!Selected {
    const word = if (arguments.len > 0) commandWord(arguments[0]) else null;
    const ssh = word != null and word.? == .ssh_check;
    var refusal: ?Diagnostic = null;
    if (ssh and (arguments.len < 2 or !std.mem.eql(u8, arguments[1], "check"))) refusal = .bad_ssh_check;

    var by_flag: CommandName = .dashboard;
    var i: usize = @intFromBool(word != null);
    while (i < arguments.len) : (i += 1) {
        const argument = arguments[i];
        if (isHelp(argument)) return .{ .command = .help, .words = 0 };
        if (readFlag(argument)) |read| {
            switch (read.flag) {
                .@"--logos" => by_flag = .logos,
                .@"--probe-test" => if (by_flag != .logos) {
                    by_flag = .probe_test;
                },
                .@"--vs" => if (by_flag == .dashboard) {
                    by_flag = .comparison_screen;
                },
                else => {},
            }
            if (rules.get(read.flag).takes_value and read.value == null) i += 1;
        } else if (refusal != null) {
            continue;
        } else if (std.mem.startsWith(u8, argument, "-")) {
            refusal = .{ .unknown_option = argument };
        } else if (!ssh) {
            if (commandWord(argument)) |late| refusal = .{ .late_command = .{ .late = late, .first = word } };
        }
    }
    if (refusal) |reason| return refuse(diag, reason);
    return .{ .command = word orelse by_flag, .words = if (ssh) 2 else @intFromBool(word != null) };
}

fn commandWord(argument: []const u8) ?CommandName {
    const words: std.StaticStringMap(CommandName) = .initComptime(.{
        .{ "devices", .devices },
        .{ "models", .models },
        .{ "engines", .engines },
        .{ "compare", .compare },
        .{ "ssh", .ssh_check },
    });
    return words.get(argument);
}

fn isHelp(argument: []const u8) bool {
    for ([_][]const u8{ "help", "--help", "-h" }) |help| {
        if (std.mem.eql(u8, argument, help)) return true;
    }
    return false;
}

/// `--platform=V` is the one flag that also carries its value.
fn readFlag(argument: []const u8) ?struct { flag: Flag, value: ?[]const u8 = null } {
    const platform = "--platform=";
    if (std.mem.startsWith(u8, argument, platform)) return .{ .flag = .@"--platform", .value = argument[platform.len..] };
    return .{ .flag = std.meta.stringToEnum(Flag, argument) orelse return null };
}

const tcp_prefix = "tcp:";
/// The last byte of a socket's address is a NUL.
const socket_path_max = @sizeOf(@FieldType(std.posix.sockaddr.un, "path")) - 1;

const EndpointForm = enum { none, malformed, whole };

/// How `word` compares to the endpoints `wire.connectEndpoint` takes:
/// `tcp:[HOST:]PORT`, `ssh:HOST[:DIR]`, a unix socket's path, or `@NAME` for
/// one in Linux's abstract namespace. A path needs a slash, so that a
/// mistyped command is not taken for a socket nobody listens on.
fn endpointForm(word: []const u8) EndpointForm {
    if (std.mem.startsWith(u8, word, tcp_prefix)) {
        const tcp = wire.parseTcpEndpoint(word) catch return .malformed;
        if (tcp.host) |host| if (!ssh_transport.validHost(host)) return .malformed;
        return if (tcp.port > 0) .whole else .malformed;
    }
    if (ssh_transport.isSsh(word)) {
        if (ssh_transport.bareHost(word) != null) return .whole;
        return if (ssh_transport.parse(word)) |_| .whole else |_| .malformed;
    }
    if (!std.mem.startsWith(u8, word, "@") and std.mem.indexOfScalar(u8, word, '/') == null) return .none;
    return if (word.len <= socket_path_max) .whole else .malformed;
}

/// Whether `word` is a TCP endpoint but for its `tcp:`, as `HOST:PORT` is.
fn lacksTcp(word: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(word, tcp_prefix)) return false;
    // A host name has at most 253 characters.
    var buf: [tcp_prefix.len + 253 + ":65535".len]u8 = undefined;
    const endpoint = std.fmt.bufPrint(&buf, tcp_prefix ++ "{s}", .{word}) catch return false;
    return endpointForm(endpoint) == .whole;
}

/// What has been read so far. Only `command` turns it into a payload.
const Given = struct {
    /// Has a place for every value the commands share; the others copy
    /// theirs out of it.
    dashboard: Dashboard = .{},
    comparators: Comparators = .{},
    reps: u8 = 3,
    stat: comparison.Stat = .mean,
    engine_dirs: EngineDirs = .{},
    json: bool = false,
    ssh_host: ?[]const u8 = null,

    fn takeWord(self: *Given, name: CommandName, word: []const u8, diag: *Diagnostic) Refused!void {
        if (name == .ssh_check) {
            if (self.ssh_host != null or !ssh_transport.validHost(word)) return refuse(diag, .bad_ssh_check);
            self.ssh_host = word;
            return;
        }
        if (!takes_endpoint.contains(name)) return refuse(diag, .{ .word_not_accepted = .{ .word = word, .command = name } });
        switch (endpointForm(word)) {
            .none => return refuse(diag, .{ .unknown_word = word }),
            .malformed => return refuse(diag, .{ .bad_endpoint = word }),
            .whole => {},
        }
        if (self.dashboard.endpoint) |first| {
            return refuse(diag, .{ .second_endpoint = .{ .first = first, .second = word, .command = name } });
        }
        self.dashboard.endpoint = word;
    }

    /// `value` is "" for a flag that takes none.
    fn takeFlag(self: *Given, flag: Flag, value: []const u8, diag: *Diagnostic) Refused!void {
        const dashboard = &self.dashboard;
        const workload = &dashboard.workload;
        switch (flag) {
            .@"--platform" => self.discovery().platform = std.meta.stringToEnum(PlatformFilter, value) orelse
                return refuse(diag, .{ .bad_platform = value }),
            .@"--auto" => _ = self.discovery(),
            .@"--auto-android" => {
                const filter = &self.discovery().platform;
                filter.* = if (filter.* == .ios) .all else .android;
            },
            .@"--auto-ios" => {
                const filter = &self.discovery().platform;
                filter.* = if (filter.* == .android) .all else .ios;
            },
            .@"--devices" => self.discovery().devices = value,
            .@"--all" => self.discovery().select_all = true,
            // It means nothing without discovery, which alone starts a probe
            // on an Android device.
            .@"--replace-probe" => self.discovery().replace_probe = true,
            .@"--probe" => {
                const probe = peer_mod.parseSpec(value) orelse return refuse(diag, .{ .bad_probe_spec = value });
                // Without its label, `ssh:HOST:DIR` also reads as a device
                // called "ssh" on a socket at the path `HOST:DIR`.
                if (ssh_transport.parse(value)) |_| return refuse(diag, .{ .bad_probe_spec = value }) else |_| {}
                switch (endpointForm(probe.endpoint)) {
                    .none => return refuse(diag, .{ .bad_probe_spec = value }),
                    .malformed => return refuse(diag, .{ .bad_endpoint = probe.endpoint }),
                    .whole => {},
                }
                dashboard.probes.append(.{ .label = probe.label, .endpoint = probe.endpoint }) catch
                    return refuse(diag, .{ .too_many_probes = max_peers });
            },
            .@"--model" => dashboard.model = value,
            .@"--threads" => workload.threads = try number(u32, flag, value, std.math.maxInt(u32), diag),
            .@"--n-prompt-tokens" => workload.n_prompt = try number(u32, flag, value, std.math.maxInt(u32), diag),
            .@"--n-generate-tokens" => workload.n_generate = try number(u32, flag, value, std.math.maxInt(u32), diag),
            .@"--prompt" => workload.prompt = value,
            .@"--kernel" => workload.kernel = run_policy.Kernel.parse(value) orelse return refuse(diag, .{ .bad_kernel = value }),
            .@"--engine-bin" => dashboard.engine_bin = value,
            .@"--engine-model" => dashboard.engine_model = value,
            .@"--show-output" => dashboard.show_output = true,
            .@"--engine" => dashboard.engine = engine_mod.parseSpec(value) orelse return refuse(diag, .{ .bad_engine_spec = value }),
            .@"--compare" => dashboard.compare = engine_mod.parseSpec(value) orelse return refuse(diag, .{ .bad_compare_spec = value }),
            .@"--multi" => dashboard.multi = std.meta.stringToEnum(Multi, value) orelse return refuse(diag, .{ .bad_multi = value }),
            .@"--logo" => {
                if (value.len > 0) {
                    const named = logos.byName(value) orelse return refuse(diag, .{ .bad_logo = value });
                    if (named.plate == null) return refuse(diag, .{ .logo_has_no_plate = value });
                }
                dashboard.logo = value;
            },
            .@"--logo-at" => dashboard.logo_at = std.meta.stringToEnum(LogoAt, value) orelse return refuse(diag, .{ .bad_logo_at = value }),
            .@"--credit" => dashboard.credit = value,
            .@"--vs" => try self.addComparators(value, diag),
            .@"--reps" => self.reps = try number(u8, flag, value, comparison.reps_max, diag),
            .@"--stat" => self.stat = comparison.Stat.parse(value) orelse return refuse(diag, .{ .bad_stat = value }),
            .@"--engine-dir" => self.engine_dirs.append(value) catch return refuse(diag, .{ .too_many_engine_dirs = max_engine_dirs }),
            .@"--json" => self.json = true,
            // `select` has read them.
            .@"--probe-test", .@"--logos" => {},
        }
    }

    /// Asked for by any flag that says something about it.
    fn discovery(self: *Given) *Discovery {
        if (self.dashboard.discovery == null) self.dashboard.discovery = .{};
        return &self.dashboard.discovery.?;
    }

    /// `--vs a,b` and `--vs a --vs b` mean the same thing.
    fn addComparators(self: *Given, list: []const u8, diag: *Diagnostic) Refused!void {
        const before = self.comparators.len;
        var ids = std.mem.splitScalar(u8, list, ',');
        while (ids.next()) |raw| {
            const id = std.mem.trim(u8, raw, " ");
            if (id.len == 0) continue;
            // The baseline is arm 0 already.
            if (std.mem.eql(u8, id, baseline_engine_id)) return refuse(diag, .{ .baseline_comparator = id });
            // Two arms with one id would write the same receipt paths.
            for (self.comparators.slice()) |existing| {
                if (std.mem.eql(u8, id, existing)) return refuse(diag, .{ .duplicate_comparator = id });
            }
            self.comparators.append(id) catch return refuse(diag, .{ .too_many_comparators = max_comparators });
        }
        if (self.comparators.len == before) return refuse(diag, .{ .unknown_comparator = list });
    }

    fn command(self: *const Given, name: CommandName, diag: *Diagnostic) Refused!Command {
        const shared = &self.dashboard;
        if (shared.discovery) |wanted| if (wanted.devices.len > 0 and wanted.select_all) return refuse(diag, .devices_and_all);
        return switch (name) {
            .help => .help,
            .logos => .logos,
            .dashboard => {
                var dashboard = shared.*;
                // Nothing to connect to was typed, so look for it. Dashboard
                // options keep the same flow as a bare launch.
                if (dashboard.endpoint == null and dashboard.probes.len == 0 and dashboard.discovery == null) dashboard.discovery = .{};
                return .{ .dashboard = dashboard };
            },
            .comparison_screen => .{ .comparison_screen = try self.comparisonPayload(diag) },
            .compare => .{ .compare = .{ .comparison = try self.comparisonPayload(diag), .json = self.json } },
            .devices => .{ .devices = .{
                .platform = if (shared.discovery) |wanted| wanted.platform else .all,
                .json = self.json,
            } },
            .models => .{ .models = .{ .json = self.json } },
            .engines => .{ .engines = .{ .engine_dirs = self.engine_dirs, .json = self.json } },
            .ssh_check => .{ .ssh_check = .{
                .host = self.ssh_host orelse return refuse(diag, .bad_ssh_check),
                .json = self.json,
            } },
            .probe_test => .{ .probe_test = .{
                .endpoint = shared.endpoint,
                .probes = shared.probes,
                .discovery = shared.discovery,
            } },
        };
    }

    fn comparisonPayload(self: *const Given, diag: *Diagnostic) Refused!Comparison {
        const shared = &self.dashboard;
        if (shared.model.len == 0) return refuse(diag, .model_required);
        if (self.comparators.len == 0) return refuse(diag, .comparators_required);
        return .{
            .endpoint = shared.endpoint orelse default_endpoint,
            .model = shared.model,
            .comparators = self.comparators,
            .reps = self.reps,
            .stat = self.stat,
            .workload = shared.workload,
            .engine_dirs = self.engine_dirs,
            .engine_bin = shared.engine_bin,
        };
    }
};

/// The number `value` is, from 1 to `max`.
fn number(comptime T: type, flag: Flag, value: []const u8, max: T, diag: *Diagnostic) Refused!T {
    const parsed = std.fmt.parseInt(T, value, 10) catch 0;
    if (parsed == 0 or parsed > max) return refuse(diag, .{ .bad_number = .{ .flag = flag, .value = value, .max = max } });
    return parsed;
}

fn parseForTest(args: []const []const u8) Refused!Command {
    var diag: Diagnostic = .none;
    return parse(args, &diag);
}

fn dashboardFor(args: []const []const u8) Refused!Dashboard {
    return (try parseForTest(args)).dashboard;
}

/// Why `args` is refused.
fn refusalOf(args: []const []const u8) !Diagnostic {
    var diag: Diagnostic = .none;
    if (parse(args, &diag)) |command| {
        std.debug.print("accepted as {s}\n", .{@tagName(command)});
        return error.TestExpectedRefusal;
    } else |_| return diag;
}

test "SSH check parses before endpoints and refuses unrelated flags" {
    for ([_][]const []const u8{
        &.{ "zzzbench", "ssh", "check", "pi@host", "--json" },
        &.{ "zzzbench", "ssh", "check", "--json", "pi@host" },
    }) |args| {
        const check = (try parseForTest(args)).ssh_check;
        try std.testing.expectEqualStrings("pi@host", check.host);
        try std.testing.expect(check.json);
    }
    // Every word after `ssh check` is a host, whatever else it could name.
    try std.testing.expectEqualStrings("devices", (try parseForTest(&.{ "zzzbench", "ssh", "check", "devices" })).ssh_check.host);
    for ([_][]const []const u8{
        &.{ "zzzbench", "ssh" },
        &.{ "zzzbench", "ssh", "check" },
        &.{ "zzzbench", "ssh", "pi" },
        &.{ "zzzbench", "ssh", "check", "pi", "other" },
        &.{ "zzzbench", "ssh", "check", "pi:2222" },
        &.{ "zzzbench", "ssh", "check", "pi\u{9b}2J" },
        &.{ "zzzbench", "ssh", "check", "pi\x9b2J" },
        &.{ "zzzbench", "ssh", "check", "@pi" },
    }) |args| {
        try std.testing.expectEqual(Diagnostic.bad_ssh_check, try refusalOf(args));
    }
    try std.testing.expectEqualStrings("-oProxyCommand=bad", (try refusalOf(&.{ "zzzbench", "ssh", "check", "-oProxyCommand=bad" })).unknown_option);
    try std.testing.expectEqual(Flag.@"--auto", (try refusalOf(&.{ "zzzbench", "ssh", "check", "pi", "--auto" })).flag_not_accepted.flag);
}

test "help is a command, not an endpoint or an unknown option" {
    for ([_][]const u8{ "help", "--help", "-h" }) |help| {
        // It wins over everything else on the line, right or wrong.
        for ([_][]const []const u8{
            &.{ "zzzbench", help },
            &.{ "zzzbench", "compare", help },
            &.{ "zzzbench", "devices", "--threads", "4", help },
            &.{ "zzzbench", "tcp:9000", "tcp:9001", help },
            &.{ "zzzbench", "--bogus", help, "devices" },
            &.{ "zzzbench", "ssh", help },
            &.{ "zzzbench", "ssh", "check", help },
        }) |args| {
            try std.testing.expectEqual(CommandName.help, try parseForTest(args));
        }
        // As a flag's value it is only that.
        try std.testing.expectEqualStrings(help, (try dashboardFor(&.{ "zzzbench", "--prompt", help })).workload.prompt);
    }
}

test "every option in the help text is one the parser accepts" {
    var checked: usize = 0;
    var words = std.mem.tokenizeAny(u8, usage, " \n[](),|");
    while (words.next()) |word| {
        if (!std.mem.startsWith(u8, word, "--") or isHelp(word)) continue;
        errdefer std.debug.print("{s}\n", .{word});
        try std.testing.expect(std.meta.stringToEnum(Flag, word) != null);
        checked += 1;
    }
    try std.testing.expect(checked >= 15);
}

test "the help text names the limits of --reps and --vs" {
    try std.testing.expect(std.mem.indexOf(u8, usage, std.fmt.comptimePrint("per engine, 1 to {d} (default 3)\n", .{comparison.reps_max})) != null);
    try std.testing.expectEqual(4, max_comparators);
    try std.testing.expect(std.mem.indexOf(u8, usage, "against zzz, up to four\n") != null);
}

test "each command takes the flags it reads and refuses every other" {
    const Column = struct { command: CommandName, args: []const []const u8 };
    const columns = [_]Column{
        .{ .command = .dashboard, .args = &.{} },
        .{ .command = .comparison_screen, .args = &.{ "--model", "m", "--vs", "other" } },
        .{ .command = .compare, .args = &.{ "compare", "--model", "m", "--vs", "other" } },
        .{ .command = .devices, .args = &.{"devices"} },
        .{ .command = .models, .args = &.{"models"} },
        .{ .command = .engines, .args = &.{"engines"} },
        .{ .command = .ssh_check, .args = &.{ "ssh", "check", "pi" } },
        .{ .command = .probe_test, .args = &.{"--probe-test"} },
        .{ .command = .logos, .args = &.{"--logos"} },
    };
    // Written out by hand, not derived from `rules`: a column per command, in
    // the order above, and an x where it takes the flag.
    const Row = struct { args: []const []const u8, taken: *const [columns.len]u8 };
    const rows = [_]Row{
        .{ .args = &.{ "--platform", "host" }, .taken = "x..x...x." },
        .{ .args = &.{"--platform=host"}, .taken = "x..x...x." },
        .{ .args = &.{"--auto"}, .taken = "x......x." },
        .{ .args = &.{"--auto-android"}, .taken = "x..x...x." },
        .{ .args = &.{"--auto-ios"}, .taken = "x..x...x." },
        .{ .args = &.{ "--devices", "pixel" }, .taken = "x......x." },
        .{ .args = &.{"--all"}, .taken = "x......x." },
        .{ .args = &.{"--replace-probe"}, .taken = "x......x." },
        .{ .args = &.{ "--probe", "pi:tcp:7780" }, .taken = "x......x." },
        .{ .args = &.{ "--model", "m" }, .taken = "xxx......" },
        .{ .args = &.{ "--threads", "4" }, .taken = "xxx......" },
        .{ .args = &.{ "--n-prompt-tokens", "8" }, .taken = "xxx......" },
        .{ .args = &.{ "--n-generate-tokens", "8" }, .taken = "xxx......" },
        .{ .args = &.{ "--prompt", "Hello" }, .taken = "xxx......" },
        .{ .args = &.{ "--kernel", "sdot" }, .taken = "xxx......" },
        .{ .args = &.{ "--engine-bin", "/runtime/zzz" }, .taken = "xxx......" },
        .{ .args = &.{ "--engine-model", "m" }, .taken = "x........" },
        .{ .args = &.{"--show-output"}, .taken = "x........" },
        .{ .args = &.{ "--engine", "zzz:20" }, .taken = "x........" },
        .{ .args = &.{ "--compare", "other:5" }, .taken = "x........" },
        .{ .args = &.{ "--multi", "race" }, .taken = "x........" },
        // This build has no artwork to name.
        .{ .args = &.{ "--logo", "" }, .taken = "x........" },
        .{ .args = &.{ "--logo-at", "left" }, .taken = "x........" },
        .{ .args = &.{ "--credit", "text" }, .taken = "x........" },
        .{ .args = &.{ "--vs", "second" }, .taken = ".xx......" },
        .{ .args = &.{ "--reps", "2" }, .taken = ".xx......" },
        .{ .args = &.{ "--stat", "best" }, .taken = ".xx......" },
        .{ .args = &.{ "--engine-dir", "/team" }, .taken = ".xx..x..." },
        .{ .args = &.{"--json"}, .taken = "..xxxxx.." },
        .{ .args = &.{"--probe-test"}, .taken = ".......x." },
        .{ .args = &.{"--logos"}, .taken = "........x" },
    };
    var covered: std.EnumSet(Flag) = .initEmpty();
    for (rows) |row| {
        const flag = readFlag(row.args[0]).?.flag;
        covered.insert(flag);
        // These choose the command, so there is no refusal to name them in.
        const chooses = flag == .@"--vs" or flag == .@"--probe-test" or flag == .@"--logos";
        for (columns, row.taken) |column, mark| {
            // Before the command's own flags and after them; never before the
            // words that name it.
            const words: usize = switch (column.command) {
                .ssh_check => 2,
                .compare, .devices, .models, .engines => 1,
                else => 0,
            };
            for ([_]usize{ words, column.args.len }) |at| {
                const args = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{"zzzbench"}, column.args[0..at], row.args, column.args[at..] });
                defer std.testing.allocator.free(args);
                errdefer std.debug.print("{s} with {s}\n", .{ @tagName(column.command), row.args[0] });
                var diag: Diagnostic = .none;
                if (parse(args, &diag)) |command| {
                    try std.testing.expectEqual(mark == 'x', command == column.command);
                    // Only a flag that chooses a command may lead to another.
                    try std.testing.expect(mark == 'x' or chooses);
                } else |_| {
                    try std.testing.expectEqual('.', mark);
                    if (chooses) continue;
                    try std.testing.expectEqual(flag, diag.flag_not_accepted.flag);
                    try std.testing.expectEqual(column.command, diag.flag_not_accepted.command);
                }
            }
        }
    }
    try std.testing.expectEqual(std.EnumSet(Flag).initFull(), covered);
}

test "a typed rate reaches the dashboard and no other command" {
    const shown = try dashboardFor(&.{ "zzzbench", "--engine", "zzz:20.41", "tcp:9000", "--compare", "other:5" });
    try std.testing.expectEqual(20.41, shown.engine.tok_s);
    try std.testing.expectEqual(5, shown.compare.?.tok_s);

    for ([_][]const []const u8{
        &.{ "--model", "m", "--vs", "other" },
        &.{ "compare", "--model", "m", "--vs", "other" },
        &.{"devices"},
        &.{"models"},
        &.{"engines"},
        &.{ "ssh", "check", "pi" },
        &.{"--probe-test"},
        &.{"--logos"},
    }) |command| {
        for ([_][]const []const u8{ &.{ "--engine", "zzz:20" }, &.{ "--compare", "other:5" } }) |rate| {
            for ([_][2][]const []const u8{ .{ command, rate }, .{ rate, command } }) |order| {
                const args = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{"zzzbench"}, order[0], order[1] });
                defer std.testing.allocator.free(args);
                errdefer std.debug.print("{s} {s}\n", .{ args[1], args[2] });
                switch (try refusalOf(args)) {
                    .flag_not_accepted => |refused| try std.testing.expectEqualStrings(rate[0], @tagName(refused.flag)),
                    // The rate came before the word that names the command.
                    .late_command => |refused| try std.testing.expectEqualStrings(command[0], commandLabel(refused.late)[0..command[0].len]),
                    else => return error.TestUnexpectedResult,
                }
            }
        }
    }
    // Nor could one be passed on: no other payload has a field for it.
    inline for (std.meta.fields(Command)) |field| {
        try std.testing.expectEqual(std.mem.eql(u8, field.name, "dashboard"), comptime holdsRate(field.type));
    }
}

fn holdsRate(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |optional| holdsRate(optional.child),
        .@"struct" => |info| {
            if (T == engine_mod.Engine) return true;
            for (info.fields) |field| if (holdsRate(field.type)) return true;
            return false;
        },
        else => false,
    };
}

test "a bare endpoint is positional and stays the primary" {
    const typed = try dashboardFor(&.{ "zzzbench", "tcp:9000" });
    try std.testing.expectEqualStrings("tcp:9000", typed.endpoint.?);
    try std.testing.expectEqual(null, typed.discovery);
    try std.testing.expectEqual(0, typed.probes.len);
}

test "an endpoint is known by its form, and any other bare word is refused" {
    for ([_][]const u8{
        "tcp:7779",          "tcp:192.0.2.2:7779", "tcp:iphone.example:7779", "ssh:pi",        "ssh:bench@board.example",
        "ssh:pi:/srv/zzz",   "/tmp/zzzprobe.sock", "./probe.sock",            "../probe.sock", "run/probe.sock",
        "@abstract-example",
    }) |endpoint| {
        errdefer std.debug.print("{s}\n", .{endpoint});
        try std.testing.expectEqualStrings(endpoint, (try dashboardFor(&.{ "zzzbench", endpoint })).endpoint.?);
        try std.testing.expectEqualStrings(endpoint, (try parseForTest(&.{ "zzzbench", endpoint, "--model", "m", "--vs", "other" })).comparison_screen.endpoint);
        try std.testing.expectEqualStrings(endpoint, (try parseForTest(&.{ "zzzbench", "compare", "--model", "m", "--vs", "other", endpoint })).compare.comparison.endpoint);
        try std.testing.expectEqualStrings(endpoint, (try parseForTest(&.{ "zzzbench", "--probe-test", endpoint })).probe_test.endpoint.?);
    }
    for ([_][]const u8{ "probe.sock", "devcies", "7779", "192.0.2.2:7779", "TCP:7779", "check", "tcp", "" }) |word| {
        errdefer std.debug.print("{s}\n", .{word});
        try std.testing.expectEqualStrings(word, (try refusalOf(&.{ "zzzbench", word })).unknown_word);
        try std.testing.expectEqualStrings(word, (try refusalOf(&.{ "zzzbench", "compare", word, "--model", "m", "--vs", "other" })).unknown_word);
    }
    for ([_][]const u8{ "devices", "models", "engines", "--logos" }) |command| {
        for ([_][]const u8{ "tcp:7779", "word" }) |word| {
            const refused = (try refusalOf(&.{ "zzzbench", command, word })).word_not_accepted;
            try std.testing.expectEqualStrings(word, refused.word);
            try std.testing.expectEqualStrings(command, commandLabel(refused.command));
        }
    }
}

test "an endpoint nothing could be at is refused where it is typed" {
    const at_limit = "/" ++ "a" ** (socket_path_max - 1);
    for ([_][]const u8{ "tcp:1", "tcp:65535", "tcp:192.0.2.2:65535", at_limit }) |endpoint| {
        try std.testing.expectEqualStrings(endpoint, (try dashboardFor(&.{ "zzzbench", endpoint })).endpoint.?);
    }
    for ([_][]const u8{
        "tcp:",            "tcp:0",         "tcp:65536", "tcp:99999", "tcp:-1",  "tcp:abc",        "tcp::7779",
        "tcp:a b:7779",    "tcp:pi:",       "ssh:",      "ssh:a b",   "ssh:pi:", "ssh:pi:srv/zzz", "ssh::/srv/zzz",
        "ssh:-oExample=1", at_limit ++ "a",
    }) |endpoint| {
        errdefer std.debug.print("{s}\n", .{endpoint});
        try std.testing.expectEqualStrings(endpoint, (try refusalOf(&.{ "zzzbench", endpoint })).bad_endpoint);
        try std.testing.expectEqualStrings(endpoint, (try refusalOf(&.{ "zzzbench", "--platform", "android", "--all", endpoint })).bad_endpoint);
        try std.testing.expectEqualStrings(endpoint, (try refusalOf(&.{ "zzzbench", "compare", endpoint, "--model", "m", "--vs", "other" })).bad_endpoint);
        const probe = try std.mem.concat(std.testing.allocator, u8, &.{ "phone:", endpoint });
        defer std.testing.allocator.free(probe);
        try std.testing.expectEqualStrings(endpoint, (try refusalOf(&.{ "zzzbench", "--probe", probe })).bad_endpoint);
    }
}

test "--probe without its label or its endpoint's form is refused, not taken for a socket" {
    for ([_][]const u8{
        "tcp:17880", "tcp:192.0.2.2:17880", "ssh:pi", "ssh:pi:/srv/zzz", "phone:probe.sock", "phone:17880",
        "phone:",    ":tcp:17880",          "phone",
    }) |spec| {
        errdefer std.debug.print("{s}\n", .{spec});
        try std.testing.expectEqualStrings(spec, (try refusalOf(&.{ "zzzbench", "--probe", spec })).bad_probe_spec);
    }
    // A label may be any word, one that begins an endpoint included.
    for ([_][2][]const u8{
        .{ "phone", "tcp:17880" },     .{ "tcp", "tcp:17880" },      .{ "ssh", "ssh:pi:/srv/zzz" },
        .{ "ssh", "/tmp/probe.sock" }, .{ "phone", "./probe.sock" }, .{ "phone", "@abstract-example" },
    }) |case| {
        const spec = try std.mem.concat(std.testing.allocator, u8, &.{ case[0], ":", case[1] });
        defer std.testing.allocator.free(spec);
        errdefer std.debug.print("{s}\n", .{spec});
        const probe = (try dashboardFor(&.{ "zzzbench", "--probe", spec })).probes.slice()[0];
        try std.testing.expectEqualStrings(case[0], probe.label);
        try std.testing.expectEqualStrings(case[1], probe.endpoint);
    }
}

test "a second endpoint is refused, naming both" {
    for ([_][]const []const u8{
        &.{ "zzzbench", "tcp:1", "tcp:2" },
        &.{ "zzzbench", "tcp:1", "--platform", "android", "tcp:2" },
        &.{ "zzzbench", "--probe-test", "tcp:1", "tcp:2" },
        &.{ "zzzbench", "compare", "tcp:1", "tcp:2", "--model", "m", "--vs", "other" },
        &.{ "zzzbench", "tcp:1", "--model", "m", "--vs", "other", "tcp:2" },
    }) |args| {
        const both = (try refusalOf(args)).second_endpoint;
        try std.testing.expectEqualStrings("tcp:1", both.first);
        try std.testing.expectEqualStrings("tcp:2", both.second);
    }
}

test "a command word goes first, and there is only one" {
    inline for (.{ .devices, .models, .engines, .compare, .ssh_check }) |command| {
        const word = if (command == .ssh_check) "ssh" else @tagName(command);
        for ([_][]const []const u8{
            &.{ "zzzbench", "--json", word },
            &.{ "zzzbench", "--platform", "android", word },
            &.{ "zzzbench", "tcp:9000", word, "--json" },
        }) |args| {
            const late = (try refusalOf(args)).late_command;
            try std.testing.expectEqual(command, late.late);
            try std.testing.expectEqual(null, late.first);
        }
        try std.testing.expectEqual(.models, (try refusalOf(&.{ "zzzbench", "models", word })).late_command.first.?);
        // As a flag's value it is only that.
        try std.testing.expectEqualStrings(word, (try dashboardFor(&.{ "zzzbench", "--model", word })).model);
    }
}

test "every refusal is one line that nothing typed can break or colour" {
    const attack = "\x1b[2J\nx";
    var buf: [1024]u8 = undefined;
    for ([_][]const []const u8{
        &.{attack},                                                               &.{"-" ++ attack},
        &.{ "/" ++ attack, "/" ++ attack },                                       &.{ "devices", attack },
        &.{ "--engine", attack },                                                 &.{ "--compare", attack },
        &.{ "--probe", attack },                                                  &.{ "--platform", attack },
        &.{ "tcp:" ++ attack, "--all" },                                          &.{ "--probe", "pi:ssh:" ++ attack },
        &.{ "--threads", attack },                                                &.{ "--kernel", attack },
        &.{ "--multi", attack },                                                  &.{ "--logo", attack },
        &.{ "--logo-at", attack },                                                &.{ "compare", "--stat", attack },
        &.{ "compare", "--reps", attack },                                        &.{ "compare", "--vs", attack ++ "," ++ attack },
        &.{ "compare", "--probe", "pi:/" ++ attack },                             &.{ "ssh", "check", attack },
        &.{ "--vs", "," },                                                        &.{ "--vs", "zzz" },
        &.{ "compare", "--model", "m" },                                          &.{ "compare", "--vs", "other" },
        &.{ "--json", "devices" },                                                &.{ "models", "devices" },
        &.{"--threads"},                                                          &.{ "--reps", "3" },
        &.{ "--probe-test", "--logos" },                                          &.{ "devices", "--vs", "other" },
        &.{ "tcp:1", "--model", "m", "--vs", "other", "tcp:2" },                  &.{ "--vs", "a,b,c,d,e" },
        &([_][]const u8{"engines"} ++ [_][]const u8{ "--engine-dir", "d" } ** 9), &([_][]const u8{ "--probe", "pi:tcp:1" } ** 5),
    }) |arguments| {
        const args = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{"zzzbench"}, arguments });
        defer std.testing.allocator.free(args);
        const refusal = try refusalOf(args);
        const line = try std.fmt.bufPrint(&buf, "{f}", .{refusal});
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(refusal), line });
        try std.testing.expect(std.mem.startsWith(u8, line, "zzzbench"));
        try std.testing.expectEqual(line.len - 1, std.mem.indexOfScalar(u8, line, '\n'));
        try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, line, 0x1b));
    }
}

test "a refusal names the flag and what takes it, or what to type instead" {
    const Case = struct { args: []const []const u8, line: []const u8 };
    var buf: [512]u8 = undefined;
    for ([_]Case{
        .{ .args = &.{ "zzzbench", "devices", "--engine", "zzz:20" }, .line = "zzzbench: --engine is not accepted by devices; it goes with the dashboard\n" },
        .{ .args = &.{ "zzzbench", "--json" }, .line = "zzzbench: --json is not accepted by the dashboard; it goes with compare, devices, models, engines and ssh check\n" },
        .{ .args = &.{ "zzzbench", "models", "--threads", "4" }, .line = "zzzbench: --threads is not accepted by models; it goes with the dashboard, a --vs comparison and compare\n" },
        .{ .args = &.{ "zzzbench", "--reps", "3" }, .line = "zzzbench: --reps needs --vs ID, the engine to compare with\n" },
        .{ .args = &.{ "zzzbench", "--stat", "best" }, .line = "zzzbench: --stat needs --vs ID, the engine to compare with\n" },
        .{ .args = &.{ "zzzbench", "models", "--vs", "other" }, .line = "zzzbench: --vs is not accepted by models; it starts a comparison\n" },
        .{ .args = &.{ "zzzbench", "compare", "--probe-test" }, .line = "zzzbench: --probe-test is not accepted by compare; it is a command of its own\n" },
        .{ .args = &.{ "zzzbench", "compare", "--probe", "pi:tcp:7780" }, .line = "zzzbench compare: runs one device at a time — pass it as the endpoint (zzzbench compare tcp:7780 ...), not as --probe\n" },
        .{ .args = &.{ "zzzbench", "--vs", "other", "--probe", "pi:tcp:7780" }, .line = "zzzbench compare: runs one device at a time — pass it as the endpoint (zzzbench tcp:7780 ...), not as --probe\n" },
        .{ .args = &.{ "zzzbench", "compare", "--probe" }, .line = "zzzbench compare: runs one device at a time — pass it as the endpoint (zzzbench compare ENDPOINT ...), not as --probe\n" },
        .{ .args = &.{ "zzzbench", "engines", "tcp:7780" }, .line = "zzzbench: 'tcp:7780' is not accepted by engines; an endpoint goes with the dashboard, a --vs comparison, compare and --probe-test\n" },
        .{ .args = &.{ "zzzbench", "probe.sock" }, .line = "zzzbench: unknown command or endpoint 'probe.sock'; an endpoint is tcp:[HOST:]PORT, ssh:HOST[:DIR], or a socket path with a slash, such as ./probe.sock\n" },
        .{ .args = &.{ "zzzbench", "192.0.2.5:7779" }, .line = "zzzbench: unknown command or endpoint '192.0.2.5:7779'; an endpoint is tcp:[HOST:]PORT, such as tcp:192.0.2.5:7779, ssh:HOST[:DIR], or a socket path with a slash\n" },
        .{ .args = &.{ "zzzbench", "7779" }, .line = "zzzbench: unknown command or endpoint '7779'; an endpoint is tcp:[HOST:]PORT, such as tcp:7779, ssh:HOST[:DIR], or a socket path with a slash\n" },
        .{ .args = &.{ "zzzbench", "TCP:7779" }, .line = "zzzbench: unknown command or endpoint 'TCP:7779'; an endpoint is tcp:[HOST:]PORT, ssh:HOST[:DIR], or a socket path with a slash\n" },
        .{ .args = &.{ "zzzbench", "tcp:99999" }, .line = "zzzbench: bad endpoint 'tcp:99999', expected tcp:PORT or tcp:HOST:PORT, with a port from 1 to 65535\n" },
        .{ .args = &.{ "zzzbench", "ssh:pi:srv" }, .line = "zzzbench: bad endpoint 'ssh:pi:srv', expected ssh:HOST or ssh:HOST:DIR, with an absolute DIR\n" },
        .{ .args = &.{ "zzzbench", "--probe", "tcp:17880" }, .line = "zzzbench: bad --probe spec 'tcp:17880', expected LABEL:ENDPOINT, such as phone:tcp:17880\n" },
        .{ .args = &.{ "zzzbench", "tcp:1", "tcp:2" }, .line = "zzzbench: two endpoints, 'tcp:1' and 'tcp:2'; add the second with --probe LABEL:ENDPOINT\n" },
        .{ .args = &.{ "zzzbench", "compare", "tcp:1", "tcp:2" }, .line = "zzzbench: two endpoints, 'tcp:1' and 'tcp:2'; a comparison runs one device at a time\n" },
        .{ .args = &.{ "zzzbench", "--json", "devices" }, .line = "zzzbench: a command goes first: zzzbench devices [OPTIONS]\n" },
        .{ .args = &.{ "zzzbench", "--json", "ssh", "check", "pi" }, .line = "zzzbench: a command goes first: zzzbench ssh check HOST [--json]\n" },
        .{ .args = &.{ "zzzbench", "devices", "models" }, .line = "zzzbench: two commands, devices and models; run one at a time\n" },
        .{ .args = &.{ "zzzbench", "compare" }, .line = "zzzbench compare: --model PATH is required (the path on the device)\n" },
        .{ .args = &.{ "zzzbench", "compare", "--model", "m" }, .line = "zzzbench compare: --vs ID is required, e.g. --vs llamacpp\n" },
        .{ .args = &.{ "zzzbench", "compare", "--reps", "17" }, .line = "zzzbench: --reps takes a number from 1 to 16 (got '17')\n" },
        .{ .args = &.{ "zzzbench", "--devices", "pixel", "--all" }, .line = "zzzbench: --devices names the devices to open and --all opens every one; use one of them\n" },
        .{ .args = &.{ "zzzbench", "--threads", "0" }, .line = "zzzbench: --threads takes a number from 1 to 4294967295 (got '0')\n" },
        .{ .args = &.{ "zzzbench", "--threads", "four" }, .line = "zzzbench: --threads takes a number from 1 to 4294967295 (got 'four')\n" },
        .{ .args = &.{ "zzzbench", "--n-prompt-tokens", "4294967296" }, .line = "zzzbench: --n-prompt-tokens takes a number from 1 to 4294967295 (got '4294967296')\n" },
        .{ .args = &.{ "zzzbench", "--n-generate-tokens", "99999999999999999999" }, .line = "zzzbench: --n-generate-tokens takes a number from 1 to 4294967295 (got '99999999999999999999')\n" },
    }) |case| {
        try std.testing.expectEqualStrings(case.line, try std.fmt.bufPrint(&buf, "{f}", .{try refusalOf(case.args)}));
    }
}

test "every example in the documentation parses" {
    const engine_bin = "/absolute/path/to/zzz";
    const model = "/absolute/path/to/model.gguf";
    const adapters = "/absolute/path/to/adapters";
    const Example = struct { command: CommandName, args: []const []const u8 };
    for ([_]Example{
        // README.md
        .{ .command = .dashboard, .args = &.{} },
        .{ .command = .dashboard, .args = &.{ "--platform", "android", "--model", "example-model", "--threads", "4", "--n-prompt-tokens", "256", "--n-generate-tokens", "64" } },
        .{ .command = .dashboard, .args = &.{ "--platform", "host" } },
        // docs/usage.md
        .{ .command = .help, .args = &.{"--help"} },
        .{ .command = .dashboard, .args = &.{ "--platform", "android" } },
        .{ .command = .dashboard, .args = &.{ "--platform", "linux" } },
        .{ .command = .devices, .args = &.{ "devices", "--json" } },
        .{ .command = .dashboard, .args = &.{ "--devices", "DEVICE_ID" } },
        .{ .command = .dashboard, .args = &.{ "--devices", "DEVICE_ID,OTHER_ID" } },
        .{ .command = .dashboard, .args = &.{"--all"} },
        .{ .command = .dashboard, .args = &.{"--replace-probe"} },
        .{ .command = .dashboard, .args = &.{"tcp:17879"} },
        .{ .command = .dashboard, .args = &.{ "tcp:17879", "--probe", "phone:tcp:17880" } },
        .{ .command = .probe_test, .args = &.{ "--probe-test", "tcp:17879" } },
        .{ .command = .dashboard, .args = &.{ "--devices", "ssh:my-pi" } },
        .{ .command = .dashboard, .args = &.{"ssh:my-pi"} },
        .{ .command = .dashboard, .args = &.{"ssh:my-pi:/srv/zzz"} },
        .{ .command = .ssh_check, .args = &.{ "ssh", "check", "my-pi", "--json" } },
        .{ .command = .models, .args = &.{ "models", "--json" } },
        .{ .command = .dashboard, .args = &.{ "--model", "example-model", "--threads", "4", "--n-prompt-tokens", "256", "--n-generate-tokens", "64" } },
        .{ .command = .dashboard, .args = &.{ "--model", "example-model", "--prompt", "Explain gravity", "--show-output" } },
        .{ .command = .compare, .args = &.{ "compare", "tcp:17879", "--engine-bin", engine_bin, "--model", model, "--vs", "llamacpp", "--reps", "3" } },
        .{ .command = .comparison_screen, .args = &.{ "tcp:17879", "--engine-bin", engine_bin, "--model", model, "--vs", "llamacpp", "--reps", "3" } },
        .{ .command = .compare, .args = &.{ "compare", "ssh:bench@board.example", "--model", model, "--vs", "llamacpp" } },
        .{ .command = .engines, .args = &.{ "engines", "--json" } },
        .{ .command = .dashboard, .args = &.{ "--compare", "example-engine:18.5" } },
        .{ .command = .dashboard, .args = &.{ "--engine", "example-engine:18.5" } },
        .{ .command = .devices, .args = &.{ "devices", "--platform", "android" } },
        .{ .command = .dashboard, .args = &.{"./probe.sock"} },
        .{ .command = .dashboard, .args = &.{ "--probe", "phone:./probe.sock" } },
        // docs/installation.md and docs/engine.md
        .{ .command = .dashboard, .args = &.{ "--engine-bin", engine_bin } },
        // docs/adapters.md and CONTRIBUTING.md
        .{ .command = .engines, .args = &.{"engines"} },
        .{ .command = .engines, .args = &.{ "engines", "--json", "--engine-dir", adapters } },
        .{ .command = .compare, .args = &.{ "compare", "tcp:17879", "--engine-bin", engine_bin, "--model", model, "--engine-dir", adapters, "--vs", "example-json", "--reps", "3" } },
        // main.zig
        .{ .command = .dashboard, .args = &.{"/tmp/zzzprobe.sock"} },
    }) |example| {
        const args = try std.mem.concat(std.testing.allocator, []const u8, &.{ &.{"zzzbench"}, example.args });
        defer std.testing.allocator.free(args);
        var diag: Diagnostic = .none;
        errdefer std.debug.print("{f}", .{diag});
        try std.testing.expectEqual(example.command, std.meta.activeTag(try parse(args, &diag)));
    }
}

test "probe entries are kept in order beside the default primary" {
    const opts = try dashboardFor(&.{ "zzzbench", "--probe", "pixel:tcp:7780", "--probe", "mac:tcp:7781" });
    const probes = opts.probes.slice();
    try std.testing.expectEqual(2, probes.len);
    try std.testing.expectEqualStrings("pixel", probes[0].label);
    try std.testing.expectEqualStrings("tcp:7781", probes[1].endpoint);
    try std.testing.expectEqual(null, opts.endpoint);
    try std.testing.expectEqual(null, opts.discovery);
}

test "a flag that repeats is taken up to its limit and refused past it" {
    const most: [max_peers * 2][]const u8 = .{ "--probe", "pi:tcp:7780" } ** max_peers;
    try std.testing.expectEqual(max_peers, (try dashboardFor(&(.{"zzzbench"} ++ most))).probes.len);
    try std.testing.expectEqual(max_peers, (try refusalOf(&(.{"zzzbench"} ++ most ++ .{ "--probe", "pi:tcp:7780" }))).too_many_probes);

    const dirs: [max_engine_dirs * 2][]const u8 = .{ "--engine-dir", "/team" } ** max_engine_dirs;
    try std.testing.expectEqual(max_engine_dirs, (try parseForTest(&(.{ "zzzbench", "engines" } ++ dirs))).engines.engine_dirs.len);
    try std.testing.expectEqual(max_engine_dirs, (try refusalOf(&(.{ "zzzbench", "engines" } ++ dirs ++ .{ "--engine-dir", "/team" }))).too_many_engine_dirs);

    const compared = (try parseForTest(&.{ "zzzbench", "compare", "--model", "m", "--vs", "a,b,c,d" })).compare.comparison;
    try std.testing.expectEqual(max_comparators, compared.comparators.len);
}

test "platform filters can be combined with manual targets" {
    const both = try dashboardFor(&.{ "zzzbench", "--auto-android", "--auto-ios" });
    try std.testing.expectEqual(PlatformFilter.all, both.discovery.?.platform);
    const mixed = try dashboardFor(&.{ "zzzbench", "--auto-android", "tcp:9000", "--probe", "p:tcp:1" });
    try std.testing.expectEqual(PlatformFilter.android, mixed.discovery.?.platform);
    try std.testing.expect(mixed.endpoint != null);
    try std.testing.expectEqual(1, mixed.probes.len);
}

test "--logos is a standalone mode, not an endpoint" {
    try std.testing.expectEqual(CommandName.logos, try parseForTest(&.{ "zzzbench", "--logos" }));
}

test "--probe-test takes the targets of a dashboard" {
    const bare = (try parseForTest(&.{ "zzzbench", "--probe-test" })).probe_test;
    try std.testing.expect(bare.endpoint == null and bare.discovery == null and bare.probes.len == 0);
    const typed = (try parseForTest(&.{ "zzzbench", "tcp:9000", "--probe", "pi:tcp:7780", "--devices", "pixel", "--probe-test" })).probe_test;
    try std.testing.expectEqualStrings("tcp:9000", typed.endpoint.?);
    try std.testing.expectEqualStrings("pi", typed.probes.slice()[0].label);
    try std.testing.expectEqualStrings("pixel", typed.discovery.?.devices);
}

test "deferred --logo requests fail before device discovery" {
    for ([_][]const u8{ "zzz", "prismml", "gemma", "nope" }) |id| {
        try std.testing.expectEqualStrings(id, (try refusalOf(&.{ "zzzbench", "--logo", id })).bad_logo);
    }
    try std.testing.expectEqualStrings("", (try dashboardFor(&.{"zzzbench"})).logo);
    try std.testing.expectEqualStrings("sideways", (try refusalOf(&.{ "zzzbench", "--logo-at", "sideways" })).bad_logo_at);
    try std.testing.expectEqual(LogoAt.left, (try dashboardFor(&.{ "zzzbench", "--logo-at", "left" })).logo_at);
}

test "--multi picks a layout and defaults to bands" {
    try std.testing.expectEqual(Multi.bands, (try dashboardFor(&.{"zzzbench"})).multi);
    try std.testing.expectEqual(Multi.race, (try dashboardFor(&.{ "zzzbench", "--multi", "race" })).multi);
    try std.testing.expectEqualStrings("grid", (try refusalOf(&.{ "zzzbench", "--multi", "grid" })).bad_multi);
}

test "a malformed engine spec is rejected rather than defaulted" {
    try std.testing.expectEqualStrings("zzz", (try refusalOf(&.{ "zzzbench", "--engine", "zzz" })).bad_engine_spec);
    try std.testing.expectEqualStrings("zzz", (try dashboardFor(&.{ "zzzbench", "--engine", "zzz:20.41" })).engine.name);
}

test "manual rates share one rule, and each flag names its own bad spec" {
    for ([_][]const u8{ "zzz:inf", "zzz:nan", "zzz:-1", "zzz:0", "zzz:1e39", ":20", " :20" }) |spec| {
        try std.testing.expectEqualStrings(spec, (try refusalOf(&.{ "zzzbench", "--engine", spec })).bad_engine_spec);
        try std.testing.expectEqualStrings(spec, (try refusalOf(&.{ "zzzbench", "--compare", spec })).bad_compare_spec);
    }
    const both = try dashboardFor(&.{ "zzzbench", "--engine", "zzz:20.41", "--compare", "llama.cpp:5" });
    try std.testing.expectEqual(@as(f32, 20.41), both.engine.tok_s);
    try std.testing.expectEqual(@as(f32, 5), both.compare.?.tok_s);
}

test "unified discovery flags compose with manual peers" {
    const opts = try dashboardFor(&.{ "zzzbench", "--auto", "--probe", "pi:tcp:192.0.2.2:7779" });
    try std.testing.expect(opts.discovery != null);
    try std.testing.expectEqual(1, opts.probes.len);
    try std.testing.expectEqualStrings("pi", opts.probes.slice()[0].label);
}

test "auto flags select platform-filtered discovery" {
    const android = try dashboardFor(&.{ "zzzbench", "--auto-android" });
    try std.testing.expectEqual(PlatformFilter.android, android.discovery.?.platform);
    const ios = try dashboardFor(&.{ "zzzbench", "--auto-ios" });
    try std.testing.expectEqual(PlatformFilter.ios, ios.discovery.?.platform);
}

test "--platform linux selects the configured SSH hosts" {
    const opts = try dashboardFor(&.{ "zzzbench", "--platform", "linux" });
    try std.testing.expectEqual(PlatformFilter.linux, opts.discovery.?.platform);
    const devices = (try parseForTest(&.{ "zzzbench", "devices", "--platform=linux" })).devices;
    try std.testing.expectEqual(PlatformFilter.linux, devices.platform);
}

test "devices subcommand and selectors parse without becoming endpoints" {
    const listed = (try parseForTest(&.{ "zzzbench", "devices", "--json" })).devices;
    try std.testing.expect(listed.json);
    try std.testing.expectEqual(PlatformFilter.all, listed.platform);

    const selected = try dashboardFor(&.{ "zzzbench", "--devices", "pixel,iphone" });
    try std.testing.expectEqualStrings("pixel,iphone", selected.discovery.?.devices);

    const all = try dashboardFor(&.{ "zzzbench", "--all" });
    try std.testing.expect(all.discovery.?.select_all);

    // Either order, and wherever both are taken.
    for ([_][]const []const u8{
        &.{ "zzzbench", "--devices", "pixel", "--all" },
        &.{ "zzzbench", "--all", "tcp:9000", "--devices", "pixel" },
        &.{ "zzzbench", "--probe-test", "--all", "--devices", "pixel" },
    }) |args| {
        try std.testing.expectEqual(Diagnostic.devices_and_all, try refusalOf(args));
    }
}

test "--replace-probe opts in to stopping a foreign probe and keeps discovery on" {
    try std.testing.expect(!(try dashboardFor(&.{"zzzbench"})).discovery.?.replace_probe);
    // It only matters to discovery, so it asks for it, beside an endpoint too.
    const opts = try dashboardFor(&.{ "zzzbench", "--replace-probe", "tcp:9000" });
    try std.testing.expect(opts.discovery.?.replace_probe);
}

test "--kernel pins the dispatcher and rejects a name the engine lacks" {
    const opts = try dashboardFor(&.{ "zzzbench", "--kernel", "SDOT" });
    try std.testing.expectEqual(run_policy.Kernel.sdot, opts.workload.kernel);
    try std.testing.expectEqual(run_policy.Kernel.auto, (try dashboardFor(&.{"zzzbench"})).workload.kernel);
    try std.testing.expectEqualStrings("neon", (try refusalOf(&.{ "zzzbench", "--kernel", "neon" })).bad_kernel);
    try std.testing.expectEqualStrings("--kernel", (try refusalOf(&.{ "zzzbench", "--kernel" })).missing_value);
}

test "--model names a choice the picker would otherwise have to make" {
    const opts = try dashboardFor(&.{ "zzzbench", "--model", "Sample-8B" });
    try std.testing.expectEqualStrings("Sample-8B", opts.model);
    try std.testing.expectEqual(null, opts.endpoint);
    try std.testing.expectEqualStrings("--model", (try refusalOf(&.{ "zzzbench", "--model" })).missing_value);
}

test "models subcommand and run policy flags remain CLI controlled" {
    try std.testing.expect((try parseForTest(&.{ "zzzbench", "models", "--json" })).models.json);

    const run = try dashboardFor(&.{
        "zzzbench", "--threads", "6", "--n-prompt-tokens", "256", "--n-generate-tokens", "64",
    });
    try std.testing.expectEqual(6, run.workload.threads.?);
    try std.testing.expectEqual(run_policy.RunPolicy{ .threads = 6, .n_prompt = 256, .n_generate = 64 }, run.workload.policy());
    // Not chosen, so a device may put its own core count in place of the 4.
    const unset = (try dashboardFor(&.{"zzzbench"})).workload;
    try std.testing.expectEqual(null, unset.threads);
    try std.testing.expectEqual(run_policy.RunPolicy{ .threads = 4, .n_prompt = 16, .n_generate = 32 }, unset.policy());
}

test "engines subcommand accepts JSON and ordered override directories" {
    const listed = (try parseForTest(&.{
        "zzzbench", "engines", "--json", "--engine-dir", "/team", "--engine-dir", "/local",
    })).engines;
    try std.testing.expect(listed.json);
    const dirs = listed.engine_dirs.slice();
    try std.testing.expectEqual(2, dirs.len);
    try std.testing.expectEqualStrings("/team", dirs[0]);
    try std.testing.expectEqualStrings("/local", dirs[1]);
}

test "dashboard parameters keep automatic device discovery" {
    for ([_][]const []const u8{
        &.{"zzzbench"},
        &.{ "zzzbench", "--model", "example-model" },
        &.{ "zzzbench", "--threads", "6" },
        &.{ "zzzbench", "--engine-bin", "/runtime/zzz" },
        &.{ "zzzbench", "--prompt", "Hello", "--show-output" },
    }) |args| {
        try std.testing.expect((try dashboardFor(args)).discovery != null);
    }
}

test "automatic discovery preserves explicit connections" {
    for ([_][]const []const u8{
        &.{ "zzzbench", "tcp:9000", "--threads", "6" },
        &.{ "zzzbench", "--probe", "phone:tcp:9000" },
    }) |args| {
        try std.testing.expectEqual(null, (try dashboardFor(args)).discovery);
    }
    try std.testing.expect((try dashboardFor(&.{ "zzzbench", "--auto", "tcp:9000" })).discovery != null);
}

test "a flag that takes a value reports a missing one instead of becoming an endpoint" {
    inline for (comptime std.enums.values(Flag)) |flag| {
        const rule = comptime rules.get(flag);
        if (!rule.takes_value) continue;
        // `--vs` makes a comparison of the line, and the rest go with some
        // command below.
        const args: []const []const u8 = if (rule.accepted_by.contains(.dashboard) or flag == .@"--vs")
            &.{ "zzzbench", @tagName(flag) }
        else
            &.{ "zzzbench", "compare", @tagName(flag) };
        try std.testing.expectEqualStrings(@tagName(flag), (try refusalOf(args)).missing_value);
    }
    try std.testing.expectEqualStrings("--platfrom", (try refusalOf(&.{ "zzzbench", "--platfrom", "android" })).unknown_option);
}

test "compare takes a run policy, and --vs accepts either spelling" {
    const command = (try parseForTest(&.{
        "zzzbench", "compare",         "--model", "/data/local/tmp/model.gguf",
        "--vs",     "llamacpp,cactus", "--vs",    "mystery",
        "--reps",   "5",               "--stat",  "best",
        "--json",
    })).compare;

    try std.testing.expect(command.json);
    const opts = command.comparison;
    const comparators = opts.comparators.slice();
    try std.testing.expectEqual(3, comparators.len);
    try std.testing.expectEqualStrings("llamacpp", comparators[0]);
    try std.testing.expectEqualStrings("cactus", comparators[1]);
    try std.testing.expectEqualStrings("mystery", comparators[2]);
    try std.testing.expectEqual(@as(u8, 5), opts.reps);
    try std.testing.expectEqual(comparison.Stat.best, opts.stat);
    try std.testing.expectEqualStrings("/data/local/tmp/model.gguf", opts.model);
    try std.testing.expectEqualStrings(default_endpoint, opts.endpoint);
}

test "a comparison refuses a policy it cannot apply" {
    try std.testing.expectEqualStrings("median", (try refusalOf(&.{ "zzzbench", "compare", "--stat", "median" })).bad_stat);
    try std.testing.expectEqual(max_comparators, (try refusalOf(&.{ "zzzbench", "compare", "--vs", "a,b,c,d,e" })).too_many_comparators);
    try std.testing.expectEqualStrings(baseline_engine_id, (try refusalOf(&.{ "zzzbench", "compare", "--vs", "llamacpp,zzz" })).baseline_comparator);
    // Two arms with one id would write the same receipt paths.
    try std.testing.expectEqualStrings("llamacpp", (try refusalOf(&.{ "zzzbench", "compare", "--vs", "llamacpp", "--vs", "llamacpp" })).duplicate_comparator);
    // Neither can be left for the device to answer.
    for ([_][]const []const u8{ &.{ "zzzbench", "compare" }, &.{"zzzbench"} }) |command| {
        const unnamed = try std.mem.concat(std.testing.allocator, []const u8, &.{ command, &.{ "--vs", "other", "--model", "" } });
        defer std.testing.allocator.free(unnamed);
        try std.testing.expectEqual(Diagnostic.model_required, try refusalOf(unnamed));
    }
    try std.testing.expectEqual(Diagnostic.comparators_required, try refusalOf(&.{ "zzzbench", "compare", "--model", "m" }));
}

test "--reps is refused outside its limits, and the message names them" {
    for ([_]struct { []const u8, u8 }{ .{ "1", 1 }, .{ "16", 16 } }) |case| {
        const command = try parseForTest(&.{ "zzzbench", "--vs", "other", "--model", "m", "--reps", case[0] });
        try std.testing.expectEqual(case[1], command.comparison_screen.reps);
    }
    for ([_][]const u8{ "0", "17", "257", "4294967297", "-1", "two", "" }) |reps| {
        const refused = (try refusalOf(&.{ "zzzbench", "compare", "--reps", reps })).bad_number;
        try std.testing.expectEqualStrings(reps, refused.value);
        try std.testing.expectEqual(16, refused.max);
    }
}

test "threads and token counts are taken up to the largest there can be, and refused past it" {
    for ([_][]const u8{ "--threads", "--n-prompt-tokens", "--n-generate-tokens" }, 0..) |flag, index| {
        const workload = (try dashboardFor(&.{ "zzzbench", flag, "4294967295" })).workload;
        try std.testing.expectEqual(4294967295, ([_]u32{ workload.threads orelse 0, workload.n_prompt, workload.n_generate })[index]);
        for ([_][]const u8{ "0", "4294967296", "-1", "1.5", "" }) |value| {
            const refused = (try refusalOf(&.{ "zzzbench", flag, value })).bad_number;
            try std.testing.expectEqualStrings(flag, @tagName(refused.flag));
            try std.testing.expectEqualStrings(value, refused.value);
        }
    }
}

/// Runs the built executable with nothing on `PATH` and no home, so no
/// device tool, SSH client or user configuration is found.
const ExitTest = struct {
    const exe = @import("test_options").zzzbench_exe;
    const process = @import("process.zig");

    fn run(args: []const []const u8, config_home: ?[]const u8) !process.Output {
        const gpa = std.testing.allocator;
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("PATH", "/no-such-zzzbench-test-path");
        if (config_home) |path| try env.put("XDG_CONFIG_HOME", path);
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, args });
        defer gpa.free(argv);
        return process.capture(gpa, std.testing.io, argv, 10_000, &env);
    }

    /// The command ends with `status`, explains itself on stderr and leaves
    /// nothing on stdout for a script to misread.
    fn expectRefused(status: ExitStatus, args: []const []const u8, config_home: ?[]const u8, reason: []const u8) !void {
        const result = try run(args, config_home);
        defer result.deinit(std.testing.allocator);
        errdefer std.debug.print("{s}: {any}\n{s}\n", .{ args[0], result.term, result.stderr });
        try std.testing.expectEqual(@intFromEnum(status), result.term.exited);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, reason) != null);
    }
};

test "a listing that fails exits 2 and prints no list" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "zzzbench/engines");
    try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/config.toml", .data = "model_dirs = nowhere\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zzzbench/engines/broken.toml", .data = "schema = \"unfinished\n" });
    const config_home = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(config_home);

    for ([_][]const []const u8{ &.{}, &.{"--json"} }) |format| {
        const Case = struct { args: []const []const u8, reason: []const u8 };
        for ([_]Case{
            .{ .args = &.{ "devices", "--platform", "ios" }, .reason = "requires `xcrun devicectl`" },
            .{ .args = &.{ "devices", "--platform", "android" }, .reason = "requires `adb` on PATH" },
            .{ .args = &.{"models"}, .reason = "model discovery failed" },
            .{ .args = &.{"engines"}, .reason = "broken.toml" },
        }) |case| {
            const args = try std.mem.concat(std.testing.allocator, []const u8, &.{ case.args, format });
            defer std.testing.allocator.free(args);
            try ExitTest.expectRefused(.setup, args, config_home, case.reason);
        }
    }
}

test "what a command prints is added after what stdout's file already holds" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/no-such-zzzbench-test-path");
    for ([_][]const []const u8{ &.{"--help"}, &.{"engines"}, &.{ "engines", "--json" }, &.{"models"} }) |args| {
        // A pipe has no offset to get wrong.
        const piped = try ExitTest.run(args, null);
        defer piped.deinit(gpa);
        try std.testing.expect(piped.stdout.len > 0);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "log", .{ .read = true });
        defer file.close(io);
        try file.writeStreamingAll(io, "an earlier command's\n");
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ExitTest.exe}, args });
        defer gpa.free(argv);
        var child = try ExitTest.process.spawn(io, .{
            .argv = argv,
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = file },
            .stderr = .ignore,
        });
        defer ExitTest.process.cleanup(&child, io);
        _ = try ExitTest.process.wait(&child, io, .within(10 * std.time.ns_per_s));

        const expected = try std.mem.concat(gpa, u8, &.{ "an earlier command's\n", piped.stdout });
        defer gpa.free(expected);
        const held = try tmp.dir.readFileAlloc(io, "log", gpa, .limited(1 << 20));
        defer gpa.free(held);
        try std.testing.expectEqualStrings(expected, held);
    }
}

test "a listing whose reader has gone says it was not written, and exits 2" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    for ([_][]const []const u8{ &.{}, &.{"--json"} }) |format| {
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ ExitTest.exe, "engines" }, format });
        defer gpa.free(argv);
        const unread = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        _ = std.c.close(unread[0]);
        const stdout: std.Io.File = .{ .handle = unread[1], .flags = .{ .nonblocking = false } };
        var child = child: {
            defer stdout.close(io);
            break :child try ExitTest.process.spawn(io, .{
                .argv = argv,
                .environ_map = &env,
                .stdin = .ignore,
                .stdout = .{ .file = stdout },
                .stderr = .pipe,
            });
        };
        defer ExitTest.process.cleanup(&child, io);
        const term = try ExitTest.process.wait(&child, io, .within(10 * std.time.ns_per_s));
        var buf: [256]u8 = undefined;
        const said = buf[0..try child.stderr.?.readStreaming(io, &.{&buf})];
        try std.testing.expectEqualStrings("zzzbench: engine discovery failed: WriteFailed\n", said);
        try std.testing.expectEqual(@intFromEnum(ExitStatus.setup), term.exited);
    }
}

test "a command started without a stdout has no other file or connection take its place, and exits 2" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/no-such-zzzbench-test-path");
    for ([_][]const []const u8{
        &.{"--help"},               &.{"--logos"},                        &.{"engines"},                         &.{ "engines", "--json" },
        &.{"models"},               &.{ "models", "--json" },             &.{ "devices", "--platform", "host" }, &.{ "devices", "--platform", "host", "--json" },
        &.{ "ssh", "check", "pi" }, &.{ "ssh", "check", "pi", "--json" },
    }) |args| {
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ "/bin/sh", "-c", "exec \"$0\" \"$@\" 1>&-", ExitTest.exe }, args });
        defer gpa.free(argv);
        const result = try ExitTest.process.capture(gpa, std.testing.io, argv, 10_000, &env);
        defer result.deinit(gpa);
        errdefer std.debug.print("{s}: {any}\n{s}\n", .{ args[0], result.term, result.stderr });
        try std.testing.expectEqual(@intFromEnum(ExitStatus.setup), result.term.exited);
        // One line that says why, and no trace.
        try std.testing.expectStringStartsWith(result.stderr, "zzzbench");
        try std.testing.expectEqual(1, std.mem.count(u8, result.stderr, "\n"));
    }
}

test "a probe is not tested when its report cannot be written, and the command exits 2" {
    const io = std.testing.io;
    var contacts = try Contacts.init();
    defer contacts.deinit();
    for ([_]enum { closed, unread }{ .closed, .unread }) |stderr| {
        const unread = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        _ = std.c.close(unread[0]);
        const file: std.Io.File = .{ .handle = unread[1], .flags = .{ .nonblocking = false } };
        var child = child: {
            defer file.close(io);
            break :child try ExitTest.process.spawn(io, .{
                .argv = &.{ "/bin/sh", "-c", switch (stderr) {
                    .closed => "exec \"$0\" --probe-test \"$1\" 2>&-",
                    .unread => "exec \"$0\" --probe-test \"$1\"",
                }, ExitTest.exe, contacts.probe.endpoint },
                .environ_map = &contacts.tools.environ,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .{ .file = file },
            });
        };
        defer ExitTest.process.cleanup(&child, io);
        const term = try ExitTest.process.wait(&child, io, .within(10 * std.time.ns_per_s));
        // Nobody would learn what came of the test.
        try std.testing.expect(!try contacts.connected());
        try std.testing.expectEqual(@intFromEnum(ExitStatus.setup), term.exited);
    }
}

test "bad usage and failed setup exit 2, and a failed check exits 1" {
    try ExitTest.expectRefused(.setup, &.{ "--engine", "zzz:inf" }, null, "bad --engine 'zzz:inf', expected NAME:RATE");
    try ExitTest.expectRefused(.setup, &.{ "--compare", ":20" }, null, "bad --compare ':20', expected NAME:RATE");
    try ExitTest.expectRefused(.setup, &.{"compare"}, null, "--model PATH is required");
    // A typed SSH endpoint that cannot be set up never opens the dashboard.
    try ExitTest.expectRefused(.setup, &.{"ssh:no-such-host"}, null, "device setup failed");
    try ExitTest.expectRefused(.setup, &.{"/no-such-zzzbench-probe.sock"}, null, "cannot connect to");
    try ExitTest.expectRefused(.failed, &.{ "--probe-test", "/no-such-zzzbench-probe.sock" }, null, "overall: 0/1 pass");
    // What was typed is named without what the terminal would act on.
    try ExitTest.expectRefused(.setup, &.{ "--devices", "\x1b[31mx", "--platform", "host" }, null, "unknown id ('?[31mx')");
}

/// A probe's socket and stand-ins for the tools devices are reached through,
/// for command lines that must be refused before any of them hears of it.
const Contacts = struct {
    tools: stand_in.StandIn,
    probe: stand_in.Probe,

    fn init() !Contacts {
        var tools = try stand_in.StandIn.init("adb", "exit 1\n");
        errdefer tools.deinit();
        try tools.tmp.dir.symLink(std.testing.io, "adb", "ssh", .{});
        return .{ .tools = tools, .probe = try .init() };
    }

    fn deinit(self: *Contacts) void {
        self.probe.deinit();
        self.tools.deinit();
    }

    /// Nobody connected to the probe, nor launched `adb` or `ssh`.
    fn none(self: *Contacts) !bool {
        return !try self.connected() and try self.tools.calls("") == 0;
    }

    /// A connection stays pending until someone accepts it.
    fn connected(self: *Contacts) !bool {
        var pending = [_]std.posix.pollfd{.{ .fd = self.probe.listener, .events = std.posix.POLL.IN, .revents = 0 }};
        return try std.posix.poll(&pending, 0) > 0;
    }
};

test "a command line that is refused says why on one line and contacts nothing" {
    const gpa = std.testing.allocator;
    var contacts = try Contacts.init();
    defer contacts.deinit();
    const probe = contacts.probe.endpoint;
    const Case = struct { args: []const []const u8, reason: []const u8 };
    for ([_]Case{
        // A rate typed by hand goes nowhere near a measurement or a listing.
        .{ .args = &.{ "compare", probe, "--model", "m", "--vs", "other", "--engine", "zzz:20" }, .reason = "--engine is not accepted by compare" },
        .{ .args = &.{ probe, "--compare", "other:5", "--model", "m", "--vs", "other" }, .reason = "--compare is not accepted by a --vs comparison" },
        .{ .args = &.{ "devices", "--platform", "android", "--engine", "zzz:20" }, .reason = "--engine is not accepted by devices" },
        .{ .args = &.{ "ssh", "check", "pi", "--compare", "other:5" }, .reason = "--compare is not accepted by ssh check" },
        .{ .args = &.{ "--engine", "zzz:20", "--probe-test", probe }, .reason = "--engine is not accepted by --probe-test" },
        // What a command would have ignored.
        .{ .args = &.{ "compare", probe, "--model", "m", "--vs", "other", "--platform", "android" }, .reason = "--platform is not accepted by compare" },
        .{ .args = &.{ "devices", "--threads", "4" }, .reason = "--threads is not accepted by devices" },
        .{ .args = &.{ probe, "--json" }, .reason = "--json is not accepted by the dashboard" },
        .{ .args = &.{ probe, "--reps", "3" }, .reason = "--reps needs --vs" },
        .{ .args = &.{ "compare", probe, "--model", "m", "--vs", "other", "--probe", "pi:tcp:7780" }, .reason = "runs one device at a time — pass it as the endpoint (zzzbench compare tcp:7780 ...)" },
        // Words that could mean more than one thing, or nothing.
        .{ .args = &.{ "--probe-test", probe, "tcp:7780" }, .reason = "'tcp:7780'" },
        .{ .args = &.{ "devices", probe }, .reason = "is not accepted by devices" },
        .{ .args = &.{ "--platform", "android", "devices" }, .reason = "zzzbench devices" },
        .{ .args = &.{ "devcies", "--platform", "android" }, .reason = "unknown command or endpoint 'devcies'" },
        .{ .args = &.{ "ssh", "check" }, .reason = "zzzbench ssh check HOST" },
        // Endpoints that no device could be at.
        .{ .args = &.{ "--platform", "android", "--all", "tcp:99999" }, .reason = "bad endpoint 'tcp:99999'" },
        .{ .args = &.{ probe, "--probe", "tcp:17880" }, .reason = "bad --probe spec 'tcp:17880'" },
        .{ .args = &.{ "--platform", "android", "--devices", "TESTANDROID001", "--all" }, .reason = "--devices names the devices to open" },
    }) |case| {
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ExitTest.exe}, case.args });
        defer gpa.free(argv);
        const result = try ExitTest.process.capture(gpa, std.testing.io, argv, 10_000, &contacts.tools.environ);
        defer result.deinit(gpa);
        errdefer std.debug.print("{s} {s}: {any}\n{s}\n", .{ case.args[0], case.args[1], result.term, result.stderr });
        try std.testing.expectEqual(@intFromEnum(ExitStatus.setup), result.term.exited);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, case.reason) != null);
        try std.testing.expectEqual(1, std.mem.count(u8, result.stderr, "\n"));
        try std.testing.expect(try contacts.none());
    }

    // Both would have shown: a command line that is accepted runs `adb`, and a
    // connection is seen.
    const listed = try ExitTest.process.capture(gpa, std.testing.io, &.{ ExitTest.exe, "devices", "--platform", "android" }, 10_000, &contacts.tools.environ);
    defer listed.deinit(gpa);
    try std.testing.expect(try contacts.tools.calls("devices") > 0);
    try contacts.tools.tmp.dir.deleteFile(std.testing.io, "calls");
    try std.testing.expect(try contacts.none());
    const connection = try wire.connectEndpoint(probe);
    defer net.close(connection);
    try std.testing.expect(!try contacts.none());
}

test "a listing that succeeds exits 0 with its list on stdout" {
    const result = try ExitTest.run(&.{ "devices", "--platform", "host", "--json" }, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@intFromEnum(ExitStatus.success), result.term.exited);
    const parsed = try std.json.parseFromSlice([]const struct { id: []const u8 }, std.testing.allocator, result.stdout, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("localhost", parsed.value[0].id);
}

test "exit codes are the documented ones, and a command's own code maps onto them" {
    const Case = struct { status: ExitStatus, code: u8 };
    for ([_]Case{
        .{ .status = .success, .code = 0 },
        .{ .status = .failed, .code = 1 },
        .{ .status = .setup, .code = 2 },
        .{ .status = .interrupted, .code = 130 },
    }) |case| {
        try std.testing.expectEqual(case.code, @intFromEnum(case.status));
        try std.testing.expectEqual(case.status, ExitStatus.fromCode(case.code));
    }
    // A code with no documented meaning still must not read as success.
    try std.testing.expectEqual(ExitStatus.failed, ExitStatus.fromCode(3));
}
