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
  The requested-payload control includes the JSON column. The streaming
  lineage cases pass the partition scan fields into parsing. An anti-join
  selects assistant rows from the same traces. The 1,024-output metadata
  case returns 128 rows. The eight-output control returns one row with
  the requested payload.
- **Seq message search.** With a turn ID on each message, looking up the first
  matching turn repeatedly scanned the growing list. The parser now indexes IDs
  as searches reach them, retaining the first position for duplicates. A message
  can look up the same ID twice. On the third short-ID search reaching a turn,
  Seq indexes its short ID. Each search stops at the first match. IDs over
  128 bytes use a direct scan. The index covers at most the first 2³⁰ turns.
  The boundary control puts IDs only on turn boundaries. The mixed case exercises
  synthetic, unknown and duplicate IDs. The tool-heavy control has six calls per turn.
- **Ledger validation.** Two disjoint arrays of 4,096 IDs used to require
  16,777,216 comparisons. Ledger compares directly first,
  discounting the first four probes of each lookup. Once the extra probes total
  eight times the right array length, it tries one index if the right array and
  the remaining left suffix each contain at least 16 items. If the right array
  contains a non-string or allocation fails, comparison continues directly.
  The index hashes strings up to 128 bytes. It compares longer strings only with
  the long right keys, in order, so hashing never reads an entire large value
  to rule out a match by length. All-long right arrays stay on the direct path.
  Equality checks both directions. Reversed arrays make late matches common.
  The 16-by-16,384 control always matches the first element.

## Results

Medians of 21 pairs per case on an Apple M2 Pro running macOS 27.4, using Zig
0.17.1. Savings are 100 × (1 − candidate median / baseline median), calculated
before rounding. A negative value means the candidate used more time or memory.

| Workload | Median time (ms) | Time saved | Median peak RSS (MiB) | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `payload-metadata-8` | 2.88 → 2.74 | 4.7% | 3.62 → 3.23 | 10.8% |
| `payload-requested-8` | 3.50 → 3.52 | -0.5% | 4.48 → 4.45 | 0.7% |
| `payload-metadata-256` | 14.06 → 9.36 | 33.5% | 17.09 → 5.00 | 70.7% |
| `payload-metadata-1024` | 46.66 → 28.22 | 39.5% | 54.55 → 6.45 | 88.2% |
| `lineage-metadata-1024` | 62.14 → 40.10 | 35.5% | 105.33 → 8.70 | 91.7% |
| `lineage-requested-8` | 15.44 → 15.33 | 0.7% | 6.36 → 5.94 | 6.6% |
| `seq-explicit-32` | 2.74 → 2.74 | 0.2% | 3.34 → 3.31 | 0.9% |
| `seq-explicit-512` | 6.03 → 5.17 | 14.2% | 5.17 → 5.16 | 0.3% |
| `seq-explicit-2048` | 28.79 → 13.20 | 54.1% | 11.31 → 12.09 | -6.9% |
| `seq-explicit-8192` | 289.98 → 41.63 | 85.6% | 29.39 → 29.31 | 0.3% |
| `seq-boundary-8192` | 39.84 → 39.37 | 1.2% | 29.36 → 29.28 | 0.3% |
| `seq-mixed-ids` | 2.49 → 2.45 | 1.7% | 2.50 → 2.52 | -0.6% |
| `seq-tool-heavy-512` | 14.14 → 14.23 | -0.7% | 6.17 → 6.22 | -0.8% |
| `disjoint-32` | 2.60 → 2.69 | -3.3% | 2.52 → 2.53 | -0.6% |
| `set-equality-32` | 2.37 → 2.30 | 3.0% | 2.52 → 2.53 | -0.6% |
| `disjoint-512` | 3.38 → 2.44 | 27.9% | 2.66 → 2.72 | -2.4% |
| `set-equality-512` | 3.50 → 2.41 | 31.1% | 2.66 → 2.72 | -2.4% |
| `disjoint-2048` | 19.21 → 2.60 | 86.5% | 2.92 → 3.02 | -3.2% |
| `set-equality-2048` | 19.28 → 2.90 | 84.9% | 2.92 → 3.02 | -3.2% |
| `disjoint-4096` | 69.14 → 3.10 | 95.5% | 3.28 → 3.44 | -4.8% |
| `set-equality-4096` | 69.03 → 3.41 | 95.1% | 3.28 → 3.44 | -4.8% |
| `subset-2048-of-4096` | 27.44 → 2.85 | 89.6% | 3.05 → 3.20 | -5.1% |
| `superset-4096-of-2048` | 27.44 → 2.82 | 89.7% | 3.14 → 3.30 | -5.0% |
| `equal-duplicates` | 2.29 → 2.32 | -1.2% | 2.52 → 2.55 | -1.2% |
| `disjoint-empty` | 2.25 → 2.22 | 1.2% | 2.48 → 2.47 | 0.6% |
| `equal-mixed` | 2.33 → 2.33 | -0.3% | 2.59 → 2.59 | 0.0% |
| `disjoint-mixed` | 2.32 → 2.31 | 0.5% | 2.58 → 2.58 | 0.0% |
| `subset-16-first-of-16384` | 2.63 → 2.63 | -0.1% | 4.03 → 4.03 | 0.0% |

