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
  16,777,216 comparisons. Ledger compares directly first,
  discounting the first four probes of each lookup. Once the extra probes total
  eight times the right array length, it tries one index if the right array and
  the remaining left suffix each contain at least 16 items. A mixed right array
  or allocation failure keeps direct comparison. With a string index, membership
  checks stop at the first decisive left item. Equality checks both directions.
  Reversed arrays make late matches common. The 16-by-16,384 control always
  matches the first element.

## Results

Medians of 21 pairs per case on an Apple M2 Pro running macOS 27.4, using Zig
0.17.1. Savings are 100 × (1 − candidate median / baseline median), calculated
before rounding. A negative value means the candidate used more time or memory.

| Workload | Median time (ms) | Time saved | Median peak RSS (MiB) | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `payload-metadata-8` | 3.09 → 2.94 | 5.0% | 3.64 → 3.22 | 11.6% |
| `payload-requested-8` | 3.82 → 3.76 | 1.5% | 4.47 → 4.45 | 0.3% |
| `payload-metadata-256` | 14.21 → 9.60 | 32.4% | 17.14 → 4.95 | 71.1% |
| `payload-metadata-1024` | 48.01 → 28.82 | 40.0% | 54.58 → 6.47 | 88.1% |
| `seq-explicit-32` | 3.12 → 3.16 | -1.3% | 3.33 → 3.30 | 0.9% |
| `seq-explicit-512` | 6.18 → 5.33 | 13.7% | 5.17 → 5.11 | 1.2% |
| `seq-explicit-2048` | 29.11 → 13.44 | 53.8% | 11.30 → 12.14 | -7.5% |
| `seq-explicit-8192` | 291.25 → 42.02 | 85.6% | 29.44 → 29.48 | -0.2% |
| `seq-boundary-8192` | 40.96 → 40.94 | 0.1% | 29.34 → 29.30 | 0.2% |
| `seq-mixed-ids` | 2.62 → 2.51 | 4.1% | 2.50 → 2.50 | 0.0% |
| `seq-tool-heavy-512` | 14.42 → 14.53 | -0.8% | 6.19 → 6.14 | 0.8% |
| `disjoint-32` | 2.79 → 2.58 | 7.7% | 2.50 → 2.52 | -0.6% |
| `set-equality-32` | 2.38 → 2.38 | -0.3% | 2.50 → 2.52 | -0.6% |
| `disjoint-512` | 3.43 → 2.40 | 29.9% | 2.66 → 2.72 | -2.4% |
| `set-equality-512` | 3.48 → 2.50 | 27.9% | 2.66 → 2.72 | -2.4% |
| `disjoint-2048` | 19.51 → 2.85 | 85.4% | 2.92 → 3.02 | -3.2% |
| `set-equality-2048` | 19.78 → 3.00 | 84.8% | 2.92 → 3.02 | -3.2% |
| `disjoint-4096` | 70.32 → 3.20 | 95.4% | 3.28 → 3.44 | -4.8% |
| `set-equality-4096` | 70.21 → 3.59 | 94.9% | 3.28 → 3.44 | -4.8% |
| `subset-2048-of-4096` | 28.21 → 3.07 | 89.1% | 3.05 → 3.20 | -5.1% |
| `superset-4096-of-2048` | 28.04 → 3.02 | 89.2% | 3.14 → 3.30 | -5.0% |
| `equal-duplicates` | 2.60 → 2.59 | 0.4% | 2.52 → 2.55 | -1.2% |
| `disjoint-empty` | 2.34 → 2.34 | 0.2% | 2.48 → 2.47 | 0.6% |
| `equal-mixed` | 2.45 → 2.41 | 1.8% | 2.59 → 2.61 | -0.6% |
| `disjoint-mixed` | 2.41 → 2.41 | 0.2% | 2.58 → 2.59 | -0.6% |
| `subset-16-first-of-16384` | 2.76 → 2.73 | 1.1% | 4.03 → 4.03 | 0.0% |

Ten workload medians cleared 50% on time or peak RSS. Across the 21 pairs,
`payload-metadata-1024` saved 86.8–89.0% of peak RSS, `seq-explicit-8192` saved
83.6–86.6% of elapsed time, and `disjoint-4096` saved 82.6–96.0% of elapsed time.
Median peak RSS increased by 0.84 MiB for 2,048 explicit IDs and 0.05 MiB for
8,192 IDs. Both 4,096-ID Ledger checks used 0.16 MiB more.

The tool-heavy control was 0.8% slower in the suite. A separate
[61-pair follow-up](control.json) with the same binaries measured 14.61 → 14.60 ms
and 6.19 → 6.14 MiB. Short commands varied on this shared host.

## Ledger early exits

The first optimization could allocate a table for one lookup or inspect the
entire left array before rejecting the second item. The [raw samples](skew.json)
compare the base, that first version (`screen`, commit `c4eeed07`) and the
revision here. Savings in this table are relative to that first version.

| Workload | Base ms | First → revised ms | Time saved | Base MiB | First → revised MiB | RSS saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `subset-14` | 18.85 | 28.07 → 18.99 | 32.3% | 51.30 | 68.36 → 51.30 | 25.0% |
| `subset-0` | 19.03 | 27.44 → 18.82 | 31.4% | 51.30 | 68.36 → 51.30 | 25.0% |
| `disjoint-1` | 17.67 | 27.32 → 17.74 | 35.1% | 59.23 | 59.25 → 59.20 | 0.1% |
| `disjoint-12` | 17.80 | 26.83 → 17.89 | 33.3% | 59.23 | 59.25 → 59.23 | 0.0% |

Use the runner's set definitions with 524,288 IDs formatted as `record-%08d`
starting at zero, a 524,288-record limit and 16 MiB input limits. For `subset-i`,
the right array holds all IDs. The left contains 16 copies of the first ID,
with the last ID substituted at zero-based position i. For `disjoint-i`, all IDs
are on the left. Each of 24 rules compares `/include` to `/exclude/j`, where
array j contains ID i followed by 15 absent strings `no-j-1` through `no-j-15`.
Allow 24 diagnostics and 65,536 output bytes. Verify matching normalized output
and stderr on each build, expecting exit 0 for subset and 2 for disjoint.
Run each case 15 times using the same timing and RSS method below, rotating
the first build each round. These cases test a heuristic. A late shift from
deep to cheap searches can still leave the table underused.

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
