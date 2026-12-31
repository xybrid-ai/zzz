# Architecture

zzz is an inference engine for tiny devices. This repository is its public home:
documentation, public interfaces, and zzzbench, the terminal app that runs and
measures engines directly on devices. The engine and probe are supplied
binaries with separate distribution terms; nothing here builds or links them.

Public components must build and test without them. The app lives in
`tools/zzzbench/`, and the interfaces it shares with the engine and probe live in
`shared/`.

## Repository Layout

```text
zzz/
├── tools/zzzbench/       # Benchmark app, adapters, device setup, terminal screens
├── tools/tidy.zig        # Repository checks run by `zig build test`
├── shared/              # Public interfaces and small utilities
├── tests/consumer/      # Separate package importing the exported modules
├── runtime/             # Distribution status and planned metadata
├── docs/                # Engine usage, installation, contributor guides
├── assets/              # README demo recording
├── build.zig            # Public build entry
├── build_support.zig    # Public module and artifact definitions
├── build.zig.zon        # zzz package; pinned tuiz dependency
├── .zigversion          # Exact contributor and CI toolchain
└── .github/             # Public component checks
```

The package is named `zzz`; its current executable is `zzzbench`. `zig build`
installs that executable, `zig build test` runs public tests, and `zig build ci`
runs everything CI runs. Runtime binaries are supplied separately.

## Execution Paths

```text
CLI or live comparison screen
    -> comparison coordinator (ordering, repetitions, aggregation)
    -> manifest adapter (arguments and output format)
    -> probe client -> supplied probe -> supplied engine executable
    <- output, progress, completion, and process measurements

Ordinary local dashboard run
    -> host runner -> supplied zzz executable
```

A probe is the companion process that runs commands and sends measurements back to
the application. On an SSH host, each probe connection is an ssh session running
the staged probe with `--stdio`. Local comparisons also use this probe transport.
The ordinary local dashboard has a direct engine runner; these are distinct
execution paths.

## Source Map

