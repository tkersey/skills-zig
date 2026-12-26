# Seq trace queries and Ledger event exports

[Runner](measure.py) · [Raw samples and SHA-256 hashes](results.json)

The baseline is `62937308409d69e7bec2633fd474aa06ec31b7dc` (Seq 1.10.7 and
Ledger 1.12.5). The candidate is the source alongside this report (Seq 1.10.8
and Ledger 1.12.6). Both use Zig 0.17.1 on the same Apple M2 Pro running
macOS 27.4. The baseline binaries matched the installed versions byte for byte.

Both suites cut elapsed time and peak RSS by at least 50% in each of the
11 paired rounds reported below. The four 512-turn queries and all ten exports
of 65,536 or more rows also cleared both thresholds individually by median.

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
  JSONL and both table formats validate the array one row at a time before
  allocating output. JSONL and mixed tables then render in a second pass.
  For object tables, a pass between validation and rendering collects each
  distinct key once and sorts the keys. A row fills only the cells for its
  own keys. Missing cells stay blank. Ambiguous parse errors and unsupported
  nesting still go through the standard parser.

## Method

Each round runs every case once per binary, in pairs. The first binary
alternates by round and the starting case rotates. Each measurement starts
before process creation and ends after exit. It includes reading and parsing,
validation, serialization and writing to the null device. Each process starts
fresh with a warm filesystem and its own build's warmed definition cache.
The two suites ran separately with `--only seq` and `--only ledger`. The
raw file combines the two reports by case and preserves each round as
recorded. The Seq binary and inputs were unchanged by the final Ledger
edits, so the Seq measurements are unchanged. Seq ran alongside other
work. The Ledger measurements below started after local builds and tests
finished.

A separate 11-round Ledger run during builds used the same binaries and
inputs. Median elapsed time fell 57.3% and peak RSS fell 60.7%. Ten rounds
cleared both targets. The sixth saved 48.8% in elapsed time. These results
do not establish a guaranteed minimum under load.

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
| `ledger-suite` | 2741.11 [2628.83–3554.10] → 1038.75 [985.18–1594.40] | 62.1% | 198.11 [196.67–199.78] → 77.59 [76.47–79.80] | 60.8% |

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
| `doctor-16384` | 7.00 → 7.02 | -0.4% | 5.39 → 5.39 | 0.0% |
| `all-16384` | 7.13 → 6.60 | 7.4% | 5.55 → 5.44 | 2.0% |
| `latest-16384` | 6.59 → 6.76 | -2.6% | 5.33 → 5.28 | 0.9% |
| `export-json-16384` | 21.24 → 8.28 | 61.0% | 9.77 → 6.14 | 37.1% |
| `export-text-16384` | 24.18 → 8.31 | 65.6% | 14.94 → 6.16 | 58.8% |
| `export-jsonl-16384` | 26.11 → 10.71 | 59.0% | 14.95 → 6.14 | 58.9% |
| `export-table-16384` | 25.62 → 11.79 | 54.0% | 14.56 → 6.31 | 56.7% |
| `export-markdown-16384` | 25.50 → 11.89 | 53.4% | 14.03 → 6.12 | 56.3% |
| `doctor-65536` | 34.86 → 34.53 | 1.0% | 6.38 → 6.34 | 0.5% |
| `all-65536` | 35.49 → 34.94 | 1.6% | 6.53 → 6.45 | 1.2% |
| `latest-65536` | 57.00 → 57.46 | -0.8% | 39.95 → 39.95 | 0.0% |
| `export-json-65536` | 124.15 → 48.00 | 61.3% | 145.05 → 42.72 | 70.5% |
| `export-text-65536` | 187.05 → 47.52 | 74.6% | 161.33 → 42.88 | 73.4% |
| `export-jsonl-65536` | 198.00 → 66.28 | 66.5% | 197.42 → 77.41 | 60.8% |
| `export-table-65536` | 252.71 → 72.89 | 71.2% | 195.70 → 75.70 | 61.3% |
| `export-markdown-65536` | 252.23 → 73.40 | 70.9% | 196.12 → 76.34 | 61.1% |
| `doctor-131072` | 37.76 → 38.91 | -3.1% | 5.88 → 6.12 | -4.3% |
| `all-131072` | 40.65 → 39.05 | 3.9% | 6.06 → 5.97 | 1.5% |
| `latest-131072` | 72.26 → 73.06 | -1.1% | 27.50 → 27.73 | -0.9% |
| `export-json-131072` | 196.42 → 54.14 | 72.4% | 105.66 → 28.12 | 73.4% |
| `export-text-131072` | 245.70 → 53.03 | 78.4% | 141.05 → 28.08 | 80.1% |
| `export-jsonl-131072` | 257.86 → 79.33 | 69.2% | 163.25 → 48.77 | 70.1% |
| `export-table-131072` | 281.74 → 91.56 | 67.5% | 160.30 → 45.30 | 71.7% |
| `export-markdown-131072` | 285.02 → 90.34 | 68.3% | 161.14 → 46.45 | 71.2% |

## Where the gains stop

At 32 turns Seq saved 16.0–27.7% in elapsed time and 29.5–40.3% in peak RSS.
It still reads each record. Turn counts require distinct IDs during parsing.
The first 100 Ledger rows still require validating the entire log.
The smallest JSON export saved 37.1% in peak RSS. The largest control
increases were 3.1% for `doctor-131072` in elapsed time and 4.3% for
`doctor-131072` in peak RSS.

Wall time varies with background load. The extra passes trade parsing time
for bounded row storage and avoid building a table that a later row would
invalidate. The results cover synthetic logs and tool-heavy sessions from
Codex. Other transcript formats, arbitrary queries and writes may behave
differently.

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
