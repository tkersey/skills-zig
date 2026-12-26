# Seq trace queries and Ledger event exports

[Runner](measure.py) · [Raw samples and SHA-256 hashes](results.json)

The baseline is `62937308409d69e7bec2633fd474aa06ec31b7dc` (Seq 1.10.7 and
Ledger 1.12.5). The candidate is the source alongside this report (Seq 1.10.8
and Ledger 1.12.6). Both use Zig 0.17.1 on the same Apple M2 Pro running
macOS 27.4. The baseline binaries matched the installed versions byte for byte.

Both suites cut elapsed time and peak RSS by at least 50% in all 11 paired
rounds. The four 512-turn queries and all ten exports of 65,536 or more rows
also cleared both thresholds individually by median.

## What changed

- Seq used to build tool rows and decode large escaped results even for a
  query that only reads messages. It now tracks distinct call IDs for turn
  counts only when needed and frees them before returning the trace. Late updates
  to retained calls and worker relationships still take the full path. If
  a result could belong to one of them, the scanner hands it off before
  reading its body. The strict scanner handles plain text, escaped runs
  and UTF-8 separately. The digest worker keeps its running state local
  until it finishes. Token rows
  use the original occurrence ordinal even when earlier rows are omitted.
- Ledger used to retain each selected row separately, order the rows, and
  copy them again for output. When replay order is already the final order,
  it grows one private array with the selected results while validating the
  full log. The source size no longer sets the initial allocation. Sorted,
  ranked and single-result projections keep their selection rules.
- JSON output borrows the finished array. Text only decodes string projections.
  JSONL and both table formats reuse row storage. Tables look up only the
  keys present in each row and leave missing cells blank. A wider schema,
  mixed shapes or a parsing error invokes the original whole-payload renderer
  before any bytes reach stdout.

## Method

Each round runs every case once per binary, in pairs. The first binary
alternates by round and the starting case rotates. Each measurement starts
before process creation and ends after exit. It includes reading and parsing,
validation, serialization and writing to the null device. Each process starts
fresh with a warm filesystem and its own build's warmed definition cache.
The two suites ran separately with `--only seq` and `--only ledger`. The
raw file combines the two reports by case and preserves each round as
recorded. Unrelated builds and tests were running during measurement.

The runner checks complete output bytes on both builds before timing. It
masks only cache hits, compile and execution times, the Seq version and
observation clock, and the resulting serialized size, which it checks
independently. This preserves row order, field order, numeric spelling,
revisions and all other statistics. Timed runs require a successful exit.

In each round, the suite time is the sum of its process times and the peak is
the largest single process RSS reported by Darwin `wait4`. The tables compare
medians over 11 rounds. Reduction is `100 × (1 − candidate / baseline)`.
Negative values mean an increase. The raw series are in round order in
nanoseconds and bytes. Each suite includes its small cases and controls.
This mix measures local batch work. It does not estimate a population of
users, cold disk latency or time blocked on a downstream reader. Brackets
show the minimum and maximum over the 11 rounds.

| Case | Time in ms, before → after | Time saved | Peak RSS in MiB, before → after | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `seq-suite` | 173.89 [164.24–179.30] → 78.29 [75.66–84.19] | 55.0% | 41.47 [40.20–42.77] → 6.83 [6.70–7.69] | 83.5% |
| `ledger-suite` | 2763.30 [2725.25–3145.61] → 971.04 [952.73–1231.86] | 64.9% | 198.38 [197.09–200.78] → 78.50 [76.70–80.06] | 60.4% |

## Seq

Each synthetic Codex session has 32 or 512 turns with six calls per turn,
escaped multi-line tool output, and user and assistant messages. The JSONL
files are 1.53 and 24.98 MiB. The four commands are `turns`,
`tool-lifecycle --limit 20`, a session brief and a message search for `unit`.

| Case | Time in ms, before → after | Time saved | Peak RSS in MiB, before → after | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `turns-32` | 4.95 → 3.58 | 27.7% | 4.69 → 2.80 | 40.3% |
| `tools-32` | 4.79 → 3.59 | 25.1% | 5.42 → 3.56 | 34.3% |
| `brief-32` | 6.20 → 5.21 | 16.0% | 6.25 → 4.41 | 29.5% |
| `messages-32` | 6.17 → 4.90 | 20.6% | 6.64 → 4.45 | 32.9% |
| `turns-512` | 33.18 → 12.85 | 61.3% | 32.47 → 3.86 | 88.1% |
| `tools-512` | 38.79 → 13.72 | 64.6% | 38.55 → 5.19 | 86.5% |
| `brief-512` | 37.53 → 16.81 | 55.2% | 35.22 → 6.06 | 82.8% |
| `messages-512` | 40.94 → 16.67 | 59.3% | 41.47 → 6.83 | 83.5% |

## Ledger

