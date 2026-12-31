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
| `payload-metadata-8` | 8.45 → 9.46 | -12.0% | 3.64 → 3.23 | 11.2% |
| `payload-requested-8` | 10.14 → 8.28 | 18.3% | 4.47 → 4.45 | 0.3% |
| `payload-metadata-256` | 30.10 → 20.40 | 32.2% | 17.19 → 5.11 | 70.3% |
| `payload-metadata-1024` | 71.33 → 56.53 | 20.7% | 54.69 → 6.58 | 88.0% |
| `seq-explicit-32` | 7.46 → 7.42 | 0.6% | 3.33 → 3.33 | 0.0% |
| `seq-explicit-512` | 12.01 → 11.98 | 0.3% | 5.17 → 5.23 | -1.2% |
| `seq-explicit-2048` | 39.30 → 20.72 | 47.3% | 11.34 → 11.39 | -0.4% |
| `seq-explicit-8192` | 365.87 → 59.27 | 83.8% | 29.95 → 29.59 | 1.2% |
| `seq-boundary-8192` | 52.82 → 56.34 | -6.7% | 29.41 → 28.97 | 1.5% |
| `seq-mixed-ids` | 6.08 → 6.55 | -7.7% | 2.50 → 2.52 | -0.6% |
| `seq-tool-heavy-512` | 41.92 → 39.54 | 5.7% | 6.22 → 6.17 | 0.8% |
| `disjoint-32` | 7.93 → 6.24 | 21.2% | 2.52 → 2.53 | -0.6% |
| `set-equality-32` | 7.89 → 7.72 | 2.2% | 2.52 → 2.53 | -0.6% |
| `disjoint-512` | 9.52 → 8.48 | 10.8% | 2.66 → 2.72 | -2.4% |
| `set-equality-512` | 10.12 → 7.37 | 27.2% | 2.66 → 2.72 | -2.4% |
| `disjoint-2048` | 28.07 → 8.47 | 69.8% | 2.92 → 3.02 | -3.2% |
| `set-equality-2048` | 27.06 → 8.95 | 66.9% | 2.92 → 3.02 | -3.2% |
| `disjoint-4096` | 91.82 → 11.28 | 87.7% | 3.28 → 3.45 | -5.2% |
| `set-equality-4096` | 92.91 → 9.52 | 89.7% | 3.28 → 3.44 | -4.8% |
| `subset-2048-of-4096` | 36.27 → 8.07 | 77.8% | 3.05 → 3.20 | -5.1% |
| `superset-4096-of-2048` | 35.56 → 8.75 | 75.4% | 3.14 → 3.30 | -5.0% |
| `equal-duplicates` | 7.01 → 8.66 | -23.7% | 2.52 → 2.55 | -1.2% |
| `disjoint-empty` | 6.84 → 8.27 | -20.9% | 2.48 → 2.47 | 0.6% |
| `equal-mixed` | 9.67 → 8.18 | 15.5% | 2.59 → 2.59 | 0.0% |
| `disjoint-mixed` | 6.71 → 7.01 | -4.5% | 2.58 → 2.58 | 0.0% |
| `subset-16-first-of-16384` | 8.54 → 7.89 | 7.6% | 4.03 → 4.03 | 0.0% |

In 9 of 26 cases the median time or peak RSS fell by at least 50%. Across the
21 pairs, `payload-metadata-1024` saved 86.2–88.8% of peak RSS,
`seq-explicit-8192` saved 74.6–87.7% of elapsed time, and
`disjoint-4096` saved 69.8–95.2% of elapsed time. Median peak RSS
changed by +0.05 MiB and -0.36 MiB at 2,048 and 8,192 explicit IDs.
The 4,096-ID Ledger changes were +0.17 MiB for disjointness and +0.16 MiB
for equality.

The tool-heavy control measured 41.92 → 39.54 ms in the suite. A separate
[61-pair follow-up](control.json) with the same binaries measured 34.76 → 35.37 ms
and 6.16 → 6.05 MiB. The run reported here followed the local test suites.
An earlier run during compilation also had nine cases above 50%. The shared
host remained busy in both runs. The tool-heavy and other short controls
varied enough that their timing differences are inconclusive.

## Seq sparse lookups and large IDs

The [turn samples](turns.json) compare the base, `fd889063` (`previous`) and
the revised lookup. Savings below use the previous build as the denominator.
One explicit message used to index all preceding turns. Table growth also
repeatedly hashed large IDs unrelated to a query. Repeated queries for long
IDs can still take linear time per search.

| Workload | Base ms | Previous → revised ms | Time saved | Base MiB | Previous → revised MiB | RSS saved |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `early` | 57.43 | 64.21 → 58.05 | 9.6% | 59.38 | 62.66 → 59.39 | 5.2% |
| `late` | 59.55 | 63.34 → 58.63 | 7.4% | 59.38 | 63.03 → 59.39 | 5.8% |
| `absent` | 59.93 | 65.99 → 58.50 | 11.3% | 59.39 | 64.16 → 59.41 | 7.4% |
| `large-first` | 11.76 | 15.45 → 10.78 | 30.2% | 20.84 | 21.08 → 20.91 | 0.8% |
| `large-last` | 11.86 | 10.26 → 10.05 | 2.0% | 22.16 | 22.22 → 22.22 | 0.0% |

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

For the 26 cases and the follow-up, the runner copies both sets of binaries
to private directories and checks the copies against the original SHA-256
hashes before use. It rechecks the originals after timing. Each copy must
report the version in the corresponding checkout before any cases run.
Executable, fixture and version inputs are regular files capped at 64 MiB,
1 MiB and 128 bytes respectively. Both builds use private inputs derived
from the same baseline fixtures. Each side has a separate cache. The runner
checks each observation and validation twice, rejects cache write failures
and requires a hit on the second run. It checks `seq turns` once. The full
suite runs 51 checks per side in addition to the two version checks. These
compare exit status, stderr and normalized output before timing, verifying Seq
observation versions, row counts, output lengths and Ledger verdicts. The
[existing helper](../seq-ledger/measure.py) masks version, clock, cache and
timing fields and the checked length. Both Seq changes run together. The
metadata graph has no explicit IDs on messages. Linear message search retains
message text and skips serialized event payloads.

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
