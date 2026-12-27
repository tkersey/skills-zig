# TigerStyle for skills-zig

## Status

This is the engineering contract for new Zig code and for Zig code materially
changed in this repository.

It adapts, rather than copies, TigerBeetle's
[TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md).
Upstream was reviewed at `ba8d4b347cbb29057fd52243d2909b7a830f9336`
(2026-07-16); that revision corrects an example's `length` to `count`.
Zig 0.17 does not require replacing the CLI-specific policies below.
The shared priority is:

1. Safety.
2. Performance.
3. Developer experience.

The rules below are specialized for bounded command-line tools, local evidence
stores, process orchestration, and deterministic audit artifacts.

## Design before implementation

A change starts with a precise model, not a patch. State these before writing
code:

- The authority boundary: what the component may observe, mutate, or publish.
- The positive space: states and inputs that are expected.
- The negative space: states and inputs that must be rejected.
- Every bound: bytes, rows, retries, processes, output, time, and diagnostics.
- The durable identity: which fields make an artifact or decision immutable.
- The recovery law: what happens after interruption, partial persistence, or
  stale ownership.

Do not defer a known correctness problem to a later cleanup. A missing feature
is acceptable. A knowingly weak invariant is not.

## Safety

### Bound everything

All input, output, iteration, retry, queue, process, and persistence paths must
have explicit limits. Limits are named constants with units or qualifiers last,
for example `output_bytes_max` and `timeout_ms_review`.

Intentional non-terminating loops require a same-line `tiger: event-loop`
comment and a documented reason that the loop is externally controlled.
Ordinary work loops must be structurally bounded.

Production algorithms must not use recursion. Replace recursive traversal with
an explicit stack or queue whose capacity is visible and checked.
Finite type-driven expansion may use explicitly `inline` functions: Zig must
expand these calls and rejects recursive inline calls that cannot be resolved
across specializations. Such expansion has no recursive native call frames.
This does not permit runtime recursion through an ordinary helper.

Source lines are limited to 100 columns. Zig multiline-string data lines are
exempt because wrapping passive JSON or text changes data layout and inflates
fixtures without making executable code clearer.

### Distinguish programmer errors from operating errors

Programmer errors violate an invariant and should be asserted. Operating errors
are expected environmental outcomes and must be returned, classified, or
reported. Never discard an error with `catch {}` or turn an expected operating
error into `unreachable`.

Assertions should cover both sides of important boundaries. Validate an event
before persistence and validate it again after loading. Assert relationships
between compile-time constants where one limit depends on another. Because
shipped CLIs build in `fast` mode where `std.debug.assert` is stripped, use
`libs/core/src/invariant.zig` (`invariant.check`) for critical boundary
invariants that must trap cleanly in release builds instead of becoming UB.

### Keep capabilities explicit

Thread allocators, I/O capabilities, clocks, stores, and process policy through
function boundaries. Do not acquire a convenient global capability when the
caller already owns the correct one. Pass library options explicitly when a
default could change semantics.

An `ArrayList` element pointer is a borrow, not stable ownership. Keep the borrow
short, or reserve capacity before acquiring it. Where the lifetime spans calls
that could invalidate it, use `lockPointers` with a paired `defer unlockPointers`
as a diagnostic check. This is not a synchronization primitive or a substitute
for proving the borrow valid when runtime safety is disabled.

The process-owned `std.process.Init.io` is the default carrier for process
creation. A global single-threaded I/O instance is not a substitute for an
owned process capability.

### Validate positive and negative space

Every parser, state transition, and validator needs tests for:

- A representative valid input.
- Each invalid field type.
- Missing required data.
- Boundary values immediately below, at, and above each limit.
- Valid data becoming invalid through one mutation.
- Stale, duplicated, reordered, or mismatched identity.
- Failure and recovery behavior.

A single happy-path fixture is not sufficient evidence.

### Minimize state and scope

Declare values close to their first use. Avoid aliases to mutable state. Keep
one owner for state transitions and make helpers compute results rather than
mutating unrelated state.

New functions and test blocks are limited to 70 physical lines of their own
scope. Nested function declarations are measured independently and excluded from
the enclosing scope's length. A line containing code from both scopes counts for
both; blank lines count for their containing scope. Push branching
up into the owning function and push iteration down into focused helpers. New
Zig lines are limited to 100 columns.

## Bounded allocation policy

Unlike TigerBeetle's server data plane, these CLIs may allocate after startup.
The permission is narrow:

- Every read and process capture has a byte limit.
- Every collection has a count or byte limit.
- Ownership and deinitialization are adjacent and visually grouped.
- Arenas are preferred for request-lifetime graphs.
- Long-lived stores retain only data required by their contract.