| Location | Responsibility |
|---|---|
| `tools/zzzbench/main.zig`, `cli.zig` | Process setup, command parsing, one switch over the command |
| `tools/zzzbench/dashboard_command.zig`, `list_command.zig` | Launching the dashboard; the `devices`, `models` and `engines` listings |
| `tools/zzzbench/probe_test.zig`, `logos_preview.zig` | The `--probe-test` wire diagnostic; what `--logos` says in a build without artwork |
| `tools/zzzbench/open_devices.zig`, `host_engine.zig` | The devices and the host engine a command line names or finds |
| `tools/zzzbench/device_picker.zig`, `device_comparison.zig` | Choosing devices; which rows of a list are the same device |
| `tools/zzzbench/model_picker.zig`, `params_editor.zig` | The dashboard's model picker (`m`) and its grid of run settings (`p`) |
| `tools/zzzbench/session/session.zig` | A running dashboard: its state, reconnecting, what a frame is drawn from |
| `tools/zzzbench/session/connection.zig`, `device_set.zig`, `host_run.zig` | The parts of that state: a probe connection, the devices, the host engine's run |
| `tools/zzzbench/session/models.zig`, `devices.zig`, `runs.zig` | Choosing a model, changing the devices, starting and completing a run |
| `tools/zzzbench/session/events.zig` | The event loop: poll, fold in what arrived, handle keys, redraw |
| `tools/zzzbench/peer.zig`, `run_policy.zig` | One device beside the primary; what a device is asked to run |
| `tools/zzzbench/model_selection.zig` | Owner of the chosen model and its path on each device |
| `tools/zzzbench/output.zig`, `series.zig`, `keys.zig` | The end of the generated text, chart history, splitting a read into keys |
| `tools/zzzbench/compare_command.zig` | `zzzbench compare` and `--vs`: chooses the engine, then runs and prints one comparison |
| `tools/zzzbench/comparison/plan.zig`, `run.zig`, `aggregate.zig` | Policy and ordering, repetitions and their events, rates and ratios |
| `tools/zzzbench/comparison/result.zig` | The measured result, the only one every output reads |
| `tools/zzzbench/comparison/json.zig`, `table.zig`, `markdown.zig` | `plan.json` and `result.json`, the terminal table, `SUMMARY.md` |
| `tools/zzzbench/comparison/receipt.zig` | Saved run evidence, and what is said when part of it cannot be saved |
| `tools/zzzbench/comparison/prepare.zig`, `probe_transport.zig`, `live.zig` | From command line to plan, repetitions on a probe, state shared with the screen |
| `tools/zzzbench/engine_manifest.zig`, `engine_registry.zig`, `engines/` | Manifest validation, discovery, overrides; the built-in manifests |
| `tools/zzzbench/engine_command.zig`, `engine_parser.zig` | Direct argument construction and output interpretation |
| `tools/zzzbench/exec_client.zig`, `wire.zig`, `link.zig` | Probe requests, responses, connecting and reconnecting |
| `tools/zzzbench/host_lookup.zig` | Looking up a probe's host name without holding up the event loop |
| `tools/zzzbench/engine.zig` | Direct host runner and engine progress state |
| `tools/zzzbench/process.zig` | Every child process: starting, reading, limiting, and ending it |
| `tools/zzzbench/discovery/`, `bundle.zig`, `model_sync.zig` | Device discovery, supplied-binary setup, model transfer |
| `tools/zzzbench/ssh_*.zig`, `ssh_check_scripts/`, `remote_digest.zig` | SSH transport, logins, staging, lifecycle checks, on-device digests |
| `tools/zzzbench/model_catalog.zig`, `config_file.zig` | Model-file discovery; the lists in the user's `config.toml` |
| `tools/zzzbench/tty.zig`, `held_messages.zig` | The one way out to the terminal: exact output, filtered diagnostics, entering and leaving a screen, and the diagnostics that wait for it to close |
| `tools/zzzbench/ui/`, `viewport.zig` | Terminal screens, and the sizes they are laid out for |
| `shared/proto.zig`, `engine_contract.zig` | Probe wire format and zzz executable identity contract |
| `shared/gguf_metadata.zig`, `mmap_reader.zig` | Metadata-only inspection of a mapped model file |
| `shared/net_compat.zig`, `time_compat.zig`, `recap_bars.zig` | Platform utilities; the bars of `SUMMARY.md` |
| `tools/zzzbench/tests.zig` | Explicit import root for application tests |
| `tools/zzzbench/failing_allocator.zig`, `failing_io.zig`, `stand_in.zig` | Failures and stand-in programs for tests |
| `tools/zzzbench/testdata/`, `tools/zzzbench/comparison/fixture.zig`, `tools/zzzbench/session/test_support.zig` | What tests feed in and expect |
| `tools/zzzbench/ui/test_viewport.zig`, `test_marks.zig` | The terminal sizes tests draw screens for, and whether a frame fits; synthetic logos |
| `tools/zzzbench/update_golden.zig` | Writes the dashboard snapshot for `zig build update-golden` |
| `tools/tidy.zig` | The repository checks listed in [CONTRIBUTING.md](../CONTRIBUTING.md#testing) |
| `build_support.zig` | Named modules, application and test build steps |

The public [tuiz](https://github.com/xybrid-ai/tuiz) package supplies the reusable
renderer, imported as `tuiz`. Its URL and content hash are pinned in `build.zig.zon`.
Engine and probe implementations remain outside this package and are never linked
into the application. See [BINARY_CONTRACT.md](../BINARY_CONTRACT.md) for the zzz
executable interface; other adapters use their own commands and output formats.

## The Dashboard Session

A running dashboard is one `Session`, used by one thread. It holds three parts
that each own a resource and close it: the device set (every probe connection, and
the memory of a set chosen with `c`), the host run (the engine process and its
pipes), and the model selection (the chosen model and its path on each device).
The rest of its fields are the primary device's figures and the display options.

`models.zig`, `devices.zig`, `runs.zig`, and `events.zig` are functions over the
session, and each uses only the ones named before it. The event loop waits for the
probes, the keyboard, and the host engine in one `poll`, hands what arrives to the
others, and redraws when something changed; every frame goes through
`Session.render`. The primary and the other devices read their sockets and time
their reconnects through the same `Link`; what a frame means to each is its own.

The session must stay where it is once it has connected, because the model name on
screen can point into the last Hello it received. Changing devices therefore
rebuilds it in place: the new devices are prepared first, then the old connections
are closed, and the model selection is carried over.

## Bounds

Waiting, memory, and work have limits, defined beside the code that enforces them.
Reaching one is a named error or a gap that is shown. What has no limit is listed
under [Known Limits](#known-limits).

| Work | Limit | At the limit |
|---|---|---|
| A question to `adb`, `devicectl`, or another local tool | 10 s, or 2 s for what `ssh` says of itself and its configuration; 64 KiB of each stream unless the caller sets another size | The child is ended and the question fails |
| A question to an SSH host | 15 s; 8 s for the check of who it is, 25 s for what its engine is | The same; the listing gives the reason |
| Asking an engine on this computer or a phone what it is | 10 s, and 16 KiB of each stream | It is killed and not used |
| An upload over `adb` or SSH | 5 minutes without progress | The transfer fails |
| Checksums on a device | 10 minutes | The model is not used; a receipt records no digest |
| Ending a child process | 200 ms after `SIGTERM`, 1 s after `SIGKILL` | It is left behind; a command says so on stderr |
| Ending the dashboard's host engine | The same, with no time after `SIGTERM` | The same |
| Ending an SSH session or login | 2 s after its input ends, 2 s after `SIGTERM` | It is killed |
| Asking SSH hosts at once | 8 workers | The other hosts wait their turn |
| SSH sessions and logins open at once | 32 and 16 | The next is refused |
| A login someone types | 10 minutes | It is ended |
| Looking up a probe's host name | 5 s for a command, or for the first device at the dashboard's start and after a change of devices; then 5 s for the names of all its peers together; no wait to connect a lost probe again; 16 at once | A command fails, and so does starting the dashboard on that first device. A peer or a lost probe is asked for again on the event loop's next turn |
| Connecting to a probe | 250 ms once its address is known, then about 1 s for its Hello; 8 s over SSH | The attempt fails; the next follows after 250 ms, then twice as long each time, up to 4 s |
| A frame from a probe | `proto.max_frame_bytes` | A longer length is a desync: the connection is dropped |
| An SSH session gone quiet | 20 s | It is closed and connected again |
| A run of the host engine | 5 minutes between reports, 5 s to finish after the last | The engine is killed and the run has no result |
| Text kept from a run | The first 1 KiB of stderr, the last 4 KiB generated | The rest is read and dropped; the panel says that text is missing |
| What stderr is told while a screen covers it | 64 messages, 16 KiB | The oldest make way; how many is said once the screen has closed |
| A terminal that takes no output while a signal or a panic ends the bench | 1 s; 2 s for a panic, counted from what it took last | The bench ends without the rest. The terminal is in its own mode by then |
| A session; a comparison | 5 devices; `zzz` with 4 other engines, 16 repetitions | The command line or picker refuses more |
| One repetition | 5 minutes on the device, 30 s more for its probe to say so | It has failed, and its engine publishes no aggregate |
| Output parsed from one repetition | 256 KiB | It has failed as `output_too_large` |
| Waiting for a device another bench is using | 10 minutes for a whole comparison | The repetitions left are reported as refused |
| A request to a probe | 32 arguments, 16 environment entries, 8 KiB | The comparison ends before its first run |
| A manifest; `config.toml` | 64 KiB; 1 MiB and 256 entries to a list | The file is refused by name |
| The user's SSH configuration | `Limits` in `tools/zzzbench/discovery/ssh_config.zig` | What was read within them is listed, and stderr says that hosts are missing |

The dashboard's event loop waits at most 100 ms at a time, and nothing it calls
between two polls may wait long. The exceptions are what the operator asked for and
watches (a picker, a model on its way, a login), connecting to a lost probe, and
asking the host engine what it is before each run: one that never answers holds
the dashboard for the limit above.

## Memory

A command allocates what lasts as long as it does from the process arena, and work
it throws away from the general-purpose allocator. Three things are kept for longer
than one call:

- **A dashboard session** owns its device set, host run, and model selection, and
  frees them in `Session.deinit`: the engine first, then the connections, then the
  model. The devices it was launched with are in the process arena; a set chosen
  with `c` has an arena of its own, freed with the set. Each chosen model has one
  too. The previous model is freed only after every field that pointed into it
  points at the new one, so at most two are held between calls. Slices of a Hello
  are valid until the next whole Hello.
- **A comparison** has its plan and result in the process arena. The buffer its
  output is parsed in and each repetition's JSON come from the general-purpose
  allocator, and each repetition reuses or frees them, so nothing a repetition
  keeps may point there. `PreparedComparison` owns the probe connection, and
  `Receipt` its directory and open files. With a screen, the comparison runs on a
  thread of its own; the two share `LiveComparison`, under its lock, and nothing
  else until that thread has ended.
- **A listing** keeps its rows in the process arena, or for the dashboard's pickers
  in one that goes when the picker closes. `Checks`, in
  `tools/zzzbench/discovery/ssh_checks.zig`, has one slot for each SSH host. A
  worker thread writes only the slot it took, the picker's thread alone changes the
  rows, and `finish` waits for every worker before the rows can go.

## Current Boundaries

- The comparison coordinator accepts adapters and injectable execution transports.
  The CLI currently selects `zzz` as the baseline; `--vs` adds other adapters.
  Listing or editing adapters needs no zzz executable. Running the current CLI
  comparison does need the baseline executable and a compatible probe.
- The ordinary Run/device-race path remains zzz-specific. A new comparison adapter
  does not automatically change those paths.
- Model discovery reads GGUF metadata. Other model formats and LiteRT integration
  are not implemented.
- A named, supported `zzzbench` library module is not exported yet. Only `proto`
  and `engine_contract` are exported; importing those is different from consuming
  the whole comparison coordinator as a library. The other `shared/` modules are
  application utilities. A package that assembles runtime bundles reads the v1
  layout from `@import("zzz").bundle_layout` in its build.zig, and the installed
  `zzzbench` artifact from the dependency.
- The interactive application targets macOS; Linux builds it for the tests and
  SSH checks. Android and SSH setup transfer supplied binaries. Runtime download,
  signing, and installation automation are separate work.

## Known Limits

The conventions in [CONTRIBUTING.md](../CONTRIBUTING.md#code-style) hold except where
this section says otherwise. Remove an entry with the change that makes it untrue.

**Ownership**

- The record of an SSH login is never freed, so that any thread may go on reading it
  without the lock. It is a few hundred bytes for each login someone asked for.
- The port `adb` forwards to a phone's probe outlives the bench. Another bench may
  be using it, so none is removed; the next start uses it again, and it goes when
  the phone disconnects or the adb server ends.
- An upload cut short because its phone went away or the bench was killed can
  leave a file ending in `.upload` on the phone. The next upload of the same file
  replaces it; nothing else removes it.

**Bounds**

- An upload has no limit in total, because its length depends on the file and the
  link; only going without progress ends it. A model's checksum on this computer
  has none either.
- A model search walks the Hugging Face cache and every directory in `model_dirs`
  to the end, however many files there are, and the number of manifests in an
  engine directory is not limited. Both are the user's own directories.
- A receipt keeps all that an engine writes. The time of a repetition is the only
  limit on that, since a shortened stream could not be checked again.
- A lost probe that accepts a connection and says nothing holds the dashboard for
  the time its Hello is given, on every attempt.
- A thread that looks up a host name lasts for as long as macOS takes to answer,
  since a lookup cannot be called off. The bench does not wait for it when it exits.
- An SSH session's own thread waits for as long as it takes the system to give up a
  killed `ssh`. The bench does not wait for that thread longer than 5 s when it
  exits.

**State**

- The SSH client, its sessions and logins, and a few flags belong to the process,
  not to a session: every `ssh` must be ended when the bench exits, whoever started
  it. Two independent users in one process would share them.
- The terminal belongs to the process too. `tty.zig` knows of one screen, and while
  that is up it handles `SIGTERM`, `SIGHUP`, `SIGINT`, and `SIGQUIT` for the whole
  process, on the thread that draws, and `SIGALRM` once one of them has come.
  Nothing else may handle them meanwhile. It also keeps back what any thread says on
  stderr, if that is the same terminal.
- `pushed.json`, the record of uploaded models, is not locked. Of two benches at
  once the later can drop an entry of the other, which costs one checksum on the
  device and never a wrong model.

**Representation**

- `stdout_limit` and `stderr_limit` count bytes without saying so. They are named
  after the fields of `std.process.RunOptions` they stand in for.

**Names**

- `DevicectlList` in `tools/zzzbench/discovery/ios.zig` has fields in `camelCase`:
  they are the keys of the JSON it is read from.
- The repository checks read the names of functions and types. That everything else
  is in `snake_case` is for a reviewer to see.

**Failure Paths**

- `engine_contract.queryInfo` leaves an unreaped child and two open descriptors
  behind when the engine cannot be executed at all: Zig 0.16 reports that failure
  without the child's process ID. The children in `tools/zzzbench/process.zig` avoid
  it with a launcher; in an exported function, that would change the errors.
- A comparison that ends in an error prints that error, and not which parts of its
  receipt could not be saved during the run.
- The dashboard cannot end a run that a probe has started. `r` pressed twice marks
  the run as failed, and the device finishes it on its own.
- A signal that ends the bench ends nothing else. An `ssh` session leaves because its
  input closes, but the host engine runs on until it next writes to its closed pipe,
  a command of `adb` until it is done, and a run on a device to its end. A comparison
  leaves a receipt without a result.
- `SIGKILL`, and a crash that is no panic, such as a bad memory access, leave the
  terminal in the mode of the screen. `reset` repairs it.
- A terminal that takes no output until a signal or a panic has ended the bench is in
  its own mode, but still shows the screen, without a cursor. `reset` repairs it. A
  bench that leaves a screen for another reason waits for the terminal without a
  limit, as any command does; Ctrl-C ends that.
- `SIGTSTP` or `SIGSTOP` sent to the bench stops it with the terminal in the mode of
  the screen, until `SIGCONT`. No key does it: on a screen Ctrl-Z is not a signal.
- What was said on stderr under a screen is lost when a signal or a panic ends the
  bench, as any thread may be in the middle of adding to it. A stderr that leads to
  a file has it.

**Costs**

- Reading a `json-object` summary builds the whole document to take two numbers from
  it, which for a dense 256 KiB takes tens of megabytes for a moment. It happens
  after the engine has exited, so it is not part of a measurement.
- Each repetition has room for a probe's CPU usage record, about 4 KiB, whether or
  not there is one: under half a megabyte for the largest comparison.
- `--model` with a path resolves every listed model's path once more.

**Tests**

- No test runs a real probe, engine, phone, or SSH host. What only macOS has is
  tested only there, and `zzzbench ssh check` is run by hand against a real host.
- The check on terminal output follows names. It does not see a write through
  another name for `std.debug` or for a file of std's, to a descriptor given as a
  number, or by a child that inherits the terminal.
- Some fixtures use the names of public models as sample file names.

Keep measurement policy in the coordinator, command/output translation in the
adapter layer, and rendering in the UI. Avoid adding engine source dependencies to
make an adapter work. Keep source-only tests independent of installed runtimes.
