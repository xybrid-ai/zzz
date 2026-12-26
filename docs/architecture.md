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
the staged probe with `--stdio`. Local comparisons also use this probe transport. The ordinary
local dashboard has a direct engine runner; these are distinct execution paths.

## Source Map

| Location | Responsibility |
|---|---|
| `tools/zzzbench/main.zig`, `cli.zig` | Process setup, command parsing, one switch over the command |
| `tools/zzzbench/dashboard_command.zig`, `list_command.zig` | Launching the dashboard; the `devices`, `models` and `engines` listings |
| `tools/zzzbench/open_devices.zig`, `host_engine.zig` | The devices and the host engine a command line names or finds |
| `tools/zzzbench/session/session.zig` | A running dashboard: its state, reconnecting, what a frame is drawn from |
| `tools/zzzbench/session/connection.zig`, `device_set.zig`, `host_run.zig` | The parts of that state: a probe connection, the devices, the host engine's run |
| `tools/zzzbench/session/models.zig`, `devices.zig`, `runs.zig` | Choosing a model, changing the devices, starting and completing a run |
| `tools/zzzbench/session/events.zig` | The event loop: poll, fold in what arrived, handle keys, redraw |
| `tools/zzzbench/compare_command.zig` | `zzzbench compare` and `--vs`: one comparison, run and printed |
| `tools/zzzbench/comparison/plan.zig`, `run.zig`, `aggregate.zig` | Policy and ordering, repetitions and their events, rates and ratios |
| `tools/zzzbench/comparison/result.zig` | The measured result, the only one every output reads |
| `tools/zzzbench/comparison/json.zig`, `table.zig`, `markdown.zig` | `plan.json` and `result.json`, the terminal table, `SUMMARY.md` |
| `tools/zzzbench/comparison/receipt.zig` | Saved run evidence, and what is said when part of it cannot be saved |
| `tools/zzzbench/comparison/prepare.zig`, `probe_transport.zig`, `live.zig` | From command line to plan, repetitions on a probe, state shared with the screen |
| `tools/zzzbench/engine_manifest.zig`, `engine_registry.zig` | Manifest validation, discovery, overrides |
| `tools/zzzbench/engine_command.zig`, `engine_parser.zig` | Direct argument construction and output interpretation |
| `tools/zzzbench/exec_client.zig`, `wire.zig`, `link.zig` | Probe requests, responses, connecting and reconnecting |
| `tools/zzzbench/engine.zig` | Direct host runner and engine progress state |
| `tools/zzzbench/discovery/`, `bundle.zig`, `model_sync.zig` | Device discovery, supplied-binary setup, model transfer |
| `tools/zzzbench/ssh_*.zig`, `remote_digest.zig` | SSH transport, logins, staging, lifecycle checks, on-device digests |
| `tools/zzzbench/model_catalog.zig`, `shared/gguf_metadata.zig` | Model-file discovery and metadata-only inspection |
| `tools/zzzbench/tty.zig` | The one way out to the terminal: exact output, filtered diagnostics |
| `tools/zzzbench/ui/`, `viewport.zig` | Terminal screens, and the sizes they are laid out for |
| `shared/proto.zig`, `engine_contract.zig` | Probe wire format and zzz executable identity contract |
| `shared/net_compat.zig`, `time_compat.zig` | Platform utilities |
| `tools/zzzbench/tests.zig` | Explicit import root for application tests |
| `tools/zzzbench/update_golden.zig` | Writes the dashboard snapshot for `zig build update-golden` |
| `tools/tidy.zig` | Reachability, test registration, documented build steps |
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
  SSH checks. Android and SSH setup transfer supplied binaries. Runtime download, signing, and
  installation automation are separate work.

Keep measurement policy in the coordinator, command/output translation in the
adapter layer, and rendering in the UI. Avoid adding engine source dependencies to
make an adapter work. Keep source-only tests independent of installed runtimes.
