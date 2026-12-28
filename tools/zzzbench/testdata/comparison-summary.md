# Benchmark report

Device: test-device

Model: /tmp/test\_model.gguf

Run: `2a`. 2 measured repetitions per engine; statistic: mean. Warm-up: recorded and excluded. 4 threads, 128 prompt tokens, 32 generated tokens.

Device conditions: a repetition is void if the firmware reports throttling, under-voltage or a frequency cap at any point in it, if pages are swapped out while it runs, or if the probe reports nothing while it runs. 

Commands, environment and available file digests: [plan.json](plan.json). All repetitions, failures and observed device conditions: [result.json](result.json). Raw process output is retained in each engine directory.

| Engine | Metric | Tokens/s | Ratio to baseline | Measured | Range | Spread |
|---|---|---:|---:|---:|---:|---:|
| zzz | Prompt processing | 100.00 | 1.000× | 2 | 90.00–110.00 | 20.00% |
| zzz | Generation | 20.00 | 1.000× | 2 | 20.00–20.00 | 0.00% |
| llama.cpp | Prompt processing | 50.00 | 0.500× | 2 | 49.00–51.00 | 4.00% |
| llama.cpp | Generation | 25.00 | different starting depth | 2 | 24.00–26.00 | 8.00% |
| Other \| engine | Prompt processing | — | — | — | — | unavailable |
| Other \| engine | Generation | — | — | — | — | unavailable |

Spread = (maximum − minimum) / mean × 100, over measured repetitions only. It describes observed variation, not a confidence interval or proof of a speed difference. One repetition cannot establish stability. Missing or failed repetitions suppress that engine's aggregate.

- llama.cpp warm-up 0: timeout; reason timeout; exit 137.
- Other \| engine round 1: conditions; reason pages swapped out; exit 0.
- Other \| engine round 2: nonzero_exit; reason none; exit 7.

## Process and device conditions

CPU time and memory faults cover the whole child process, including model loading and warm-up. CPU time sums all threads and can exceed elapsed wall time. These are not timings of an individual model phase. Frequency counters cover all processes on each CPU policy, within a window surrounding spawn and reap; counter reads add overhead. They do not prove throttling. Missing data stays unavailable.

| Engine | Round | User CPU ms | System CPU ms | Minor faults | Major faults | Peak memory bytes |
|---|---:|---:|---:|---:|---:|---:|
| zzz | 1 | 1.50 | 0.25 | 12 | 3 | 4096 |
| zzz | 2 | unavailable | unavailable | unavailable | unavailable | unavailable |
| llama.cpp | 1 | unavailable | unavailable | unavailable | unavailable | unavailable |
| llama.cpp | 2 | unavailable | unavailable | unavailable | unavailable | unavailable |
| Other \| engine | 1 | unavailable | unavailable | unavailable | unavailable | unavailable |
| Other \| engine | 2 | unavailable | unavailable | unavailable | unavailable | unavailable |

Frequency residency (time-weighted clock per policy; raw counter deltas in result.json):

- zzz round 1: unavailable
- zzz round 2: unavailable
- llama.cpp round 1: unavailable
- llama.cpp round 2: unavailable
- Other \| engine round 1: unavailable
- Other \| engine round 2: unavailable

## Recap

2/3 engines completed every measured repetition. Review variability and matching workloads before interpreting ratios.

Prompt processing (raw tokens/s, see ratio column for comparability):

```text
zzz                  ██████████████████████  100.00
llamacpp             ███████████░░░░░░░░░░░  50.00
```

Generation (raw tokens/s, see ratio column for comparability):

```text
zzz                  █████████████████▋░░░░  20.00
llamacpp             ██████████████████████  25.00
```

Next: repeat inconclusive measurements under comparable device conditions. This report is a run receipt; it does not certify a publication benchmark.
