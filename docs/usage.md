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
zzzbench on your `PATH`, use `zzzbench`. Add `--help` for a summary of the options.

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
makes no progress for five minutes. Checksums of files on a phone have 10 minutes.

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
listed; the message names the list.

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

Both comparison modes connect to an already running probe; they do not perform
device discovery. Model and executable paths must be accessible on the machine
running that probe. An SSH host is the exception: `compare ssh:HOST` stages the
host first, and syncs a `--model` this computer can read:

```sh
zig build zzzbench -Doptimize=ReleaseFast -- compare ssh:bench@board.example \
  --model /absolute/path/to/model.gguf --vs llamacpp
```

A device runs one measurement at a time. On a device busy with another bench's
run, `compare` asks again every 5 s for up to 10 minutes, and a dashboard **`r`**
starts nothing.

On a Linux host, a repetition is void — recorded with its reason and left out of
the results — if the firmware reports throttling, under-voltage, or a frequency
cap during it, if pages are swapped out while it runs, or if the device has a
firmware interface the probe cannot read. Android repetitions are not judged this
way. Install `llama-bench` separately and configure its path in
an adapter manifest if it differs from the built-in default.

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

## Results

| Output | Location |
|--------|----------|
| Comparison receipts | `$ZZZBENCH_RUNS_DIR`, else `$XDG_STATE_HOME/zzzbench/runs`, else `~/.local/state/zzzbench/runs`, else `./zzzbench-runs` |
| Screen exports | `./exports` |
| Model upload record | `$XDG_CACHE_HOME/zzzbench/pushed.json`, else `~/.cache/zzzbench/pushed.json` |

Each receipt holds the plan, the raw output of every process, the result JSON,
and a `SUMMARY.md`. Receipts can contain local paths, device identifiers, and
configuration; review them before sharing.

The upload record lets later runs check a model's size instead of a full
on-device checksum. Deleting it is safe: the next run verifies by checksum and
skips unchanged uploads.

## Exit Codes

| Exit | Meaning |
|------|---------|
| `0` | The command finished, or you closed the device picker without choosing |
| `1` | The work ran and failed, such as an `ssh check` case or a broken dashboard session |
| `2` | Bad usage, or something the command needs is missing, unreadable, or refused |
| `130` | `ssh check` was interrupted |

When `devices`, `models`, or `engines` exits with `2`, the reason is on stderr and
stdout stays empty, so a script never reads part of a list. `compare` exits with
`0` once it prints a result; check the result for repetitions that failed or were
void. [`ssh check`](#check-an-ssh-host) lists what each code means for its cases.
