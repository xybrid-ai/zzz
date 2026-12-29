# zzzbench TUI Guide

zzzbench runs an engine on a Mac, an Android phone, or an aarch64 Linux host
reached over SSH, and records what it measured. It streams the device's
telemetry while the engine runs. Set up the engine and probe first — see
[Installation](installation.md).

## Launch the TUI

From the source checkout on macOS:

```sh
zig build zzzbench -Doptimize=ReleaseFast
```

This builds, installs, and launches zzzbench. It discovers connected devices and
your Mac, then opens a picker. Use the arrow keys to move, **Space** to toggle a
device, and **Enter** to continue. A single available device is selected
automatically. A missing probe is expected in a source-only checkout; see
[supplied binaries](installation.md#supplied-binaries).

> **Note**: Benchmark with a release build. Plain `zig build zzzbench` makes a
> debug build for development, which adds its own overhead to the Mac you may be
> measuring.

The examples below use the source launcher. With a runtime bundle, replace
`zig build zzzbench -Doptimize=ReleaseFast --` with `bin/zzzbench`; with
zzzbench on your `PATH`, use `zzzbench`. Add `--help` for a summary of the options,
or see [Commands and Options](#commands-and-options).

## Pick a Device

Limit discovery to Android phones, your Mac, or [SSH hosts](#ssh-hosts):

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --platform android
zig build zzzbench -Doptimize=ReleaseFast -- --platform host
zig build zzzbench -Doptimize=ReleaseFast -- --platform linux
```

Android discovery requires `adb` on your Mac, USB debugging enabled on the phone,
and authorization of the connected computer. To select a device without the
picker, list its ID and pass it to `--devices`:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- devices --json
zig build zzzbench -Doptimize=ReleaseFast -- --devices DEVICE_ID
```

Each `adb` command that finds or sets up a phone has 10 seconds to answer, and
one that does not is named on stderr. Uploads to a phone or an
[SSH host](#ssh-hosts) take as long as they need, but zzzbench stops one that
makes no progress for five minutes. What a failed upload left there is removed,
unless the device is out of reach. Checksums of files on a phone or an SSH host
have 10 minutes.

zzzbench reaches the probe on a phone through a port that `adb` forwards. It uses
one that is there already, makes one when there is none, and leaves it in place
when it exits, because another zzzbench may be using it. `adb forward --list` shows
it.

When `adb` or `devicectl` is installed but fails to list its devices, the picker
opens and says so, even if your Mac is the only device found. Without a terminal,
choose with `--devices` or `--platform`.

Only one probe can serve an Android phone at a time. If a probe started from
another workspace holds it, zzzbench shows that probe's process ID and uptime.
In a terminal it asks before stopping it; without one it refuses and prints the
`adb shell kill` command to run. Pass `--replace-probe` to stop it without asking.
Stopping a probe also stops any benchmark it is running.

Your Mac's probe listens on `tcp:7779` and serves one dashboard at a time. When
zzzbench can neither reach it nor start one, it names the processes involved and
the fix:

| Error | Meaning |
|-------|---------|
| `HostProbeBusy` | A probe holds the port and serves another dashboard; quit that dashboard. A probe from another build is named too: stop it, and this build starts its own |
| `HostProbeNotAnswering` | A probe holds the port but answers nobody; stop it |
| `HostProbePortTaken` | Another program holds the port |
| `HostProbeExited` | The probe zzzbench started exited; its last line is quoted |
| `HostProbeSlow` | The probe zzzbench started has not answered within 3 s; it may still be starting |
| `HostProbeBootstrapFailed` | The cause could not be told apart without `lsof`; run `lsof -nP -iTCP:7779` |

The probe zzzbench starts writes its output to
`$XDG_CACHE_HOME/zzzbench/host-probe.log`, else `~/.cache/zzzbench/host-probe.log`.

Use comma-separated IDs for several devices, or `--all` for all available devices
(up to five). An explicit probe endpoint connects directly and skips discovery:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- tcp:17879
```

Add other devices whose probes are running with `--probe LABEL:ENDPOINT`:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- tcp:17879 --probe phone:tcp:17880
```

When a device does not connect, `--probe-test` checks that its probe answers and
streams telemetry. It prints the result without opening the dashboard, and exits
with `1` if a probe fails:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --probe-test tcp:17879
```

## SSH Hosts

zzzbench also benchmarks aarch64 Linux hosts, such as a Raspberry Pi 5, over SSH.
A host needs OpenSSH access and a login shell that prints nothing for
non-interactive sessions: the probe's binary stream shares that channel, as scp
does. The engine and probe come from the runtime bundle or the
[Linux overrides](installation.md#aarch64-linux-over-ssh).

Hosts in `~/.ssh/config` are listed under one row at the bottom of the picker.
Open it with **Space** or **→**; each host is contacted only then. zzzbench asks
eight hosts at a time, and the others show `queued` until their turn; those you
launch are asked next. Hosts you use often can be named in `config.toml` instead
and are checked as soon as the picker opens:

```toml
ssh_hosts = ["bench@board.example"]
ssh_config_exclude = ["work-*", "nas"]   # hide ~/.ssh/config aliases; ["*"] hides them all
```

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --platform linux
zig build zzzbench -Doptimize=ReleaseFast -- --devices ssh:my-pi
```

Past 1024 aliases, or an unusually large set of included files, the rest of
`~/.ssh/config` is left out and a message on stderr says so.

An SSH host's ID is `ssh:` followed by its `ssh_hosts` entry or alias. Each host
is asked once what it is, without prompting. A host that cannot be used stays
listed with its reason:

| State | Meaning |
|-------|---------|
| `password`, `new-host-key` | Needs a password or a new host key confirmed; select it to log in |
| `auth-failed` | Every key was refused and the host accepts nothing else |
| `host-key-changed` | The host key differs from your `known_hosts` |
| `unresolved`, `unreachable` | The name does not resolve, or the host does not answer |
| `unsupported` | Not aarch64 Linux |
| `ssh-missing`, `ssh-unusable` | This computer's OpenSSH client is missing or broken |
| `shell-output` | A login script writes to stdout in non-interactive sessions |

Select a `password` or `new-host-key` host and launch: OpenSSH asks in the
terminal, and zzzbench never sees what you type. That login carries every
connection to the host for the rest of the run, so you type the password once per
host. Without a terminal the host is refused, unless `SSH_ASKPASS` and
`SSH_ASKPASS_REQUIRE=force` are set. No other ssh that zzzbench starts prompts.

zzzbench stages the probe and the engine for the host's CPU in
`~/.cache/zzzbench/zzz-<id>/` on the host, one directory per checkout. Each
upload is verified by SHA-256, then checked — the engine for its contract and CPU
tier, the probe for a Linux greeting — before it replaces the previous file.
Unchanged files are not uploaded again. `ssh:HOST` stages and then connects;
`ssh:HOST:DIR` connects to a directory as it is. Models sync to `DIR/models/`, as
they do to a phone.

To compare against llama.cpp, build it on the host at `~/llama.cpp/build`; staging
links it as `DIR/llamacpp`, where the built-in adapters look. On a Raspberry Pi
the probe also reads the firmware's throttling state and measured ARM clock,
which needs the SSH user in the `video` group.

> **Warning**: Never expose a probe started with `--allow-exec` on a TCP port
> another machine can reach. The probe does not authenticate clients, so anyone
> who can connect can run commands as its user. Use SSH for any device other
> than this Mac.

### Check an SSH Host

```sh
zig build zzzbench -Doptimize=ReleaseFast -- ssh check my-pi --json
```

`ssh check` verifies that a probe and the processes it starts end when their
session does: on disconnect, crash, timeout, or a stalled connection. It needs
key access but no model or engine. It stages a probe and small fixture scripts in
a private temporary directory on the host and removes them afterwards. `--json`
prints the report to stdout.

| Exit | Meaning |
|------|---------|
| `0` | Every case passed and cleanup was verified |
| `1` | A lifecycle case failed |
| `2` | Bad usage, a missing prerequisite, an unsupported host, or an incomplete check |
| `130` | Interrupted; cleanup was attempted and reported |

## Models

zzzbench lists GGUF models from the Hugging Face cache
(`~/.cache/huggingface/hub`), `./fixtures/models`, and directories configured in
`~/.config/zzzbench/config.toml` (or `$XDG_CONFIG_HOME/zzzbench/config.toml`):

```toml
model_dirs = ["/absolute/path/to/models"]
```

Each list in `config.toml` holds up to 256 entries. A longer `ssh_hosts` or
`ssh_config_exclude` is ignored, and with a longer `model_dirs` no models are
listed; the message names the list. The same goes for a `config.toml` you may not
read. A directory of models you may not read is named on stderr, and the models
elsewhere are listed.

```sh
zig build zzzbench -Doptimize=ReleaseFast -- models --json   # list what zzzbench found
```

The catalogue reads GGUF metadata only; the engine decides whether it can load a
model. Known embedding models are marked unavailable in the picker. An architecture in the
engine's capability list does not guarantee every quantization will load.

## Run Parameters

Choose a model from the catalogue and set the workload before opening the TUI:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --model example-model --threads 4 \
  --n-prompt-tokens 256 --n-generate-tokens 64
```

`--model` accepts a catalogue name, a catalogued file name with or without
`.gguf`, or a path to a catalogued GGUF file. A name or prefix that fits more
than one model is refused, with the candidates listed; pass a file name or path
instead. Configure its directory above if it is not in the Hugging Face cache.
Device discovery still runs when you supply model or workload options. Press
**`r`** to start; **`m`** changes the model and **`p`** edits parameters in the
dashboard.

To generate text instead of using the synthetic benchmark token sequence:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --model example-model --prompt "Explain gravity" --show-output
```

Real text changes the prefill workload, so compare runs with the same prompt.

When the dashboard runs an engine directly on the Mac, the final report stays
provisional until stdout ends on a frame boundary and the engine exits with
status zero. A missing or invalid measurement, a broken stream, cancellation
or a failed exit leaves the run without a result. The dashboard keeps the
first 1 KiB of stderr for diagnostics and drains the rest as the run proceeds.

The dashboard stops a local run after five minutes without stdout. Once it
receives the final report or observes the process exit, it allows up to five
seconds for the run to finish.

## Dashboard Keys

| Key | Action |
|-----|--------|
| `r` | Run the benchmark; press again to stop a Mac run |
| `m` | Choose a model |
| `p` | Edit run parameters |
| `c` | Compare devices side by side |
| `s` | Sort compared devices by speed |
| `o` | Show or hide generated text (run with `--prompt TEXT`) |
| `e` | Export the screen |
| `q` | Quit |

## Compare Engines

`compare` runs zzz and one or more other engines on the same model through a
probe, then prints the results:

```sh
/absolute/path/to/zzzprobe tcp:17879 --allow-exec
```

```sh
zig build zzzbench -Doptimize=ReleaseFast -- compare tcp:17879 --engine-bin /absolute/path/to/zzz \
  --model /absolute/path/to/model.gguf --vs llamacpp --reps 3
```

zzz is always the baseline. Add more engines with repeated `--vs`. Omit the
`compare` subcommand to watch the comparison in the TUI:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- tcp:17879 --engine-bin /absolute/path/to/zzz \
  --model /absolute/path/to/model.gguf --vs llamacpp --reps 3
```

Both comparison modes connect to an already running probe, on one device. They do
not perform device discovery, so they refuse options such as `--platform`,
`--devices`, and `--probe`: name the device by its endpoint. Without one they use
`tcp:7779`. Model and executable paths must be accessible on the machine
running that probe. An SSH host is the exception: `compare ssh:HOST` stages the
host first, and syncs a `--model` this computer can read:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- compare ssh:bench@board.example \
  --model /absolute/path/to/model.gguf --vs llamacpp
```

A device runs one measurement at a time. On a device busy with another bench's
run, `compare` asks again every 5 s for up to 10 minutes, and a dashboard **`r`**
starts nothing.

A comparison that loses its probe ends there and prints what it has. The
repetition that was running fails as `transport`, and its reason names the error,
such as `ProbeGone`, or `ClientDeadline` for a probe that said nothing until 30 s
past the five minutes a repetition may take. The rest are `not_run`, and an engine
that is short of a repetition gets no rate.

On a Linux host, a repetition is void — recorded with its reason and left out of
the results — if the firmware reports throttling, under-voltage, or a frequency
cap during it, if pages are swapped out while it runs, if the device has a
firmware interface the probe cannot read, or if the probe reports nothing while it
runs. A short run still counts, because the probe sends a last report just before
the run ends. Android repetitions are not judged this way, nor are those of a
probe too old to report these conditions. Install `llama-bench` separately and
configure its path in an adapter manifest if it differs from the built-in default.

Built-in adapters cover llama.cpp's `llama-bench`. Add your own with manifests
in `~/.config/zzzbench/engines/` (or `$XDG_CONFIG_HOME/zzzbench/engines/`), or
pass `--engine-dir DIR`. List what zzzbench will use:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- engines --json
```

See [Engine adapters](adapters.md) for the manifest format.

> **Note**: The same model file does not mean the same workload. Check prompt
> length, generation length, context depth, warmup, and threads before reading
> a ratio between engines.

To show a rate you already have beside the dashboard's own, name it with
`--compare`. `--engine` does the same for the headline figure until a run
replaces it:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- --compare example-engine:18.5
```

Both take `NAME:RATE` and measure nothing. The name must not be empty, and the
rate is a decimal number of tokens per second above zero. Anything else, such as
`0`, `inf`, or `1_000`, is refused before device discovery starts.

Typed rates are for the dashboard only. A comparison, a listing, `ssh check`, and
`--probe-test` refuse them, so one never reaches a measured result or a receipt.

## Commands and Options

A command goes first, as in `zzzbench devices --json`. With no command, zzzbench
opens the dashboard, or the live comparison when you pass `--vs`. An option the
command does not take is refused before any device is contacted, and the message
names what does take it.

| Option | Purpose | Taken by |
|--------|---------|----------|
| `--platform NAME` | Limit discovery to `android`, `ios`, `host`, or `linux` (default `all`) | dashboard, `--probe-test`, `devices` |
| `--devices ID[,ID...]`, `--all` | Select devices without the picker | dashboard, `--probe-test` |
| `--replace-probe` | Stop another workspace's probe on an Android phone | dashboard, `--probe-test` |
| `--probe LABEL:ENDPOINT` | Add a device whose probe is running, up to four | dashboard, `--probe-test` |
| `--model`, `--prompt`, `--threads`, `--n-prompt-tokens`, `--n-generate-tokens` | [Run parameters](#run-parameters) | dashboard, comparisons |
| `--kernel NAME` | CPU kernel to ask the engine for: `auto`, `sdot`, `vector`, or `scalar` | dashboard, comparisons |
| `--engine-bin PATH` | Host engine executable | dashboard, comparisons |
| `--engine-model PATH` | Model the Mac's own engine starts with | dashboard |
| `--show-output` | Show generated text | dashboard |
| `--multi NAME` | Layout for several devices: `bands` or `race` | dashboard |
| `--engine NAME:RATE`, `--compare NAME:RATE` | [Rates you already have](#compare-engines) | dashboard |
| `--vs ID[,ID...]` | Engines measured against zzz, up to four | comparisons |
| `--reps N` | Measured repetitions per engine, 1 to 16 (default 3) | comparisons |
| `--stat NAME` | How repetitions become one number: `mean` or `best` (default `mean`) | comparisons |
| `--engine-dir DIR` | Additional adapter manifests | comparisons, `engines` |
| `--json` | Print JSON | `compare`, `devices`, `models`, `engines`, `ssh check` |

"Comparisons" means both `compare` and `--vs` without it. `--auto-android` and
`--auto-ios` are older names for a platform filter, and `--auto` asks for discovery
as well as the endpoint you typed. `--logo`, `--logo-at`, and `--credit` are for
artwork, which this build does not include.

An endpoint is `tcp:PORT` on this computer, `tcp:HOST:PORT`, `ssh:HOST`,
`ssh:HOST:DIR`, or the path of a Unix socket. A path needs a slash, as in
`./probe.sock`, so that a mistyped command is not taken for one. The dashboard,
comparisons, and `--probe-test` take one endpoint; the other commands take none.

### Command-Line Changes

Earlier versions ignored most of what a command had no use for. Now it is refused
with exit status `2`, and a few other command lines have changed:

| Before | Now |
|--------|-----|
| `zzzbench compare tcp:17879 --model PATH --vs llamacpp --engine zzz:20` ran without the typed rate | Leave it out, or show it on the dashboard: `zzzbench --engine zzz:20` |
| `zzzbench compare --platform android --model PATH --vs llamacpp` compared on `tcp:7779` | Name the device: `zzzbench compare tcp:17879 --model PATH --vs llamacpp` |
| `zzzbench tcp:17879 --reps 5` opened the dashboard | Name the engine to compare with: `zzzbench tcp:17879 --model PATH --vs llamacpp --reps 5` |
| `zzzbench --model PATH --vs llamacpp --json` drew the comparison | Use the command that prints: `zzzbench compare --model PATH --vs llamacpp --json` |
| `zzzbench devices --threads 4` listed the devices | Leave out what a listing has no use for: `zzzbench devices` |
| `zzzbench --probe-test tcp:17879 --model NAME` tested the probe | `zzzbench --probe-test tcp:17879` |
| `zzzbench --json devices` took `devices` for a socket | The command goes first: `zzzbench devices --json` |
| `zzzbench probe.sock` connected to a socket in the current directory | `zzzbench ./probe.sock` |
| `zzzbench --probe phone:probe.sock` did the same | `zzzbench --probe phone:./probe.sock` |
| `zzzbench tcp:17879 --probe tcp:17880` added a device called `tcp` that never connected | Give it a label: `zzzbench tcp:17879 --probe phone:tcp:17880` |
| `zzzbench tcp:17879 tcp:17880` connected to the last one | `zzzbench tcp:17879 --probe phone:tcp:17880` |
| `zzzbench --devices DEVICE_ID --all` opened only the devices named | Leave out `--all`: `zzzbench --devices DEVICE_ID` |
| `zzzbench devices help` listed the devices | Prints the help, as `--help` does wherever it stands |
| `zzzbench ssh check --json my-pi` was refused | Runs, as `zzzbench ssh check my-pi --json` does |
| `zzzbench ssh check @pi --json` printed a report of a check that could not run | Give the user too, or leave out the `@`: `zzzbench ssh check pi --json`. `@pi`, `pi@`, and a host with control characters or invalid UTF-8 are refused in any endpoint |
| `ZZZBENCH_RUNS_DIR=DIR zzzbench compare ...` exited with `2` and ran nothing when it could not create its receipt in `DIR` | Runs, prints its numbers, and [exits](#exit-codes) as it would with a receipt; a script that needs one checks for it: `ls DIR/*/result.json` |
| `zzzbench compare ...` exited with `0` when no engine had a result | Exits with `1`, and prints what went wrong as before |
| `zzzbench compare ... >&-`, which has no stdout, sent its numbers to the probe and exited with `0` | Sends the probe nothing but requests, and exits with `2` |
| `zzzbench --help` and the dashboard exited with `1` and an error trace when stdout could not be written, as on a full disk | Exit with `2`, and stderr says why |

### Output Changes

The JSON says what it said before, except where a row below names it, and except
that hosts and manifests now refused are not in it. The rest has changed where
text was lost, cut without saying so, or shown as it came:

| Output | Before | Now |
|--------|--------|-----|
| `devices`, `models`, `engines`, `compare`, and `--help` in a file that already holds text, as in `(date; zzzbench engines) > FILE` | Replaced that text | Follows it |
| The tables of `devices`, `models`, and `engines` | An accented or wide name shifted the rest of its row, and control characters reached the terminal | The columns line up, and a control character shows as `?`; scripts should read `--json` |
| A device's label in `--probe-test` | Cut at 48 characters | Whole |
| A message that quotes `adb`, `devicectl`, `ssh`, or a probe | Ran its lines together, and cut long text without saying so | Starts each line after the first with `\|`, and leaves out the middle of a long text, as in `[88 B left out]` |
| The name of a command that ran out of time | Cut without saying so when too long to print | Ends in `...` when cut |
| A phone or SSH host that could not be set up | The name of an error, as in `device setup failed: AdbTimeout` | Says what to do about it, unless the message above it has |
| An upload to an SSH host that cannot check it, as without `sha256sum` | Said that the file arrived with a different SHA-256 | Says what the host said |
| An SSH login that failed behind a long banner | `ssh-error`, and a general hint | Names the reason, such as a wrong password |
| `compare` with an engine it cannot use | The name of an error, as in `zzzbench compare: FileNotFound` | Names the engine, and `--engine-bin` |
| `compare` with a run an engine does not support | Gave the reason twice | Gives it once |
| `--reps`, `--threads`, or a token count that is too large | `requires a positive integer` | Names the largest number the option takes |
| A comparison with `--prompt`, which [some adapters](adapters.md#fields-and-templates) take | Gave the length of the synthetic prompt, which was not used, as in `pp16/tg32` and `"n_prompt": 16` | The table, `SUMMARY.md`, and the screen say `text prompt`, and `policy.n_prompt` is null in `result.json`, `plan.json`, and `compare --json` |
| `policy` in the same JSON | Did not say what the prompt was, nor the `--kernel` asked for | Ends with two more fields: `prompt_kind`, which is `synthetic` or `text`, and `kernel` |
| A comparison that loses its probe | Tried every repetition left, which with a probe that hangs took over five minutes each, and gave `transport` as the reason for all of them | Ends there: the reason names the error, as in `ClientDeadline`, and the repetitions left are `not_run` |
| A repetition on a Linux host during which the probe reported nothing | Counted, as if nothing had been wrong with the device | Is void, and its reason says `device state unknown` |
| An engine whose good repetitions do not all report a phase, in the table and `SUMMARY.md` | Had no rate for it, and nothing said why | Still has none, and the reason, `no rate in some repetitions`, stands where the ratio would; in the JSON it is the phase's `ratio_reason` |
| The Raspberry Pi firmware's state when only a report from before the run had it | `SUMMARY.md` said that throttling was not judged, though it had voided the repetition, and `telemetry.firmware` in the JSON was null | Both have it. The second value of `since_boot`, which is what the run left behind, is then null |
| Repetitions that were not run, in the table and `SUMMARY.md` | A line for each, with an exit code | One line for each engine, as in `rounds 2 to 3: not run` |
| `--logos` when its output cannot be written, as on a full disk | `SocketError` | The reason, as in `NoSpaceLeft` |
| DEL and the characters U+0080 to U+009F in `result.json`, `plan.json`, and the `--json` of `compare`, `devices`, `models`, `engines`, and `ssh check` | Written as they came | Written as `\u` escapes, which a JSON reader turns back into the same characters |
| A name or path that is not valid UTF-8, in the same JSON | An array of numbers where a string belongs | Always a string, with U+FFFD for each byte that is not UTF-8. Such a path [does not name its file exactly](#results) |
| The same in `SUMMARY.md` | Written as it came, which made the file invalid UTF-8 | U+FFFD, as in the JSON |
| `devices` with a host such as `@pi` or `pi@` in `~/.ssh/config` or `ssh_hosts` | Listed, though ssh cannot reach it | Left out, and stderr says how many were |
| `engines` and `compare` with a manifest that has a NUL byte in a string or an empty `bin.*` path | Took the manifest | Exits with `2`, and names the file and line |
| A `config.toml`, a directory of models, or `~/.config/zzzbench/engines/` that you may not read | Taken for a missing one | Reported on stderr. `models` exits with `2` for the first, `engines` and `compare` for the last |
| `engines` and `compare` with an `--engine-dir` or a manifest that cannot be read | The name of an error, as in `engine discovery failed: FileNotFound` | Names the directory or file |
| A model that is on the device when the [upload record](#results) cannot be written | Refused, as in `model sync failed: AccessDenied`; `--model` exited with `2` | Used, and stderr names the record |

### Screen Changes

| Screen | Before | Now |
|--------|--------|-----|
| All of them, for an arrow or function key they have no use for | Took the letters inside it for keys: F2 quit the dashboard, and any arrow stopped a live comparison | Does nothing |
| The dashboard's footer, for a message that does not fit beside the keys | Cut the message, on a narrow terminal to nothing | Gives it the whole row for the seconds it is shown |
| The dashboard's status line when `adb` fails to put a model on a phone | The name of an error, as in `model sync failed: AdbCommandFailed` | What `adb` said, as in `model sync failed: No space left on device`. stderr has all of it |
| The dashboard's title with long names | Left out the status, `reconnecting` too | Keeps the status, and cuts the names |
| The thermal verdict when no temperature was read | `cooled — ready to run` | `thermals not reported` |
| A run that failed, in the race and among the peers | Kept its last average, and could lead or sort first with it | Has no rate |
| A device lost during a comparison | Not counted, as in `1 of 2 devices ran`; losing the first device last left the footer at `1/2 finished` | Counts as failed, and the footer says when the comparison is over; one that had finished keeps its result |
| `--compare` with a long name | Pushed the rate and the ratio off the row | Cuts the name |
| Tabs and Windows line endings in the generated text | Showed as `?` | A tab is four spaces, and the line ends |
| What the device picker says of a host with a very long name | Nothing | Shortens the name |
| The device picker, model list, and run parameters on a terminal under 56 by 20 | Took keys for choices they did not show | Say which size they need, and take only the keys that cancel |
| The device picker with stdout redirected, as in `zzzbench \| tee FILE` | Drawn for 86 by 24 whatever the terminal's size | Drawn for the terminal |
| The run parameters under 66 columns | Wrapped the row of keys | Has two rows of keys |
| The live comparison, and the progress of a model upload | Long names and narrow terminals wrapped their rows | Names are cut to the row; on a narrow terminal the comparison closes up its columns and leaves out words, never part of a number. A path in the comparison keeps its end, where the file's name is |
| A finished live comparison, when the terminal changes size | Stayed as it was drawn, cut or wrapped | Is laid out again |
| The terminal, when a signal such as `SIGTERM` ends the bench, or a panic does, while a screen is up | Stayed on that screen, with no cursor and no echo, until `reset` | Is as it was before the bench started, and the exit status is the signal's as before |
| A message on stderr while a screen is up, such as why `--model` was refused or why the dashboard ended | Was written on that screen, and went with it | Follows once the screen has closed, one said several times only once. A stderr that leads to a file or a pipe has it at once, as before |
| The live comparison on a terminal with few rows | A frame taller than the terminal scrolled, and its first rows were lost | The headings go first, then everything but the line that says which key stops the run or leaves the screen |

The table a live comparison prints when it closes still names the device, model,
and receipt in full.

## Results

| Output | Location |
|--------|----------|
| Comparison receipts | `$ZZZBENCH_RUNS_DIR`, else `$XDG_STATE_HOME/zzzbench/runs`, else `~/.local/state/zzzbench/runs`, else `./zzzbench-runs` |
| Screen exports | `./exports` |
| Model upload record | `$XDG_CACHE_HOME/zzzbench/pushed.json`, else `~/.cache/zzzbench/pushed.json` |

Each receipt holds the plan, the raw output of every process, the result JSON,
and a `SUMMARY.md`. It has a directory of its own, named for the time in UTC and
the run, with `-2` and so on after it if that name is taken. Receipts can contain
local paths, device identifiers, and configuration; review them before sharing.

A file's or device's name need not be valid UTF-8. The JSON files of a receipt, its
`SUMMARY.md`, and the `--json` of every command have U+FFFD in place of each byte
that is not, so a path with that character in it does not name its file exactly.
The engines themselves always get the path unchanged.

A comparison that cannot save all of its receipt still runs and prints its
numbers. stderr names what is missing after them, and also before the first run
when it is the directory or the plan, so you can stop a long comparison early.
`SUMMARY.md` says what is missing too.

The upload record lets later runs check a model's size instead of a full
on-device checksum. Deleting it is safe: the next run verifies by checksum and
skips unchanged uploads. When it cannot be written, as on a full disk, stderr says
so and the model is used all the same.

## Exit Codes

| Exit | Meaning |
|------|---------|
| `0` | The command finished, or you closed the device picker without choosing. A comparison has a result for at least one engine |
| `1` | The work ran and failed, such as an `ssh check` case, a `--probe-test`, a broken dashboard session, or a comparison with no result for any engine |
| `2` | Bad usage, or something the command needs is missing, unreadable, or refused. A comparison could not run, or the output of any command could not be written, as on a full disk or with stdout closed |
| `130` | `ssh check` was interrupted |

When `devices`, `models`, or `engines` exits with `2`, the reason is on stderr and
stdout stays empty, so a script never reads part of a list.

`compare` and `--vs` exit with `0` when at least one engine has a rate; check the
result for engines without one, and for repetitions that failed, were void, or
were not run. They exit with `1` when none has, including when you stopped the
comparison or its probe was lost before any engine was done. What went wrong is
then in the same table, JSON, and receipt as any result: the failed repetitions, or
the reason why good ones make up no rate, such as `no rate in some repetitions`.
Neither code says whether the [receipt](#results) could be saved: a script that
needs the evidence should check that `result.json` is there, and stderr for
anything else that is missing.

[`ssh check`](#check-an-ssh-host) lists what each code means for its cases.
