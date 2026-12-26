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
  to retained calls and worker relationships still take the full path. The
  strict scanner handles plain text, escaped runs and UTF-8 separately. The
  digest worker keeps its running state local until it finishes. Token rows
  use the original occurrence ordinal even when earlier rows are omitted.
- Ledger used to retain each selected row separately, order the rows, and
  copy them again for output. When replay order is already the final order,
  it now builds one private array while validating the full log. Sorted,
  ranked and single-result projections keep their selection rules.
- JSON output borrows the finished array. Text only decodes string projections.
  JSONL and both table formats reuse row storage. A wider table schema,
  mixed shapes or a parsing error invokes the original whole-payload renderer
  before any bytes reach stdout.

## Method

Each round runs every case once per binary, in pairs. The first binary
alternates by round and the starting case rotates. Each measurement starts
before process creation and ends after exit. It includes reading and parsing,
validation, serialization and writing to the null device. Each process starts
fresh with a warm filesystem and its own build's warmed definition cache.
The Seq suite was rerun separately after correcting token ordinals, string
scanning and ID lifetimes. The Ledger binaries and inputs are unchanged.
No build or test jobs for this change ran during the reported measurements.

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
| `seq-suite` | 161.70 [151.98–200.70] → 76.94 [70.04–97.36] | 52.4% | 40.38 [39.39–41.81] → 7.17 [6.52–7.59] | 82.2% |
| `ledger-suite` | 2634.18 [2609.41–2697.68] → 914.67 [904.91–934.87] | 65.3% | 196.92 [196.05–198.89] → 74.31 [74.19–74.56] | 62.3% |

## Seq

Each synthetic Codex session has 32 or 512 turns with six calls per turn,
escaped multi-line tool output, and user and assistant messages. The JSONL
files are 1.53 and 24.98 MiB. The four commands are `turns`,
`tool-lifecycle --limit 20`, a session brief and a message search for `unit`.

| Case | Time in ms, before → after | Time saved | Peak RSS in MiB, before → after | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `turns-32` | 4.92 → 3.45 | 29.8% | 4.69 → 2.73 | 41.7% |
| `tools-32` | 4.71 → 3.67 | 22.1% | 5.44 → 3.42 | 37.1% |
| `brief-32` | 5.99 → 4.89 | 18.5% | 6.27 → 4.33 | 30.9% |
| `messages-32` | 5.82 → 4.71 | 19.0% | 6.70 → 4.41 | 34.3% |
| `turns-512` | 30.45 → 12.14 | 60.2% | 32.62 → 3.91 | 88.0% |
| `tools-512` | 34.63 → 13.24 | 61.8% | 38.69 → 5.17 | 86.6% |
| `brief-512` | 35.48 → 16.72 | 52.9% | 34.88 → 6.23 | 82.1% |
| `messages-512` | 37.58 → 16.09 | 57.2% | 40.38 → 7.17 | 82.2% |

## Ledger

Each log uses a bound copy of the event fixture. The 16,384-row log repeats
a short event. The 65,536 and 131,072-row logs vary the event values and use
roughly 512 and 128 bytes of text per row, respectively. The export cases
select both fields of every record under a 160,000-row limit and a 64 MiB
output limit. The controls run `doctor`, return the first 100 rows (`all`),
or select the last value (`latest`).

