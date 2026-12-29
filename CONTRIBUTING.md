# Contributing to zzz

Thank you for your interest in contributing to zzz! This guide will help you get started.

This repository holds zzz's open tooling and public interfaces. The engine and
probe are distributed as binaries, so you can build and test everything here
without them, without a model, and without a connected device.

## Code ownership

This repository is the source of truth for zzzbench, engine adapters, the shared
public interfaces, and their documentation. Submit changes here as pull requests
against `main`.

## Where to start

If you're looking for a first task, browse the [`good first issue`](https://github.com/xybrid-ai/zzz/labels/good%20first%20issue) label — these are scoped to be self-contained, with clear acceptance criteria.

The main areas are:

- **zzzbench** — the terminal app: screens, device setup, comparisons, and reports (`tools/zzzbench/`)
- **Engine adapters** — support for benchmarking other runtimes ([docs/adapters.md](docs/adapters.md))
- **Shared interfaces** — the probe wire format and the engine contract (`shared/`)
- **Documentation** — guides under `docs/`

Medium-difficulty tasks are labeled [`help wanted`](https://github.com/xybrid-ai/zzz/labels/help%20wanted). If you want to claim an issue, leave a comment so we can avoid duplicate work — no formal assignment process is needed.

## Prerequisites

- **Zig** 0.16.0 exactly — the version in `.zigversion`. Download it from
  [ziglang.org](https://ziglang.org/download/) and check with `zig version`.
  The repository tests fail on any other compiler.
- **macOS** to build and run the zzzbench app. Linux runs the full test suite.
- **Git** for version control

No Python, model download, or shader compiler is needed. The first build fetches
the pinned [tuiz](https://github.com/xybrid-ai/tuiz) terminal toolkit.

## Dev Environment Setup

```bash
git clone https://github.com/xybrid-ai/zzz.git
cd zzz
zig build test
```

## Building

```bash
zig build -Doptimize=ReleaseFast           # Install zig-out/bin/zzzbench (macOS)
zig build check                            # Compile everything, run nothing
zig build zzzbench                        # Build, install, and discover devices
```

Two commands work without an engine or probe:

```bash
zig build zzzbench -- engines --json      # List engine adapters
zig build zzzbench -- models --json       # List discovered models
```

Running `zzzbench` with no arguments starts device discovery; a missing probe is
expected in a source-only checkout. For real runs, see the
[Installation guide](docs/installation.md).

## Testing

```bash
zig build test                             # Unit, interface, and repository tests
zig build test -Dtest-filter="receipt"     # Only tests whose names match
zig build test -Dexhaustive                # Include the full rendering sweeps
zig build fmt                              # Format all Zig sources
zig build ci -Doptimize=ReleaseSafe        # Everything CI runs
```

Tests use generated model headers, recorded output, fake transports, and local
sockets. They never need engine or probe binaries, models, devices, or
credentials — keep it that way.

The same command runs the repository checks in `tools/tidy.zig`. Each failure
names the file, the line where there is one, and what to do. Fix the cause, not
the check. They cover:

- **Reach** — every Zig file is imported from a build root, every file with tests
  is listed by a test root, and every manifest in `tools/zzzbench/engines/` is
  built in
- **Documents** — build steps, repository paths, and relative links that exist, and
  a [source map](docs/architecture.md#source-map) that covers all of
  `tools/zzzbench/`
- **Configuration** — every key has an exact row with a nonempty description in the
  environment table in `docs/installation.md`
- **Code** — terminal output, names, imports, pinned layouts, and unused `pub`, as
  [Code Style](#code-style) describes

For configuration, tidy recognizes literal reads on `env`, `environ`, and
`environ_map` receivers and qualified standard-library environment APIs, plus
all `ZZZBENCH_` and `XDG_` string keys, including keys passed through constants
or helpers. Keep new keys literal: computed names and other receiver aliases
still require review.

## PR Process

1. **Fork** the repository on GitHub
2. **Create a branch** from `main`:
   ```bash
   git checkout -b your-feature-name
   ```
3. **Make your changes** — keep commits focused and minimal
4. **Ensure quality checks pass:**
   ```bash
   zig build ci -Doptimize=ReleaseSafe
   ```
5. **Push** your branch and open a Pull Request against `main`
6. **Respond to review feedback** — a maintainer will review your PR

Open a draft while you iterate; CI starts when you mark it ready for review.

### PR Guidelines

- Keep PRs focused on a single change
- Include tests for new functionality, and check that a regression test fails without the fix
- Update documentation if behavior changes
- Follow existing code patterns and conventions
- For UI changes, check narrow and wide terminals and include a screenshot
- For adapter changes, describe the executable's output, timing, and workload
- Use synthetic device names, paths, and numbers in fixtures and screenshots

Test results are not performance measurements. Real-device behavior needs its own
evidence when a change affects it.

## Code Style

When goals conflict, safety comes first, performance second, and developer
experience third. The rules marked *checked* fail `zig build test`; a reviewer looks
for the rest. The places that still differ are listed under
[Known Limits](docs/architecture.md#known-limits).

**Ownership**

- Say in the doc comment who allocates, who frees, and, for a slice or pointer that
  is borrowed, what makes it invalid.
- Put `defer` beside a temporary and `errdefer` beside each acquisition that a later
  failure must undo. Reserve room in a collection before handing it something owned.
- Return an exit status to `main`; never call `std.process.exit`, which leaves what is
  open, such as an ssh session, behind (*checked*).
- Take the allocator as a parameter: an arena for what lives as long as the result,
  a general-purpose one for what is freed on return.

**Bounds**

- Give every request, queue, buffer, retry, and wait a limit, and say what happens
  there: an error with a name, or a gap that is shown. Never cut something short
  silently.
- Start child processes through `tools/zzzbench/process.zig`, which limits their time
  and output and always ends them.

**Validation**

- Check lengths, enum values, offsets, and number conversions from outside before
  using them. Malformed input is an error; an assertion is for what the code itself
  guarantees.
- Running out of memory or being canceled is neither malformed input nor "nothing
  found". Return it as it is.
- A failed process or an incomplete run must never become a successful benchmark
  sample.

**Representation**

- Give wire values explicit widths, and pin the size of every `extern struct` in an
  exported interface at comptime (*checked*). See [shared/AGENTS.md](shared/AGENTS.md)
  before changing one.
- Put the unit in the name: `timeout_ms`, `size_bytes`, `elapsed_ns`.

**Costs**

- Keep allocation and copying visible, reuse buffers in loops, and know the most
  memory a function can hold.
- Back a claim about speed with a measurement, and keep it apart from the argument
  that the code is correct.

**Names and imports**

- `zig fmt` formatting, which `zig build ci` checks. `camelCase` functions,
  `PascalCase` types and functions that return one (*checked*), and `snake_case` for
  everything else.
- Import a file as a namespace, or one of its types: `const store =
  @import("store.zig")`, then `store.open()`. Do not pull a function or value out of
  it (*checked*).
- Make a function or value `pub` only when another file uses it (*checked*, by name)
  or std looks for it, as `std.json` does for `jsonStringify`.
- Say which thread uses a variable declared outside any function.

**Comments**

- State what the code cannot: an invariant, an owner, an unusual constraint, the
  reason an error is ignored. Leave out what the next line does and what it used
  to do.

**Terminal output**

- Reach stdout and stderr only through `tools/zzzbench/tty.zig` (*checked*), which
  writes exact output and filters diagnostics. Text from a device, engine, file, or
  argument is untrusted: pass it through `tty.safe`.
- Screens render through `tuiz`. The dashboard snapshot in
  `tools/zzzbench/ui/testdata/dashboard.golden` pins the exact output — after an
  intended visual change, run `zig build update-golden` and review the diff before
  committing it.

**Tests**

- Tests live next to the code they cover; register new test files in
  `tools/zzzbench/tests.zig` (*checked*).
- Watch a regression test fail on the old code first.
- Test the smallest valid input, the exact limit, and one past it. For parsers and
  protocols, test invalid input and incomplete runs too.
- Compare with an expected result that the code under test did not produce, such as
  literal bytes, and not only with a round trip.
- Test a failure halfway through whatever acquires several resources, with
  `failing_allocator.zig` for memory and `failing_io.zig` for files and processes.

## Adding an Engine Adapter

1. **Write a manifest** — a TOML file describing how to run the engine and read
   its output. Start from the [built-in examples](tools/zzzbench/engines/).
2. **Check it loads:**
   ```bash
   zig build zzzbench -- engines --json --engine-dir /absolute/path/to/adapters
   ```
3. **Add a synthetic output sample** under `tools/zzzbench/testdata/` if the
   output format is new, with tests in `engine_parser.zig`.
4. **Run a comparison** against your engine with `--vs your-adapter-id`.

An adapter using an existing output format needs no code. To ship one with
zzzbench, put its manifest in `tools/zzzbench/engines/`, add it to `builtin_files`
in `tools/zzzbench/engine_registry.zig`, and update the tests there and the list
in [docs/adapters.md](docs/adapters.md#discovery-and-overrides). See
[Engine adapters](docs/adapters.md) for the full reference.

## Dependencies

| Area | Manifest |
|------|----------|
| Zig packages | `build.zig.zon` |
| Zig toolchain | `.zigversion` |
| CI actions | `.github/workflows/ci.yml` |

- Prefer the standard library; add a dependency only when it earns its keep.
- Zig dependencies are pinned by URL and content hash. Changes to the terminal
  toolkit belong in [tuiz](https://github.com/xybrid-ai/tuiz); update the pin
  here once the upstream change is available.
- GitHub Actions are pinned by commit SHA.
- Third-party material must keep its notices; record artwork origins in
  [ARTWORK.md](ARTWORK.md) and license text in [NOTICE](NOTICE).

## Getting Help

- **Questions?** Open a [GitHub Issue](https://github.com/xybrid-ai/zzz/issues) or ask on [Discord](https://discord.gg/YhFHHkhbad)
- **Architecture** — the [architecture map](docs/architecture.md) covers the source layout and boundaries

## License

By contributing, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE).