`BufferFirstAllocator` borrows its explicit backing buffer. Keep the buffer,
allocator state, and every resulting allocation within the same valid lifetime;
choose buffer alignment for the contained values. `SafeAllocator.deinit` returns
a leak count. Treat a nonzero count as a failed ownership check where leak
freedom is part of the verifier.

Trace parsing preserves the supported unbounded aggregate JSONL input range.
Its returned turns, occurrences, tools, and warnings may grow with the consumed
source. This is an explicit compatibility exception to a fixed aggregate result
budget, not a claim of constant memory. Record bytes and scratch retention remain
bounded, result ownership remains explicit, and allocation failures are returned.

`usize` is allowed for in-memory slice indexes and standard-library allocator
interfaces. Persisted counts, protocol fields, timestamps, and externally
visible limits use explicitly sized integer types.

## Performance

Before adding a new data path, write a rough budget for network, disk, memory,
and CPU. Include both latency and bandwidth where relevant. Optimize the
slowest frequently used resource first.

Separate control-plane decisions from data-plane scanning. Batch file reads,
store appends, and query projections where batching preserves evidence order.
Do not add caching until identity, invalidation, and memory bounds are explicit.

Performance work must preserve deterministic output and the same validation
surface. A faster path without equivalent proof is a different feature.

## Developer experience

Use descriptive `camelCase` for functions (matching the Zig standard library)
and `snake_case` for files, variables, and constants. Avoid abbreviations unless
the domain uses them as stable public terminology. Put units and qualifiers
last, such as `output_bytes_max` and `timeout_ms_review`. Prefer long
command-line flags in documentation and automation.

Comments explain why a constraint exists and how the code preserves it. They
are complete sentences. Commit messages explain the behavioral change and its
reason; the pull request body does not replace commit history.

Prefer Zig for repository tooling. A new dependency requires a written safety,
performance, maintenance, and supply-chain justification.

Build configuration must declare any files or directories it reads. Resolve
execution arguments and installation destinations at make time. Prefer tracked
dependencies and lazy paths to poisoning the configure cache; never force a
cache hit over untracked observations. A successful cached build must remain
sensitive to changes in its real inputs.

`zig fmt --complexity` can help compare edits, but token and AST counts do not
measure correctness or replace this document's limits.

## Mechanical ratchet

`tools/tiger_style/main.zig` enforces the mechanical subset of this contract:

- 100-column lines (excluding `\\` multiline string data).
- No tabs or trailing whitespace.
- No unresolved `TODO`, `FIXME`, or `HACK` comments.
- No discarded errors (`catch {}`, `catch |_| {}`, `catch |err| { _ = err; }`,
  `catch unreachable`, or multiline equivalents), parsed via the Zig AST.
- No unmarked `while (true)` loops (including multiline spellings), parsed via
  the Zig AST.
- No direct runtime recursion—including calls through `self` or through a
  typed first parameter matching `@This()` or the enclosing container—in fully
  audited files. Functions returning `type`, including optional and error-union
  wrappers, construct compile-time types; their nested runtime methods remain
  independently checked. Explicitly `inline` functions rely on the compiler's
  mandatory expansion check.
- No function or test block longer than 70 lines in fully audited files.
- Optional `--forbid-global-capabilities` (with `--allow-global-path PREFIX`)
  to reject production uses of `std.heap.page_allocator`, `smp_allocator`, and
  `std.Io.Threaded.global_single_threaded`.

Pull request CI runs `audit-commit --head HEAD`, which audits raw Git blobs for
every tracked Zig file in a clean commit (rejecting dirty index/worktree edits,
symlinks, and binary-classified Zig files). `audit-diff` audits added lines and
structurally audits both new and modified Zig files. The separate
repository-mapping check verifies CI and release ownership; it does not audit
source. Mechanical checks cannot prove the absence of indirect or mutual
recursion, or establish ownership and operating-error correctness; those
obligations also require source review and behavioral tests.

```bash
zig test tools/tiger_style/main.zig
zig run tools/tiger_style/main.zig -- audit-commit --head HEAD
zig run tools/tiger_style/main.zig -- audit-files path/to/file.zig
zig run tools/tiger_style/main.zig -- audit-diff --base <base> --head <head>
```

Whole-file structural checks use Zig's parser and reject invalid syntax. They
resolve nested declaration boundaries, multiline calls, quoted identifiers, and
redundant parentheses; added-line diff checks remain lexical. Parsing is not
semantic analysis, so indirect calls and specialization still need source review.

The auditor is intentionally bounded. It caps diff bytes, file bytes, file
count, line count, and diagnostic count. A tool failure is a failed gate, not a
silent pass.

## Review evidence

A reviewable change includes:

- The design and authority boundary.
- Explicit limits and their rationale.
- Positive-space and negative-space tests.
- Error-path and recovery proof.
- A performance sketch when a data path changes.
- The exact commands used for validation.
- Release and compatibility impact.

Review comments should identify the violated invariant or missing proof, not
only propose a local code shape.