In 11 of 28 cases the median time or peak RSS fell by at least 50%. Across the
21 pairs, `payload-metadata-1024` saved 86.3–89.1% of peak RSS,
`seq-explicit-8192` saved 84.0–86.2% of elapsed time, and
`disjoint-4096` saved 87.7–96.3% of elapsed time. Median peak RSS
changed by +0.78 MiB and -0.08 MiB at 2,048 and 8,192 explicit IDs.
The 4,096-ID Ledger changes were +0.16 MiB for disjointness and +0.16 MiB
for equality.

The tool-heavy control measured 14.14 → 14.23 ms in the suite. A separate
[61-pair follow-up](control.json) with the same binaries measured 14.49 → 14.52 ms
and 6.19 → 6.22 MiB. The shared host was busy during these runs.
Small timing differences are inconclusive.

## Seq sparse lookups and large IDs

The [turn samples](turns.json) compare the base, `fd889063` (`previous`) and
the revised lookup. Savings below use the previous build as the denominator.
One explicit message used to index all preceding turns. Table growth also
repeatedly hashed large IDs unrelated to a query. Repeated queries for long
IDs can still take linear time per search.

| Workload | Base ms | Previous → revised ms | Time saved | Base MiB | Previous → revised MiB | RSS saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `early` | 54.91 | 60.41 → 54.08 | 10.5% | 59.34 | 62.58 → 59.41 | 5.1% |
| `late` | 56.30 | 60.86 → 56.03 | 7.9% | 59.36 | 62.62 → 59.41 | 5.1% |
| `absent` | 55.39 | 60.99 → 55.22 | 9.4% | 59.36 | 62.58 → 59.39 | 5.1% |
| `large-first` | 9.11 | 12.68 → 7.43 | 41.4% | 20.81 | 20.86 → 20.88 | -0.1% |
| `large-last` | 9.03 | 7.60 → 7.28 | 4.2% | 22.14 | 22.19 → 22.19 | 0.0% |

Use a JSONL session with ID `s`, followed by `event_msg` records with no
timestamps. Each `task_started` names a turn `t0`, `t1` and so on. Each
`agent_message` has text `check` in the `message` field and the indicated
`turn_id`. Use 65,536 starts followed by one message naming `t1`, `t65535`
or `unknown` for the early, late and absent cases. For the large-ID cases,
use 1,024 starts, replacing the first or last ID with 8 MiB of `A`. Follow
each short-ID start immediately with a message naming that ID. Finally append
one more message naming `t1`.

Run `seq query --spec '{"dataset":"messages","select":["text","turn_index"],"limit":3}' --path /dev/stdin --format json`
with the file redirected to stdin. Check successful exit and identical stdout
and stderr once per build. Measure 15 rounds with the first build rotating,
using the timing and RSS method below.

## Ledger early exits

The first optimization could allocate a table for one lookup or inspect the
entire left array before rejecting the second item. The [raw samples](skew.json)
compare the base, that first version (`screen`, commit `c4eeed07`) and the
revision here. Savings in this table are relative to that first version.

