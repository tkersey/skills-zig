# Building only what a comparison uses

The harness groups selected products by their canonical source checkout. It
runs one product build per checkout with `build-ledger`, `build-seq` or both.
Each row records its own product step. The reader also accepts historical
`install` records. A deep case builds its driver once per checkout and driver
kind from a fresh extraction of the verified source archive.

`zig build test-perf-hub` records the requested build steps and checks a
Ledger-only run, a mixed checkout, separate checkouts, changes of source,
failed driver builds and capsule readback. Selecting a different case never
reuses a previous timing sample.

## Work removed since `ade706c1`

The following counts come from macOS arm64 with Zig 0.17.1. They measure
build steps, cache misses and allocator requests. They do not predict latency.

| Workload and metric | Before | After | Reduction |
| --- | ---: | ---: | ---: |
| Full fast install, build steps | 39 | 16 | 58.97% |
| Ledger-only staging, build steps per checkout | 39 | 7 | 82.05% |
| Ledger-only staging, executables installed per checkout | 4 | 1 | 75% |
| Relation fixture, cold misses across 13 distinct names | 13 | 2 | 84.62% |
| Join 256 text blocks, allocations | 269 | 1 | 99.63% |
| Join 256 text blocks, requested bytes | 19,986 | 768 | 96.16% |
| Parse the full Pi fixture, allocations | 312 | 239 | 23.40% |
| Parse the full Pi fixture, requested bytes | 54,768 | 49,244 | 10.09% |

**Builds.** Compare `zig build -Doptimize=fast --summary all` with the
same command plus `build-ledger` in separate clean exports. The full build
now uses Zig's bundled C translator and leaves zlinter to `zig build lint`.
Selecting only Ledger takes the remaining 16 steps down to 7. These savings
overlap. The two commands produced byte-identical Ledger binaries within
each revision. The revised builds also passed with `--system` pointing at
an empty package directory.

**Ledger.** Start with an empty cache and load the six operations and seven
projections in `relation-definition.json` under a fixed root, runtime version
and admission mode. The first name of each kind compiles its complete plan.
The [cache test](../../../apps/ledger/src/v1/compiled_plan.zig) checks every
name, matching encodings, and rejection of unknown and malformed names.
In `ledger-transact`, setup calls `bind-existing`, which can now warm the
plan for the measured `append`. For paired CLI results the semantic digest
treats a top-level `compile_stats.cache_hit` boolean as false. The raw digest
retains the original output. Cache write failures, closure counts and any
same-named fields in application data still participate in comparison.

**Seq.** In a Debug test of [trace_core](../../../libs/trace_core/src/root.zig),
use a fresh `std.testing.FailingAllocator` with `.resize_fail_index = 0` to
force relocation. Read `alloc_index` and `allocated_bytes` after each operation.
For `messageTextAlloc`, parse the JSON separately and supply 256 text blocks
containing `abc`. Counting first and copying second trades another walk over
borrowed blocks for a single allocation. For `parseSessionTraceBytes`, use
`pi_test_trace`, path `pi.jsonl`, offset 0 and `.include_raw = true`. The parser
also transfers the prompt and tool output directly to their owners. Byte
counts are cumulative under forced relocation. Peak memory and throughput
were not measured.

## Earlier driver-only comparison

The following measurements compare the original harness with `ade706c1`,
which still ran the full install for each product build. They predate the
product selection and dependency changes in this PR.

`perf_hub compare --target ledger-validate` runs the two Ledger executables directly.
The old harness also built the Seq replay driver for each source root. The new
harness waits for a deep case to request its driver.

### Measured work

One run per harness on an Apple M2 Pro, macOS 27.4, Zig 0.17.1, fast mode.
Both runs compared the same Ledger 1.12.7 and 1.12.8 executables.

| Whole comparison | Before | After | Reduction |
| --- | ---: | ---: | ---: |
| Isolated product builds | 2 | 2 | 0% |
| Additional driver builds | 2 | 0 | 100% |
| Total isolated builds | 4 | 2 | 50% |
| Dependency requests to the local mirror | 12 | 6 | 50% |
| Wall time | 606.32 s | 282.36 s | 53.43% |
| User + system CPU time | 1065.89 s | 517.72 s | 51.43% |
| Latency and RSS samples per side | 800 each | 800 each | 0% |

The build count follows from the selected case. The times are single observations
on a shared host with concurrent compilation. They include setup, measurement and
capsule writing. Harness throughput, allocations and memory were not measured.

### What the measurements say

Each invocation produced a separate `performance-capsule/v1` with one row and no
driver evidence. Both retained the same product, compiler, configuration, workload
and semantic output identities. Timing samples and raw output hashes differed.
Eight follow-up calls to the two binaries varied only in `compile_stats.compile_ns`,
which the existing semantic check normalizes.

| Harness | Ledger 1.12.7 p95 | Ledger 1.12.8 p95 | Ledger verdict |
| --- | ---: | ---: | --- |
| Before | 11.545 ms | 12.485 ms | FAIL |
| After | 3.130 ms | 3.253 ms | PASS |

The original run exceeded the 5% p95 limit. The second run was within it.
Both harnesses rejected the first capsule and accepted the second on readback.
The different verdicts illustrate why the Ledger measurements must run afresh.
Neither run establishes a general change in Ledger latency.

### Reproduction

1. Build each harness with `zig build -Doptimize=fast`, starting at
   `145a84b79952225f850c3a3f011d4def3cd7f6d5` and then using `ade706c1`.
2. In separate clean checkouts of `2bd8a678` and `145a84b7`, run
   `zig build build-ledger -Doptimize=fast`. Set `PERF_LEDGER_BASE_BINARY` and
   `PERF_LEDGER_BINARY` to the respective absolute `zig-out/bin/ledger` paths,
   `PERF_EXPECT_BASE_SHA` and `PERF_EXPECT_CANDIDATE_SHA` to the full checkout
   revisions, and `PERF_ZIG_BINARY` to the absolute Zig path.
3. For each harness, use a fresh directory containing the same `apps/` fixtures
   from `145a84b7`. Run `/usr/bin/time -p "$hub" compare --target ledger-validate`.
   Inspect the saved capsule even when the command returns a regression.
   Count distinct direct `zig build` child processes by cache path. Sampling
   every two seconds showed `cache, driver-cache` per root before and only
   `cache` per root after. `zig build test-perf-hub` independently checks
   build requests with a recording fixture.

The timed runs used disposable copies with loopback package URLs because Codeberg
was unavailable. Original package trees matched their Zig pins. Redirecting the
nested Aro URL changed the translate-c package hash in those copies. The two
harnesses used the same modified checkouts and produced byte-identical Ledger
binaries for each revision. Each build had fresh private caches.

A deep case now extracts a fresh copy of the verified source archive for each
required driver. A single deep case still costs two builds per root plus that
extra extraction. Selecting both drivers costs three builds per root, down
from four. Only the direct case was timed.