Each log uses a bound copy of the event fixture. The 16,384-row log repeats
a short event. The 65,536 and 131,072-row logs vary the event values and use
roughly 512 and 128 bytes of text per row, respectively. The export cases
select both fields of every record under a 160,000-row limit and a 64 MiB
output limit. The controls run `doctor`, return the first 100 rows (`all`),
or select the last value (`latest`).

| Case | Time in ms, before → after | Time saved | Peak RSS in MiB, before → after | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `doctor-16384` | 7.48 → 7.50 | -0.3% | 5.50 → 5.44 | 1.1% |
| `all-16384` | 7.36 → 7.31 | 0.6% | 5.64 → 5.61 | 0.6% |
| `latest-16384` | 7.34 → 7.19 | 2.1% | 5.44 → 5.41 | 0.6% |
| `export-json-16384` | 22.18 → 8.79 | 60.4% | 9.70 → 6.30 | 35.1% |
| `export-text-16384` | 24.87 → 9.17 | 63.1% | 14.77 → 6.23 | 57.8% |
| `export-jsonl-16384` | 26.43 → 10.87 | 58.9% | 15.34 → 6.22 | 59.5% |
| `export-table-16384` | 26.44 → 10.62 | 59.8% | 14.06 → 6.20 | 55.9% |
| `export-markdown-16384` | 26.58 → 10.95 | 58.8% | 14.41 → 6.30 | 56.3% |
| `doctor-65536` | 35.32 → 35.78 | -1.3% | 6.56 → 6.45 | 1.7% |
| `all-65536` | 37.37 → 36.60 | 2.0% | 6.77 → 6.62 | 2.1% |
| `latest-65536` | 59.53 → 59.41 | 0.2% | 40.28 → 40.28 | 0.0% |
| `export-json-65536` | 127.80 → 48.76 | 61.8% | 145.08 → 43.05 | 70.3% |
| `export-text-65536` | 190.75 → 48.82 | 74.4% | 160.72 → 42.97 | 73.3% |
| `export-jsonl-65536` | 203.62 → 64.26 | 68.4% | 197.09 → 77.44 | 60.7% |
| `export-table-65536` | 256.72 → 63.31 | 75.3% | 197.16 → 76.64 | 61.1% |
| `export-markdown-65536` | 257.55 → 63.51 | 75.3% | 195.89 → 77.09 | 60.6% |
| `doctor-131072` | 37.87 → 38.93 | -2.8% | 6.14 → 6.03 | 1.8% |
| `all-131072` | 40.65 → 40.32 | 0.8% | 6.33 → 6.28 | 0.7% |
| `latest-131072` | 74.32 → 73.47 | 1.1% | 27.61 → 27.66 | -0.2% |
| `export-json-131072` | 203.15 → 54.91 | 73.0% | 105.70 → 28.08 | 73.4% |
| `export-text-131072` | 248.47 → 55.69 | 77.6% | 141.83 → 28.06 | 80.2% |
| `export-jsonl-131072` | 263.69 → 73.38 | 72.2% | 163.81 → 48.16 | 70.6% |
| `export-table-131072` | 289.79 → 75.51 | 73.9% | 160.89 → 46.27 | 71.2% |
| `export-markdown-131072` | 291.42 → 75.10 | 74.2% | 161.30 → 46.14 | 71.4% |

## Where the gains stop

At 32 turns Seq saved 16.0–27.7% in elapsed time and 29.5–40.3% in peak RSS.
It still reads each record. Turn counts require distinct IDs during parsing.
The first 100 Ledger rows still require validating the entire log.
The smallest JSON export saved 35.1% in peak RSS. The largest control
increases were 2.8% for `doctor-131072` in elapsed time and 0.2% for
`latest-131072` in peak RSS.

Wall time varies with background load. Heterogeneous tables can require
a second pass. The results cover synthetic logs and tool-heavy sessions
from Codex. Other transcript formats, arbitrary queries and writes may
behave differently.

## Reproduce

Use separate checkouts for the baseline and candidate. In each checkout run

```sh
zig build build-seq build-ledger -Doptimize=fast -Dtarget=aarch64-macos.15.0 -Dcpu=baseline -j2
```

Set `BASE_BIN` to the baseline's `zig-out/bin` directory and `SEQ_DEFINITIONS`
to the [Seq definitions directory](https://github.com/tkersey/dotfiles/tree/d33113ff698dd519dc30a9f045507a50398bd89a/agents/skills/seq/definitions/seq)
containing `session-brief.json` and `message-search.json`. From the candidate
root on macOS, run with Python 3.10 or newer (measured with 3.14.7).

```sh
for cli in seq ledger; do
  uv run --no-project --isolated python docs/engineering/cli-optimizations/seq-ledger/measure.py \
    "$BASE_BIN" zig-out/bin "$SEQ_DEFINITIONS" "/tmp/$cli-results.json" --only "$cli" --rounds 11
done
```

The runner creates disposable traces, definitions, bound stores and caches.
It limits each subprocess to 30 seconds. Omit `--only` to run both suites
in a single invocation.
