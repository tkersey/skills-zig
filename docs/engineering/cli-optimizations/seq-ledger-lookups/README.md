# Seq and Ledger lookup costs

These benchmarks compare `f374af407b7198e620c278fddc1ea9665ea716c1` (Seq 1.10.11,
Ledger 1.12.9) with the code in this revision (Seq 1.10.12, Ledger 1.12.10).
The [runner](measure.py) generates synthetic inputs and the [raw samples](results.json)
identify both pairs of executables by SHA-256. The workloads isolate three costs.
Their relative frequency in user traffic is unknown.

## What changed

- **Seq event metadata.** A shared scan and left join read event types and session IDs.
  The 1,024-output trace contains 32.4 MiB of input and returns 2,561 rows. Skipping
  serialization of unused payloads reduces peak memory while keeping every row.
  The requested-payload control includes the JSON column.
- **Seq message search.** With a turn ID on each message, looking up the first
  matching turn repeatedly scanned the growing list. The parser now indexes IDs
  on demand, borrowing the strings and retaining the first position for duplicates.
  The boundary control puts IDs only on turn boundaries. The mixed case exercises
  synthetic, unknown and duplicate IDs. The tool-heavy control has six calls per turn.
- **Ledger validation.** Two disjoint arrays of 4,096 IDs used to require
  16,777,216 comparisons. After a full array's worth of probes, Ledger can use
  a temporary string table for the remaining comparisons. Equality checks both
  directions. Reversed arrays make late matches common. The 16-by-16,384 control
  always matches the first element, so it never builds the table.

## Results

Medians of 21 pairs per case on an Apple M2 Pro running macOS 27.4, using Zig
0.17.1. Savings are 100 × (1 − candidate median / baseline median), calculated
before rounding. A negative value means the candidate used more time or memory.

| Workload | Median time (ms) | Time saved | Median peak RSS (MiB) | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `payload-metadata-8` | 5.08 → 4.60 | 9.4% | 3.64 → 3.23 | 11.2% |
| `payload-requested-8` | 5.97 → 5.59 | 6.4% | 4.50 → 4.52 | -0.3% |
| `payload-metadata-256` | 20.86 → 15.15 | 27.3% | 17.25 → 5.09 | 70.5% |
| `payload-metadata-1024` | 59.39 → 38.15 | 35.8% | 54.83 → 6.58 | 88.0% |
| `seq-explicit-32` | 4.69 → 4.86 | -3.6% | 3.34 → 3.31 | 0.9% |
| `seq-explicit-512` | 8.72 → 8.01 | 8.1% | 5.19 → 5.17 | 0.3% |
| `seq-explicit-2048` | 40.45 → 20.46 | 49.4% | 12.22 → 12.06 | 1.3% |
| `seq-explicit-8192` | 359.92 → 58.09 | 83.9% | 29.95 → 30.80 | -2.8% |
| `seq-boundary-8192` | 57.63 → 54.09 | 6.1% | 29.73 → 30.27 | -1.8% |
| `seq-mixed-ids` | 4.16 → 4.30 | -3.4% | 2.50 → 2.50 | 0.0% |
| `seq-tool-heavy-512` | 20.97 → 23.75 | -13.3% | 6.20 → 6.22 | -0.3% |
| `disjoint-32` | 4.56 → 3.69 | 19.0% | 2.52 → 2.55 | -1.2% |
| `set-equality-32` | 4.34 → 3.83 | 11.6% | 2.52 → 2.55 | -1.2% |
| `disjoint-512` | 5.31 → 3.86 | 27.4% | 2.66 → 2.72 | -2.4% |
| `set-equality-512` | 4.82 → 4.29 | 11.0% | 2.66 → 2.72 | -2.4% |
| `disjoint-2048` | 24.71 → 4.33 | 82.5% | 2.92 → 3.03 | -3.7% |
| `set-equality-2048` | 25.46 → 4.87 | 80.9% | 2.92 → 3.03 | -3.7% |
| `disjoint-4096` | 87.60 → 4.19 | 95.2% | 3.28 → 3.45 | -5.2% |
| `set-equality-4096` | 81.21 → 5.02 | 93.8% | 3.28 → 3.45 | -5.2% |
| `subset-2048-of-4096` | 36.67 → 4.88 | 86.7% | 3.05 → 3.22 | -5.6% |
| `superset-4096-of-2048` | 35.53 → 4.72 | 86.7% | 3.14 → 3.31 | -5.5% |
| `equal-duplicates` | 4.46 → 4.88 | -9.3% | 2.52 → 2.56 | -1.9% |
| `disjoint-empty` | 4.08 → 4.49 | -9.9% | 2.48 → 2.48 | 0.0% |
| `equal-mixed` | 4.34 → 4.56 | -5.0% | 2.59 → 2.61 | -0.6% |
| `disjoint-mixed` | 4.88 → 4.62 | 5.3% | 2.58 → 2.59 | -0.6% |
| `subset-16-first-of-16384` | 5.23 → 5.15 | 1.6% | 4.03 → 4.03 | 0.0% |

Nine workload medians cleared 50% on time or peak RSS. In all 21 pairs,
`payload-metadata-1024` saved 86.3–89.2% of peak RSS, `seq-explicit-8192` saved
68.7–86.2% of elapsed time, and `disjoint-4096` saved 63.0–95.9% of elapsed time.
The explicit-ID search used 0.84 MiB more median peak RSS. Ledger's 4,096-ID
disjoint and equality checks used 0.17 MiB more each.

The tool-heavy control was 13.3% slower in the suite. In a separate
[61-pair follow-up](control.json) with the same executables it took 20.82 → 20.66 ms
and used 6.22 → 6.20 MiB. The slowdown did not repeat. Small Ledger controls
also varied, with median increases of up to 0.42 ms. Treat small differences
on this shared host as inconclusive.

## Method

Each side runs once per case to warm its own cache and verify success, stderr and
output bytes. The runner checks the reported Seq version, row counts, observation
output length and Ledger verdict. It masks version, clock, cache and timing fields
and the checked output length using the [existing helper](../seq-ledger/measure.py).
Both Seq changes run together. The metadata graph has no explicit IDs on messages,
and message search reads the messages relation, which still retains payloads.

Every timed sample starts a fresh process, renders to the null device and checks
for successful exit. The runner alternates which build runs first and rotates the
starting case. Wall time includes startup and teardown. Darwin `wait4` reports
peak resident bytes per process. Other work on the host can affect latency,
especially for short commands. No allocation counts or service throughput were measured.

## Reproduce

From this revision on Apple silicon with Zig 0.17.1 and uv, run the following.
The baseline and new samples stay in the temporary directory.

```sh
work=$(mktemp -d)
mkdir "$work/base"
git archive f374af407b7198e620c278fddc1ea9665ea716c1 | tar -xf - -C "$work/base"
for tree in "$work/base" "$PWD"; do
  (cd "$tree" && zig build build-seq build-ledger -Doptimize=fast \
    -Dtarget=aarch64-macos.15.0 -Dcpu=baseline -j2 --summary all)
done
uv run --no-project --isolated python docs/engineering/cli-optimizations/seq-ledger-lookups/measure.py \
  --base "$work/base" --candidate "$PWD" --rounds 21 --output "$work/results.json"
```

To repeat the follow-up, use 61 rounds and insert this filter immediately
before the runner initializes `samples` in a temporary copy beside the original.

```python
        cases = [case for case in cases if case[0] == "seq-tool-heavy-512"]
```