| Workload | Base ms | First → revised ms | Time saved | Base MiB | First → revised MiB | RSS saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `subset-14` | 20.70 | 30.62 → 20.61 | 32.7% | 51.30 | 68.36 → 51.30 | 25.0% |
| `subset-0` | 20.41 | 29.86 → 20.36 | 31.8% | 51.30 | 68.36 → 51.30 | 25.0% |
| `disjoint-1` | 18.88 | 29.69 → 18.96 | 36.1% | 59.23 | 59.25 → 59.22 | 0.1% |
| `disjoint-12` | 19.00 | 29.14 → 19.15 | 34.3% | 59.25 | 59.25 → 59.25 | 0.0% |

Use the runner's set definitions with 524,288 IDs formatted as `record-%08d`
starting at zero, a 524,288-record limit and 16 MiB input limits. For `subset-i`,
the right array holds all IDs. The left contains 16 copies of the first ID,
with the last ID substituted at zero-based position i. For `disjoint-i`, all IDs
are on the left. Each of 24 rules compares `/include` to `/exclude/j`, where
array j contains ID i followed by 15 absent strings `no-j-0` through `no-j-14`.
Allow 24 diagnostics and 65,536 output bytes. Verify matching normalized output
and stderr on each build, expecting exit 0 for subset and 2 for disjoint.
Run each case 15 times using the same timing and RSS method below, rotating
the first build each round. These cases test a heuristic. A late shift from
deep to cheap searches can still leave the table underused.

## Ledger long strings

Counting comparisons missed the cost of hashing an unrelated large value.
The [raw samples](long.json) use `af3c29b8` for the intermediate build
(`screen`). Savings below are relative to that build. The mixed case checks
that one large value still permits indexing the short keys.

| Workload | Base ms | Intermediate → revised ms | Time saved | Base MiB | Intermediate → revised MiB | RSS saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `long-right` | 8.06 | 15.66 → 8.08 | 48.4% | 10.55 | 10.58 → 10.56 | 0.1% |
| `long-left` | 11.71 | 19.17 → 11.72 | 38.9% | 16.05 | 16.06 → 16.06 | 0.0% |
| `long-tail` | 7.95 | 15.64 → 8.02 | 48.7% | 10.55 | 10.56 → 10.56 | 0.0% |
| `mixed-lengths` | 76.73 | 8.99 → 8.54 | 5.0% | 11.23 | 11.41 → 11.39 | 0.1% |

Use the same three-build rotation and 15 rounds as above. Set both input
limits to 16 MiB, with 16,384 records allowed. Repeat the indicated constraint
24 times in one definition for each of the first three cases. The short
keys are `key00` through `key15`. The large key is 8 MiB of `y`.

- `long-right` checks disjointness of 27 copies of `x` against the first 15
  short keys followed by the large key.
- `long-left` checks disjointness of 27 copies of a 512 KiB string of `x`
  against all 16 short keys.
- `long-tail` checks 32 copies of `key14` as a subset of the same right array
  as `long-right`.
- `mixed-lengths` checks disjointness once, with `left0000` through `left4095`
  against `miss0000` through `miss4094` followed by the large key.

Check output and stderr twice before timing. Require successful validation,
no cache write failures and a cache hit on the second run.

## Method

For the 28 cases and the follow-up, the runner copies both sets of binaries
to private directories and checks the copies against the original SHA-256
hashes before use. It rechecks the originals after timing. Each copy must
report the version in the corresponding checkout before any cases run.
Executable, fixture and version inputs are regular files capped at 64 MiB,
1 MiB and 128 bytes respectively. Both builds use private inputs derived
from the same baseline fixtures. Each side has a separate cache. The runner
checks each observation and validation twice, rejects cache write failures
and requires a hit on the second run. It checks `seq turns` once. The full
suite runs 55 checks per side in addition to the two version checks. These
compare exit status, stderr and normalized output before timing, verifying Seq
observation versions, row counts, output lengths and Ledger verdicts. The
[existing helper](../seq-ledger/measure.py) masks version, clock, cache and
timing fields and the checked length. Both Seq changes run together. The
metadata graph has no explicit IDs on messages. Linear message search retains
message text and skips serialized event payloads.

Before timing, the runner drains both output streams concurrently. It allows
4 KiB per stream for version checks and 8 MiB per stream for workload checks.
A failed command, excess output or a 30-second timeout stops the run.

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
