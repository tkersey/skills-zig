# Building only the drivers a comparison uses

`perf_hub compare --target ledger-validate` runs the two Ledger executables directly.
The old harness also built the Seq replay driver for each source root. The new
harness waits for a deep case to request its driver.

## Measured work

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

## What the measurements say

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

## Reproduction

1. Build each harness with `zig build -Doptimize=fast`, starting at
   `145a84b79952225f850c3a3f011d4def3cd7f6d5` and then using this change.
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
binaries for each revision. Each build had fresh private caches. The repository
pins are unchanged.

A deep case now extracts a fresh copy of the verified source archive for each
required driver. A single deep case still costs two builds per root plus that
extra extraction. Selecting both drivers costs three builds per root, down
from four. Only the direct case was timed.