| Case | Time in ms, before → after | Time saved | Peak RSS in MiB, before → after | RSS saved |
| --- | ---: | ---: | ---: | ---: |
| `doctor-16384` | 6.71 → 6.56 | 2.3% | 5.41 → 5.28 | 2.3% |
| `all-16384` | 6.58 → 6.32 | 3.9% | 5.48 → 5.36 | 2.3% |
| `latest-16384` | 6.31 → 6.11 | 3.3% | 5.25 → 5.12 | 2.4% |
| `export-json-16384` | 20.54 → 7.63 | 62.9% | 9.41 → 5.75 | 38.9% |
| `export-text-16384` | 23.56 → 7.72 | 67.2% | 14.70 → 5.69 | 61.3% |
| `export-jsonl-16384` | 24.98 → 9.34 | 62.6% | 14.25 → 5.70 | 60.0% |
| `export-table-16384` | 24.68 → 9.59 | 61.2% | 13.83 → 5.73 | 58.5% |
| `export-markdown-16384` | 24.47 → 9.61 | 60.7% | 15.34 → 5.73 | 62.6% |
| `doctor-65536` | 33.06 → 33.39 | -1.0% | 6.23 → 6.05 | 3.0% |
| `all-65536` | 34.65 → 34.07 | 1.7% | 6.42 → 6.30 | 1.9% |
| `latest-65536` | 54.74 → 54.78 | -0.1% | 39.89 → 39.89 | 0.0% |
| `export-json-65536` | 120.99 → 45.94 | 62.0% | 144.92 → 40.41 | 72.1% |
| `export-text-65536` | 181.98 → 46.11 | 74.7% | 160.23 → 40.45 | 74.8% |
| `export-jsonl-65536` | 194.52 → 60.96 | 68.7% | 196.62 → 74.31 | 62.2% |
| `export-table-65536` | 247.10 → 61.33 | 75.2% | 195.58 → 73.14 | 62.6% |
| `export-markdown-65536` | 247.25 → 60.99 | 75.3% | 195.95 → 73.48 | 62.5% |
| `doctor-131072` | 35.30 → 35.77 | -1.3% | 5.75 → 5.70 | 0.8% |
| `all-131072` | 37.37 → 36.45 | 2.5% | 5.95 → 5.86 | 1.6% |
| `latest-131072` | 66.69 → 66.84 | -0.2% | 27.38 → 27.45 | -0.3% |
| `export-json-131072` | 190.00 → 50.61 | 73.4% | 105.47 → 25.61 | 75.7% |
| `export-text-131072` | 236.80 → 51.17 | 78.4% | 140.72 → 25.58 | 81.8% |
| `export-jsonl-131072` | 251.65 → 68.98 | 72.6% | 162.59 → 44.98 | 72.3% |
| `export-table-131072` | 278.13 → 71.19 | 74.4% | 160.45 → 42.62 | 73.4% |
| `export-markdown-131072` | 279.80 → 71.63 | 74.4% | 161.53 → 43.41 | 73.1% |

## Where the gains stop

Background load affects wall time. An earlier run of the same Seq binaries
saved 54.4% in time and 83.3% in peak RSS. Under heavier load the medians
were 51.5% and 83.2%, with four of 11 pairs below 50% time savings. The
table reports the subsequent run started after CPU usage subsided.

At 32 turns Seq saved 18.5–29.8% in elapsed time and 30.9–41.7% in peak RSS.
It still reads each record. Turn counts require distinct IDs during parsing.
The smallest Ledger JSON export saved 38.9% in peak RSS. The first 100 rows
still require validating the entire log. The largest slowdowns were 1.3%
for `doctor` and 0.2% for `latest`, with overlapping observed ranges. The
largest RSS increase was 0.3% for `latest`.

Ledger can reserve more capacity than needed for narrow projections of wide
records, up to the smaller of the store and output limits for its initial
hint. Heterogeneous tables can require a second pass. These results cover
synthetic logs and tool-heavy Codex sessions. They do not predict gains for
other transcript formats, arbitrary queries or writes.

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
uv run --no-project --isolated python docs/engineering/cli-optimizations/seq-ledger/measure.py \
  "$BASE_BIN" zig-out/bin "$SEQ_DEFINITIONS" /tmp/seq-ledger-results.json --rounds 11
```

The runner creates disposable traces, definitions, bound stores and caches.
It limits each subprocess to 30 seconds. Use `--only seq` or `--only ledger`
to inspect one suite separately.
