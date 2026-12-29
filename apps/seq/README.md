# Seq

Seq compiles passive observation definitions into bounded native plans and
reconstructs facts from agent execution and session evidence.

```text
facts + provenance + corpus scope + limitations + uncertainty
```

Seq does not validate durable artifacts or grant action, repair, review,
publication, or closure authority.

## Install

```bash
brew tap tkersey/tap
brew install seq
```

## Build and test

```bash
zig build -Doptimize=fast
zig build test -Doptimize=fast
```

The binary is written to `zig-out/bin/seq`.

## Observe

Definitions use `seq-observation-definition/v1` and require
`seq-observation-abi/v1`.

```bash
seq definition check \
  --definition <observation.json> \
  --format json

seq observe \
  --definition <observation.json> \
  --since 2026-07-01T00:00:00Z \
  --param needle=review \
  --projection rows \
  --format json
```

Native `--path` and `--session-id` select physical sources. An observation
definition owns its semantic scope: a lineage definition can read ancestors
and include descendants of that selection. `--repo` then filters each session in
that scope, so a scoped streaming `--path` keeps descendants inside the repository
even when the selected file's own session lies outside it. Definitions may also declare
immutable external inputs:

```bash
seq observe \
  --definition <observation.json> \
  --input facts=<facts.json> \
  --projection summary \
  --format json
```

JSON observations use `seq-observation-result/v2`. Check `result_schemas` in
`seq capabilities` for this contract; the observation definition ABI remains
`seq-observation-abi/v1`. Results bind the definition closure digest, selected
corpus, declared parameters, projection, data, statistics, and limitations.
`authority_granted` is always `false`.

The envelope also includes `seq_version` and a `selection` receipt with absolute
`path`, `root`, `archive_root`, and `repo`, the selected `session_id`, and resolved UTC epoch
`since_ms`/`until_ms` bounds. This includes the absolute window resolved from
`--last`. `root` records the discovery root, including an environment/default
root; `archive_root` records the additional default Codex archive discovery
root and is null for an explicit root. `root_explicit` distinguishes default
discovery from an explicit root selector. For harness discovery, `sources`
lists the resolved harnesses in canonical order. `source_roots` maps them to
their roots, and `antigravity_brain_roots` lists the individual brains.
`all_sources` distinguishes `--source all` from an explicit list. The selection
also binds `roots_only` and `exclude_current`. With current-session exclusion,
`exclusion_digest` binds the current session IDs and absolute Pi session path
without printing those environment values. An external-only observation has
no physical selection. Selection paths and the
session ID must be valid UTF-8; otherwise the observation fails with
`ObservationSelectionNotUtf8` before any corpus scan. For a lineage `--path`
that could select either an Antigravity family or the default Codex corpus,
Seq validates both candidate roots first. If the Codex root is invalid, Seq
may probe only the selected file's bounded discovery prefix. An Antigravity
signature or an empty canonical file permits family discovery. Otherwise
the invalid root stops the observation before any family or corpus scan.
`selection_digest` hashes
these resolved values with a versioned, length-framed encoding. Equivalent
`.`/`..` paths and time-zone spellings have the same selection identity; a
different window does not reuse the identity merely because it visited the same
files. Definition-owned exclusions remain declared parameters and are bound by
`parameters_digest`.

`context.as_of_ms` is the single observation instant used by every trace parser
to assess freshness. `ongoing_threshold_secs` records the policy, and
`source_metadata_digest` binds, once per session and in source-path order, the path
and exact nanosecond mtime of each trace session whose state the observation
evaluated: every admitted session with the mtime it was parsed at and, for
streaming lineage, every other discovered session passing the repository, root
and current-session filters with the
mtime it was discovered at, because its session relation includes them. Files skipped by selection cannot affect the
result and are not bound. Keep this context alongside corpus
identity: identical session content can have different current liveness. The
metadata digest distinguishes those inputs; it does not store a replayable
filesystem snapshot or prove that a multi-file read was atomic. Trace corpus
digests bind paths and framed source lines; external input digests bind their
supplied bytes. A `source_event_id` is a path/line/ordinal locator and must travel
with its corpus identity.

`corpus.parser_warning_count` reports parser warnings. The independent
`corpus.semantic_contamination` field is `"not_assessed"`: syntactically clean
audit prompts, quoted reports, and injected instructions can still contaminate a
semantic analysis. The owning definition or analyst must assess that question.
The former `contaminated` boolean is absent from v2.

`bounds.max_input_bytes` applies to aggregate decoded JSONL admitted for parsing.
Every strategy decides selection from a session's discovery prefix
before charging the file against that bound. A file whose prefix places it outside
the selectors cannot exhaust it. Codex and Pi identity comes from
the first line. If a canonical Antigravity path reaches the detection limit
without a JSON object, discovery checks for an object or EOF within the
per-file byte limit. That check distinguishes an unresolved prefix from an
empty transcript and never supplies late session fields. Every parser takes a session's identity
and lineage fields from its adapter's prefix. A `session_meta` or Pi session header on a later
line establishes none (a Codex `session_meta` there adds a warning), so that file is a
session without an identity on every strategy. A prefix that omits a selected field,
such as a legacy first line without `cwd` or a timestamp, cannot exclude its file,
which is then read and charged against `bounds.max_input_bytes`. Linear and
single-source strategies then drop that session when its parsed `cwd` or time fails
the selectors. Its bytes still count toward the input limit, but it casts no
adapter vote. For non-Antigravity adapters, lineage and multi-scan graph scopes keep
it. Antigravity root transcripts carry no prefix `cwd`, so under `--repo` every
strategy probes `cwd`-less Antigravity transcripts under the per-file
`bounds.max_input_bytes` cap to resolve in-transcript `cwd`, excludes unmatched or
`cwd`-less roots (reporting `antigravity_root_cwd_unavailable`), and charges those
rejected probes to `discovery_bytes_read` rather than `corpus_bytes_read`.
Plain-only streaming lineage execution reserves discovered file sizes before
prefetch; compressed disk sizes are never substituted for decoded reservations.
The unreserved remainder of the bound is spare: a session that grows after
discovery may read into it, and results are admitted in order only while the
admitted decoded bytes plus the still-unconsumed reservations fit the bound. In a
corpus with compressed files, each file is admitted in order against the decoded
budget that is neither admitted nor reserved by a later file. Files may be parsed
ahead of admission; a result that does not fit its exact budget is discarded and
that file is read again under it, so results, errors, and counters match a
sequential run. Growth beyond the spare fails with `ObservationInputByteBoundExceeded`; a failed read
never yields a partial success. Each discovery read (a session identity or
selection prefix) uses the parser's line limit of at most
256 MiB of decoded bytes per file, not counting its newline. Discovery has no separate fixed
total: it is bounded by that per-file limit and the native
candidate limit of 1,000,000 session files. `stats.files_opened` counts source
file opens, including discovery reopens; `discovery_files_opened` and
`discovery_bytes_read` identify that additional work. `corpus_bytes_read` and
`discovery_bytes_read` count decoded source bytes, and `bytes_read` is their sum.
These are not compressed disk-I/O measurements.
`physical_passes` counts relation execution passes, so one pass does not imply
that lineage discovery performed no additional I/O. `bounds.max_output_bytes`
covers the entire rendered result, including the v2 envelope and its absolute
selection paths; definitions with tight output bounds may need more headroom than
under v1.

Shared graph inputs remain intact until all their consuming stages have run.
Filtering, folding, and membership joins may reuse storage only for an exclusively
owned final consumer. Numeric equality and ordering are exact for integers and
for integers compared with floats, including values above `2^53`, so `distinct`,
sorting, and joins do not depend on row order. Signed zeros compare and hash
equal. Every strategy shares one value order. Ordering predicates and comparisons
hold only between non-null values of one kind (numbers, text, or booleans), so
null, NaN, and mixed kinds never satisfy them, and NaN never equals a value.
Sorting places nulls first or last as declared in either direction. Ascending order
puts NaN after every number and kinds as text, numbers, then booleans; descending
order reverses both.
Sessions without an
identity, such as an empty rollout, do not participate in lineage joins and cannot be
linked by reachability. A lineage join or reachability checks its whole graph input
before walking it: a parent cycle fails with `ObservationGraphCycle` and a node deeper
than `bounds.max_graph_depth` parent links fails with `ObservationGraphDepthExceeded`,
on every strategy; a node exactly at the bound is admitted.

Every join a projection reaches is checked against its inputs before a strategy is
chosen, and every strategy runs that one checked form. A key, flag, output, or lineage
field that names no field of its input, an unknown key in a join's `on`, key, lineage,
or output-field object, an output `source` other than 0 or 1, a semi or anti join that
projects its right input, a flag on a non-boolean field, an unknown `kind` or key `op`,
a non-boolean `nulls_equal`, `nulls_equal: true` on an ordering key, a join without an
equality key, and a lineage join without exactly three inputs fail before any corpus is
read. Ordering keys never match a null.

A lineage definition streams (`partition-lineage-stream`) only when all of these hold:

- its projection reaches exactly one lineage join, an anti join whose left and right
  inputs are the same stage, whose projection takes only fields of that input, whose
  keys are all equality keys that pair a field of that input with itself, and whose
  lineage relates rows and nodes by `session_id` and walks `parent_session_id`;
- its local stages stay within one session: an `ordered_fold` is keyed by
  `session_id` and its `order_by` starts with `session_id`, a `union`'s
  `order_by` starts with `session_id`, `distinct` and joins are keyed by
  `session_id`, and a stage that outputs `session_id` copies it from
  `session_id`, a join from its left input;
- its lineage graph input reaches the sessions scan through filters, projections,
  aliases, sorts, and input-preserving derives that do not define `session_id` or
  `parent_session_id`, without limiting, ranking, or deduplicating sessions, and
  without filtering or deriving on the token count, which exists only after
  parsing;
- its projection reads no other scan, and the sessions scan declares only fields
  discovery seeds (identity, lineage, path, and token count fields).

An expression reads or copies a field only through a `field` reference, as both
expression evaluators resolve it; a string that names a field is a literal. The token
count is the sessions scan's field, not a column that a derive defines under the same
name.

Streaming reduces each session after every session its rows can inherit from: its
ancestors in the lineage join's checked graph input, and the session that its topmost
ancestor there names as parent, which a filter on the graph input may leave out. It
fails with `ObservationStreamingPartitionOutOfOrder` rather than reduce a session
before one of those. It hands the stages after the lineage join its rows and sessions in
source-path order, as the materialized graph reads them, so row order,
order-dependent stages, and the corpus digest agree across strategies. When the rows
reaching the lineage join come from a local `ordered_fold`, or a local `union` whose
`order_by` starts with `session_id`, through stages that keep their order, they follow
that stage's first sort key instead, session by session, as the materialized stage
sorts them. Rows of session files
without an identity form their own partitions, so a session-keyed local `distinct`
or join keeps them apart where the materialized graph groups their null `session_id`
values, and such a fold or union sorts each file's rows alone and keeps those files in
source-path order where the materialized stage sorts all of their rows together.

Any other lineage definition runs on the materialized-graph strategy over the whole
root; with `--path` or `--session-id` it fails with
`ObservationStreamingLineageShapeUnsupported`, because only the streaming strategy
reads the selection's lineage closure. That closure follows control and history
parents through every discovered session and never fails on its own: cycles and
depth fail only through the lineage graph check, as unscoped runs do. A scoped
streaming run supplies the lineage join with parsed rows from that closure.
Downstream stages operating only on the lineage join's output, including top-k
and aggregates, therefore answer over those rows. The discovery-seeded `sessions`
scan still contains every discovered session passing `--repo`; downstream stages
that also consume that scan can include sessions outside the closure, so their
joins, aggregates, or rankings need not be closure-only.
A streaming lineage `--session-id` that matches no discovered session passing
`--repo` fails with `SessionNotFound`, as other strategies do. Streaming lineage
indexes every discovered session, so a session id that appears twice under the root
fails it with `DuplicateObservationLineageNode`.
A `limit` or `top-k` count
bound from a parameter must lie between 1 and `bounds.max_rows`, as a literal count
must; other values fail with `InvalidObservationLimit` on every strategy. Every
strategy checks that the parameters its filters and limits use are bound before it
reads the corpus; an unbound optional parameter fails with
`MissingObservationParameter`. Graph projections that pass through
`limit` or `top_k` report the definition-bounded limitation, as linear projections
do.

Single-source graph definitions apply `--path`, `--session-id`, `--since`, and
`--until` to their corpus on every strategy, as linear definitions do; multi-scan,
lineage, and reachability graphs read the whole root and expose those selectors to
expressions.
Single-source graphs with a native `top-k` prefix stream physical selection,
filters, and row-local derivations through the native runner. Only the retained
top-k rows enter the remaining graph. `seq explain` reports this as
`bounded-native-prefix`. Adding excerpt derivations to a search therefore keeps
its path/session/time selection and avoids retaining the entire matching corpus.
A `sessions` scan never lowers to this prefix: the native runner summarizes
sessions, while graph definitions read them with the full parser, so a graph over
`sessions` runs on the materialized graph whether it ranks with `top-k` or `sort`.
The native row, retained-byte, input-byte, output, and fold-state limits still apply
(each `limit` in the prefix counts against `bounds.max_fold_states`), and each
row's derived strings share a buffer of `bounds.max_output_bytes`; a row that exceeds
it fails with `ObservationExpressionByteBoundExceeded`. The materialized graph applies
no per-row derivation bound. OpenCode prompt history and the structured relations
reach graph definitions only through this prefix; other graph strategies fail with
`GraphObservationOpenCodeUnsupported` or `StructuredRelationRequiresIndex`.

## Codex source coverage and forks

Default discovery reads both `${CODEX_HOME:-$HOME/.codex}/sessions` and
`archived_sessions`. Explicit roots stay confined to the requested directory.
Both `.jsonl` and `.jsonl.zst` rollouts are discovered; capabilities advertise
`source_encodings`. Time selectors prune canonical partitions and archived rollouts
alike, with a two-day margin: a rollout whose filename start date follows `--until`
is skipped, and one that starts before `--since` is skipped only when its
modification time also precedes the window. Use time selectors over the complete
intended corpus;
calendar directories reflect session starts and can omit resumed sessions or
needed ancestors. An empty result describes the admitted corpus, not all work
that may have occurred outside it.

Zstd decoding stays in process and verifies frame checksums. Concatenated and
skippable frames are supported. The decoder accepts an 8 MiB maximum window;
larger windows and external dictionaries fail explicitly. Each compressed
source also has an encoded-byte cap of twice its decoded allowance plus 1 MiB,
with saturating arithmetic and one sentinel byte for overrun detection. This
bounds streams that produce little or no decoded output. Native file parsing
has a 64 GiB decoded limit; observation definitions supply their own limits.
Corrupt, truncated, or unsupported compressed input cannot produce successful
empty sessions. A Claude Code record inside a Codex rollout, or a Codex record
inside a Claude Code transcript, fails with `UnsupportedSessionFormat`.

`sessions.parent_session_id` follows history ownership: `forked_from_id`, with
legacy fallback to the control parent. `control_parent_session_id` records the
worker-control relationship independently. Different values are legitimate.
`subagent_history_start_ordinal` separates an inherited prefix from the worker's
own records when the source supplies record ordinals. Matching ancestor metadata
inside that prefix preserves primary session identity without a conflict warning;
unrelated or out-of-boundary metadata still warns. For Codex `history_mode:
"paginated"` no-copy continuation forks that omit `subagent_history_start_ordinal`,
`subagent_history_start_ordinal` resolves from the validated
`history_base.end_ordinal_exclusive` / `forked_from_ordinal_exclusive` boundary
when `history_base.thread_id` matches `forked_from_id`, both end ordinals agree,
and line 1's rollout ordinal is at or above that boundary; any conflicting later
`session_meta` or subsequent record with a missing ordinal or ordinal below that
boundary emits a warning and fails closed.

Context that Codex injects as a user message never opens a turn or becomes a
prompt excerpt. It is recognized only by its exact opening marker, such as
`<environment_context>` or `<permissions instructions>`; a prompt that merely
begins with similar XML, such as `<permissionsPolicy>`, stays a user prompt. A
user message without text, such as an image-only message, still opens a turn
with an empty `user_message`. A Codex `event_msg` `task_complete` carrying a
non-null `error` payload (such as `{"message": "...", "codex_error_info":
"cyber_policy"}`) marks the turn `status = "error"` with `status_reason =
"task_complete_error"` and populates `turns.error` (prefixing `codex_error_info`
when present).

`token_events.persisted_ordinal` preserves the source's nullable rollout ordinal;
`source_ordinal` remains the parsed occurrence index. Token rows also expose the
authoritative session's history parent and history-start boundary so passive
definitions can distinguish record provenance from ownership of a token
increment. A child record can repeat inherited counters after its history
boundary; the boundary alone does not prove new consumption.
`sessions.token_usage_observation_count` counts records asserting a total or
last-usage tuple before replay removal. Observed zero and replayed assertions
remain evidence; neutral records do not establish a usage baseline. Unsupported
adapters expose this field as null, and so does a session that a streaming lineage
run scoped by `--path` or `--session-id` leaves unparsed outside the selection's
lineage closure.

Codex CLI 0.166 and later writes a `token_usage_record` for each model response,
including compaction requests that `token_count` totals omit. Each record yields
one per-request `token_events` row under the Claude Code request contract below:
`usage_model = "per-request"`, `usage_finality = "final"`, base and `last_*`
counters equal, null `total_*` counters, and `cache_creation_input_tokens` from
`cache_write_input_tokens`. `request_key` is `<thread_id>:<response_id>`, null
when either is missing. `request_record` is `here` when the record's `thread_id`
is the rollout's primary session, `elsewhere` when it names another thread (a
copied record), `unplaced` when the rollout has no session identity, and null
without a `thread_id`; the record's `session_id` names the root conversation and
is not authorship. Input includes cached and cache-write tokens; a record is
`usable` when input, output and total are present with total = input + output,
cached + cache-write <= input and reasoning <= output, `invalid` when a counter is
malformed or those relations fail, and `missing` without a core counter or a
`usage` object (then `has_last_usage` is false). A record's `turn_index` is the
turn its `turn_id` names, else the current turn, else null; records never create
a turn or move the current one. After the whole rollout is read, in a rollout
with records, a `token_count` that asserts no usage counter is kept. One with the
same total and last usage as an earlier `token_count` re-reports it: it takes
that first report's decision and consumes no record, whatever lies between
them. Otherwise a compaction marker (zero last usage with a positive last total)
is dropped, and a `token_count` whose last usage equals the usage of a usable
record that no other snapshot has matched (one record per snapshot, before or
after it) is dropped. Every other `token_count` row stays cumulative, so usage no
record covers, such as responses before records began or an older writer
continuing the rollout, is kept, and a rollout without records yields the same
rows as before. Turn and session token fields still come from every
`token_count`.

Worker edges preserve recorded control parents, successful spawn results, and
started-worker events. Declarations and failed spawns do not establish workers.
Copied prefix events do not spawn new children. When a result provides only a
task path, `agent_path` is present and `worker_session_id` remains null; no UUID
is invented. `spawned_worker_count` counts distinct observed successful links,
not attempted calls or a claim that every worker's transcript was available.
On a declared fork, records that establish a worker without a usable replay boundary or
record ordinal remain unattributed and emit a warning; declarations and failed spawns
establish no worker and emit none. Primary metadata control
links remain available independently of those creation records.
`session_edges` keeps one row per evidence source: a link recorded by both the
parent's spawn evidence and the child's control metadata yields two rows, the
parent's with `parent_path` and the child's with `worker_path`. For links whose
parent and worker session IDs are both known, a definition that needs one row per
link, such as a reachability over `session_edges`, can first apply a `distinct`
keyed by `parent_session_id` and `worker_session_id`. This retains one representative
row rather than merging its provenance fields. Preserve unresolved links separately:
task-path-only workers have null `worker_session_id` values, so that key can collapse
different workers of the same parent.
Native `sessions` rows and linear definitions parse with the same rules as graph
strategies for session identity, lineage, model, service tier, working directory,
worker links, and token-usage observation counts, so those fields agree across
strategies. Their fast path skips a line only when its root and payload types
show that none of those fields depends on it.

Strict native row commands stage their bounded output before writing it.
Parser warnings remain failures, with source path, count, and a representative
warning in `seq-command-error/v1`; an error never follows partially emitted
rows. `session-detail` exposes the trace and its warnings for investigation.
Observations retain parser-warning counts separately from semantic contamination.

The generic `text-prefix` and `text-suffix` expressions return bounded UTF-8
prefixes and suffixes:
`{"op":"text-prefix","args":[text, byte_limit]}` and
`{"op":"text-suffix","args":[text, byte_limit]}`. Both require a nonnegative
integer byte limit, preserve null text, reject text that is invalid UTF-8
anywhere (including bytes outside the requested bound), and never split a
codepoint. Compare the excerpt with its input to detect truncation. Capabilities
list `text-prefix`, `text-suffix`, and `text-len` in `expression_operators`
for `derive` version 4 and `ordered-fold` version 3.
`{"op":"text-len","args":[{"field":"text"}]}` returns the byte length of a
string or encoded JSON value as an integer. Null yields null. Other input
types produce `ObservationExpressionTypeMismatch`.
Bounded excerpts are not automatic redaction or semantic contamination
classification.

## Cross-harness discovery, incremental indexing, and worktrees

`--source` accepts `codex`, `claude-code`, `antigravity`, `pi`, `all`, or
repeatable distinct source names (for example `--source codex --source claude-code`)
on `sessions`, `turns`, `session-detail`, `tool-lifecycle`, `find-session`,
`index`, and `observe`. `--source all` scans every available default harness root
and skips absent roots; explicit source lists fail if a named root is missing.
Physical rows expose `source_adapter` on `sessions`, `turns`, `messages`, and
`tool_lifecycle` and `tool_results`. An explicit multi-source observation that
encounters distinct adapters reports `"seq-multi-source/v1"` in `corpus.adapter`.
Single-source and explicit `--root` observations preserve strict
`MixedPhysicalSourceAdapters` checks.

`sessions`, `find-session`, and `observe` accept `--roots-only` (excluding
external workers and any child or forked session with a non-null
`parent_session_id` or `control_parent_session_id`) and `--exclude-current` (excluding any
session matching `CODEX_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`,
`ANTIGRAVITY_CONVERSATION_ID`, `PI_SESSION_ID`, or `PI_SESSION_FILE`).
`--exclude-current` also applies to `turns` and `tool-lifecycle`.
An observation drops an excluded session before reading its body. A
`PI_SESSION_FILE` match and a canonical `rollout-*-<uuid>.jsonl` name carrying
a current ID are never opened and add nothing to `corpus_bytes_read`; any
other current-ID match is rejected at summary preselection and counted as
discovery bytes.
`find-session` accepts `--repo <dir>` alongside `--prompt` or `--session-id`.
`--prompt` searches the first and last prompt excerpts and each turn's user
message. Only turns whose `origin` is `system` or `peer` are skipped; turns
with no recorded origin, or with a `user`, `human`, or `sdk` origin, are
searched. Without `--path`, `sessions` and `find-session` populate the session
index cache described below whenever a cache directory resolves.

`--source all` and explicit source lists apply the same per-source window as a
single-source command before parent admission is judged: a Claude worker whose
parent transcript falls outside `--since` reports the same `lineage_conflict`
either way.

`--repo <dir>` resolves Git worktree families and normalized `origin` remote URLs
in pure Zig (reading `.git` files, `commondir`, `worktrees/*/gitdir`, and
`config` directly without spawning `git`), so sessions recorded in sibling
worktrees or same-origin checkouts match `--repo` without breaking non-Git
prefix matching. Passing `--repo <subdir>` inside a checkout selects the
enclosing Git worktree family. When a session lacks a recorded remote, Seq
checks the checkout containing its working directory or any workspace path.
Explicit URL ports remain part of the normalized origin; URL credentials
(`https://user:token@host/...`) never do. A local or relative `origin` path
resolves against its own checkout and compares by canonical filesystem path, so
equal relative strings in unrelated checkouts do not match; a session whose
recorded remote is such a path is matched through its checkout instead.
A `file:///path` or `file://localhost/path` origin is such a local path (without
percent-decoding), so a bare `repo.git` and its non-bare sibling `repo` stay
distinct. A checkout also matches when its canonical path lies in the requested
family or it shares the family's Git common directory, which covers
`--separate-git-dir` layouts and symlinked aliases of a worktree.
`config` values follow Git's quoting, backslash escapes, and inline `#`/`;`
comments, and the origin section may be spelled `[remote "origin"]` or
`[remote.origin]`. Git metadata is read only from bounded regular files: FIFOs,
symlinks, and oversized files count as absent.

`sessions` exposes `first_user_prompt`, `last_user_prompt`,
`workspace_paths_json`, and `artifact_paths_json` (Antigravity
`brain/<uuid>/*.md` regular files). `last_user_prompt` is the last prompt in
file order, which on a branched transcript need not lie on the active branch.
Recorded paths keep significant leading and trailing whitespace; only empty
paths are dropped. Both `tool_lifecycle` and `tool_results` expose
`file_op` (`read`, `edit`, `write`, `delete`) and `touched_paths_json` across
Codex (`apply_patch`, `patch_apply_*`, file tools), Claude Code
(`Read`/`Edit`/`MultiEdit`/`Write`/`NotebookEdit`), Antigravity
(`read_file`/`edit_file`/`write_file`, `view_file`, `write_to_file`,
`replace_file_content`, `multi_replace_file_content`), and Pi (`read`/`edit`/`write`).

The appended nullable boolean `turns.is_active_branch` marks membership in the
active Claude chain or the chain ending at Pi's latest entry. The non-null
boolean `sessions.has_non_linear_branches` flags divergent Claude turns or
leaves and Pi entries outside the active chain. Codex, Antigravity, and
OpenCode report active turns and no divergence. Existing physical columns
retain their positions, including for queries that select every field.

`seq index [build|refresh|status]` maintains a verified per-source session summary
cache under `${SEQ_CACHE_DIR:-$XDG_CACHE_HOME/seq}/index` (`0o700`/`0o600`,
SHA-256 envelope, no symlinks). The directory resolves exactly like the
definition cache: a leading `~` or `~/` expands to `HOME`, and symlinks in the
existing ancestors are canonicalized before the no-symlink check. An entry
records the `(file_size, mtime_ns)` of the file handle that was parsed. Every
cache hit verifies that exact pair, relevant sidecar/annotation/conversation-dir
mtimes, and Antigravity summary-DB row digests; files with warnings,
limitations, or currently open turns
bypass the cache. So does a canonical Antigravity transcript that names no
parent and does not open with user input, because its root status rests on
finding no sibling `subagents/<child>.json` sidecar, which no recorded mtime can
revalidate. Claude and Antigravity workers recheck live parent admission
and lineage on each read. A file that bypasses the cache is not stored: `build`
and `refresh` count it in `parsed` but not in `indexed`, and storing an
unchanged entry does not rewrite the cache. An Antigravity annotation is trusted
only while `annotations` is a real directory, not a symlink. Every command stores
the summary parse, so `sessions` output is identical whichever command warmed the
cache. `find-session` additionally marks an entry once a full parse of that exact
file reported no warnings, and skips a cached non-matching session only when the
entry carries that mark; a transcript whose full parse warns keeps failing with
`PhysicalSourceWarningsPresent` however the cache was warmed.
Single-source and `--source all` commands share the same
per-source index buckets. Build and refresh require a cache directory and
report parse failures in `failed_files`. A cache write that fails for an
expected filesystem reason (permissions, read-only or full storage, a symlinked
or contended cache path) leaves the command's result intact; cancellation and
any other failure are reported.

`union` (capability version 1) concatenates two to sixteen relations into one,
keeping every row: it never removes duplicates. Its inputs must carry the same
field names with the same types; the output keeps the first input's field order
and is nullable wherever any input is. Without `order_by`, rows follow input order
and each input's own row order. With `order_by`, which takes the same keys as
`ordered-fold`, rows are sorted by those keys, and equal rows keep input order and
then each input's row order. Routing rows by `filter` into separate branches and
merging them with `union` lets each branch handle only the rows it is written for.
A union inside a streamed lineage prefix must sort by `session_id` first, as a local
`ordered_fold` does, and then sets the streamed row order as such a fold does (see the
streaming strategy above): sessions with an identity get the same rows in the same
order under both strategies, while identity-less session files are sorted per file
when streaming and together when materialized.

## Native surface

```text
seq definition check
seq definition describe
seq observe
seq explain
seq sessions
seq turns
seq session-detail
seq tool-lifecycle
seq session-graph
seq tail
seq find-session
seq datasets
seq dataset-schema
seq query
seq index
seq capabilities
seq version
```

Native commands expose only physical session structure or general optimized
execution paths. Higher-level questions belong in passive definitions beside
their semantic owner.

## Source boundary

Seq reads Codex rollout/session sources, upstream Pi session JSONL, Claude Code
transcripts, Antigravity transcripts, supported OpenCode execution sources, and
caller-supplied immutable relations. It does
not scan memory roots, Ledger stores, artifact directories, or arbitrary durable
stores implicitly.

Select OpenCode prompt history explicitly with
`--path ~/.local/state/opencode/prompt-history.jsonl`. Its prompts, parts, and
tool lifecycle appear through the same physical relations used by passive
observations; no source-specific command is restored.

### Nested tool outputs

Codex `tool_results` and `tool_lifecycle` expose an optional
`output_parts_json` field. Text-block arrays are retained in source order;
`output_text` joins their text with newlines. Each part includes its source-event
identity, source line, timestamp, and `payload_pointer` into
`source_events.payload_json`. Repeated outputs for one call retain their earlier
parts, including observations made before an asynchronous completion. Non-text
blocks and unsupported forms remain available in the original source event.

The appended non-null boolean `has_failed_output_part` on `tool_lifecycle` and
`tool_results` is true when `patch_success` is false or a parsed output part
or process result records a nonzero `exit_code` or `is_error: true`. A later
successful part leaves earlier failure evidence intact.

For `functions.exec` and `functions.wait` (also recorded as `exec` and `wait`),
one complete text part may contain a process-result JSON object or an array of
such objects. Seq recognizes envelopes with string `output`, nonnegative numeric
`wall_time_seconds`, and at least one of `chunk_id`, `exit_code`, or `session_id`.
Each recognized envelope appears separately in the part's `process_results`.
Its `json_pointer` addresses the JSON decoded from that part's text. These
pointers have separate roots: `payload_pointer` locates the source string;
`json_pointer` locates a reported result within that string.

An integer exit code establishes `completed` or `failed`; a reported process
session with an absent or null exit establishes `running`. Missing and invalid
exit values otherwise remain `unknown`. Seq does not assign an inner result to
the wrapper's scalar exit code, create synthetic tool calls, or infer command
text from JavaScript. Tool lifecycle completion and process success are separate
observations. Neither establishes an application's operation or capture success.

Seq recognizes complete envelopes at those boundaries, without searching prose,
code fences, nested arbitrary objects, or a process's stdout for more execution
results. Reading an earlier command's redirected output therefore preserves that
text under the read command's result. It does not create another execution of the
earlier command. Printed envelopes are reported evidence, not independent proof
that a command was invoked. Unsupported wrappers remain text with no inferred
process status. Pi and OpenCode currently return null for this additive field.

```bash
seq query --path <rollout.jsonl> \
  --spec '{"dataset":"tool_results","select":["call_id","exit_code","source_event_id","output_parts_json"],"format":"json"}'
```

### Pi sessions

Require `pi-session-jsonl/v1` in `seq capabilities --format json` before reading
Pi evidence; upgrade Seq if that adapter is absent.

Select Pi files explicitly with `--path <pi-session.jsonl>`, or select their
directory with `--root`. Seq's default source remains Codex. Pi's session root
is `PI_CODING_AGENT_SESSION_DIR` when set, otherwise
`${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/sessions`:

```bash
pi_session_root="${PI_CODING_AGENT_SESSION_DIR:-${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/sessions}"
seq sessions --root "$pi_session_root" --format json
```

When the host supplies `PI_SESSION_FILE`, select the current session with
`--path "$PI_SESSION_FILE"`. `seq tail --current --once` accepts `PI_SESSION_FILE`,
or resolves `PI_SESSION_ID` under the Pi session root above. If more than one
current-session family is present, it reports ambiguity; choose `--source` or
`--path` explicitly. Existing physical commands and passive definitions use the same
Pi adapter; no separate Pi command is required. This support is for upstream
Pi, not an implicit compatibility claim for Oh My Pi.

The adapter follows [Pi's session format](https://pi.dev/docs/latest/session-format)
and reads all persisted branches in append order. Raw entry `id` and
`parentId` preserve branch provenance, and user turns follow branch ancestry
rather than the preceding user message in file order. Message text excludes
thinking blocks. Ordinary source payloads also omit thinking; explicit `raw_json`
retains the original entry. `toolCall` and `toolResult` records populate the canonical
tool lifecycle. Branch navigation is not a worker graph, and a `parentSession`
file path is not a worker session ID.

Each user entry remains one turn. Its final-answer field holds the latest
persisted answer to that entry; message/source rows retain the alternatives.
Compaction and context edits remain physical evidence rather than being
replayed to reconstruct Pi's effective model context.

Pi usage comes from each assistant message. Normalized `input_tokens` is
`input + cacheRead + cacheWrite`, `cached_input_tokens` is `cacheRead`,
`output_tokens` is `output`, and the reported total comes from `totalTokens`.
Reported `reasoning` is already included in `output`. Session/turn totals sum
only assistant requests with usage and may be partial when other requests omit
it; turn counts do not prove request-level usage completeness. Totals remain
null when no usage was observed. Standalone compaction/summary usage remains raw
and is excluded from them.
The lineage-aware `token-usage.json` definition requires Codex token events.
Requests for Pi cumulative token events fail with
`PiCumulativeTokenEventsUnavailable`; the definition does not establish Pi
corpus totals, deduplicate copied fork history, or measure Pi billing. Do not
present physical Pi session/turn sums as those quantities.

### Claude Code transcripts

Require `claude-code-transcript-jsonl/v1` in `seq capabilities --format json`
before reading Claude Code evidence. Select the default Claude Code root with
`--source claude-code`, which reads `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects`.
`--source` conflicts with `--root` and `--path`; explicit roots and paths detect
content instead. The default source remains `codex`.

```bash
seq sessions --source claude-code --last 1d --format json
seq turns --source claude-code --session-id <session-uuid> --format json
seq tail --once --current --source claude-code --format json
```

Detection uses the first positive record signature in a bounded prefix (256
lines or 4 MiB; the first line always classifies). Identity, `cwd` and start time
come only from lines inside both bounds, so a first line larger than 4 MiB
classifies the file but seeds nothing. Unknown record types are neutral. A later signature for another
source fails with `UnsupportedSessionFormat`; non-empty input with no known
signature fails with `UnclassifiedSessionFormat` before any row is emitted.
Empty Claude files keep their rows and cast no adapter vote.

Claude corpus discovery (the default Claude Code root, or an explicit `--root`
other than the live Codex session root) excludes Claude Code workflow journals
(Seq 1.6.2). A journal is a file named `journal.jsonl` directly inside
`<session-uuid>/subagents/workflows/<workflow-id>/` whose first line, read within
4 KiB, is a `launched`, `started` or `result` record with no transcript signature.
Journals record workflow orchestration, not a conversation. Worker transcripts in
the same directory are still read. Observation limitations report the count as
`claude_workflow_journals_excluded`, and each probe counts toward the discovery
statistics. Native commands, including `seq index`, omit journals without
reporting a count. A file that fails either test stays in the corpus and is
classified as above, and an explicit `--path` to a journal still fails with
`UnclassifiedSessionFormat`. Recognition follows Claude Code's internal journal
layout: if that layout changes, the corpus fails again instead of silently
skipping the files.

`source_events` carries nullable `native_id` and `native_parent_id` (Seq 1.6):
each Claude record's `uuid` and physical `parentUuid`, for modeled and private
records alike. A compaction's `logicalParentUuid` is not substituted. Antigravity
populates `native_id` as `step-<step_index>` and leaves `native_parent_id` null;
Codex, Pi, and OpenCode leave both fields null. Persisted branches stay in file order; these
fields expose the recorded ancestry without reconstructing the active context.

A main transcript's `session_id` is its filename stem. Worker transcripts are
sessions named `<root-session>/agent-<id>`, and workflow workers under
`<root-session>/subagents/workflows/<run>/` are named
`<root-session>/workflows/<run>/agent-<id>` (Seq 1.9.1): Claude Code continues a
workflow worker resumed after its run in a direct `subagents/agent-<id>.jsonl`
with the same agent ID, so each transcript keeps its own session. Their direct
parent comes from the adjacent `agent-<id>.meta.json` sidecar, and their root from
the directory (or, for legacy flat `agent-<id>.jsonl` files, from the recorded
`sessionId`). A worker's spawned children are named as written beside it, for both
spawn edges and sidecar parents. A Claude session family includes the workers of every
workflow run. A
worker whose sidecar is missing or unreadable, whose recorded identity
contradicts its path, or whose parent transcript is not admitted sets
`lineage_conflict`. A parent is admitted when its transcript is among the paths
the command or observation resolved: the corpus a native command resolved before
narrowing it to an exact session (unpruned, since an exact native target bypasses
time pruning), a physically selected observation's paths, a graph corpus or
session family, or a streaming plan's discovered paths. An observation's path
resolution applies the file-admission policy (time pruning with the session ID
cleared); row selectors such as `--session-id`,
`--repo`, an exact time filter or the search exclusion narrow the selection and
never make a parent missing. A worker read through an explicit one-file path
therefore reports a missing parent. Spawner-side `session_edges` come only from `Agent`/`Task`
calls in responses that this transcript's request records prove it made.
`session_edges` keeps each file's assertion separately. A spawner's claim and a worker's
sidecar live in different files, so a per-file `lineage_conflict` cannot see their
disagreement; consumers that read both reconcile them. `seq session-graph --format
dot` names a Claude corpus `claude_sessions`, reconciles assertions by parent, worker
and call (printing each distinct triple once, so a resumed worker shows one edge per
call), and marks every edge of a worker whose assertions disagree on its parent with
`[contradiction=true]`; it never chooses between them. Because reconciliation needs every
assertion, `--limit` bounds the printed edges of a corpus that holds Claude
transcripts, not the files read. Assertions that name the
same parent under different calls, such as a resumed worker, agree. The `seq/token-usage`
definition treats a conflicted session's lineage as unresolved.
Sidecar contents are discovery facts: they are read once, bound into the corpus
digest, and reused by the body read, which also writes parent admission into the
corpus digest. A streaming lineage plan's discovered `sessions` rows judge the
parent at discovery and take `lineage_conflict` from the body read for every
session it reads. Its lineage closure is selected from those discovery facts:
later lines never change selection, so a worker identity contradiction found by
the body read is a warning and appears on the row without moving the closure.
`--session-id` accepts a session UUID or a worker ID.

Turns open at an input that got a reply (a model response, an API error or an
interruption marker) or that carries a recorded `turnOrigin`, which `turns.origin`
exposes. Orphaned responses form fallback turns anchored at their chain root,
never presented as user prompts. Seq omits `<local-command-stdout>` and
`<local-command-caveat>` records from turn messages, previews and prompt excerpts.
It keeps `<command-name>` and `<command-message>` records as searchable prompts
only when `<command-args>...</command-args>` contains non-whitespace text.
Outcomes follow the recorded stop reason of a response that calls no tool
(`claude_end_turn`, `claude_max_tokens`, ...), a
successful turn-ending tool result (`claude_tool_ended_turn`), an interruption
(`claude_interrupted`), an API error (`claude_api_error`, status `error`) or the
turn-limit attachment (`claude_max_turns_reached`). A pending re-query, seen as
a request still in flight, a retry notice or a recovery prompt, leaves a turn
unfinished. Legacy text without a stop reason ends as `claude_text_end`.
`complete` does not establish task success. A tool-ended turn's `final_answer`
is the call's input only where the client recorded a `structured_output`
attachment for it; otherwise it is null. All persisted branches are read; turns
off the active chain that never finished are `claude_inactive_branch`.

`token_events` holds one per-request row for each answered API message ID
(`usage_model = "per-request"`, `has_total_usage = false`, base and `last_*`
counters equal), one diagnostic row per request record that no response names
(null `request_key` and `quantity_state`), and one invalid row per response
without a usable message ID. `request_record` states authorship evidence:
`here`, `elsewhere` (copied in before the session's own requests), `unplaced`, or
null for transcripts that predate request records. `usage_finality` is `final`
when the representative line records a stop reason, otherwise `provisional`
(a lower bound). `quantity_state` is `usable`, `missing`, `unsupported` or
`invalid`; `cache_creation_input_tokens` is separate. Normalized input is
uncached + cache read + cache write; reasoning tokens are inside output.
Session and turn token fields are physical sums that include copied history;
they are not a session's own consumption. Use the `seq/token-usage`
definition (shipped with the Seq skill's standard definitions, not in this
repository; `seq-token-usage-result/v3`, Seq 1.7.0+) for authored and observed
per-request and cumulative totals.

An explicit Claude transcript path outside the default corpus admits its
session family (the main transcript and its workers) for corpus graph
discovery; native commands and physically selected observations read one file.
Observation limitations report `claude_inline_sidechain_records`,
`claude_unlocated_spawn_count`, `claude_worker_parent_unread`,
`claude_worker_parent_missing` and `claude_workflow_journals_excluded` counts. Claude Code's transcript format is
internal and versioned; out-of-line tool output files are not read.

`seq tail --current` reads `CLAUDE_CODE_SESSION_ID` beside the Codex,
Antigravity, and Pi families. With `--source`, only that family is read;
without it, more than one present family is `AmbiguousCurrentSessionSource`.

### Antigravity transcripts

Require `antigravity-transcript-jsonl/v1` in `source_adapters` (`seq 1.9.0+`).
Select the default Antigravity corpus with `--source antigravity`, or select a
directory or file explicitly with `--root` or `--path`. When
`ANTIGRAVITY_APP_DATA_DIR` points to a non-standard data directory,
`--source antigravity` reads `<ANTIGRAVITY_APP_DATA_DIR>/brain`; when unset or
pointing to either standard `$HOME/.gemini/antigravity-cli` or
`$HOME/.gemini/antigravity`, it reads every existing standard `brain/` root so
results remain caller-invariant across harnesses.

Native Antigravity `--session-id` and `--current` lookups require a matching
conversation UUID and a verified Antigravity transcript. A different adapter
claiming that ID cannot satisfy the lookup. Explicit `--root` searches use
content across adapters and report `AmbiguousSessionTarget` for duplicate IDs.
Both modes recheck the selection when reading the chosen transcript. An empty or
unparsed file cannot establish an Antigravity ID from its name alone.

```bash
seq sessions --source antigravity --last 1d --format json
seq turns --source antigravity --session-id <conversation-uuid> --format json
seq tail --once --current --source antigravity --format json
```

Corpus discovery prunes `chunks/`, `steps/`, `messages/`, `tasks/`,
`.system_generated/subagents/`, `scratch/`, `conversations/`, `annotations/`,
and root `history.jsonl`, preferring `transcript_full.jsonl(.zst)` over compact
`transcript.jsonl(.zst)`. Compact transcripts and records carrying
`truncated_fields` emit parser warnings. `PLANNER_RESPONSE.thinking` is omitted
from `messages` and `source_events.payload_json`, remaining available only in
an explicit `raw_json` selection. Antigravity `tail` and queries without
an explicit `raw_json` projection leave that field null. Event and turn time
filters use row timestamps even if a restored transcript has an older mtime.
Across sources, `tail --limit N` returns the final N events in file order.
An empty canonical Antigravity transcript supplies a weak format hint.
For a nonempty file, recognized records determine its format. Combining an empty
canonical Antigravity transcript with a recognized file of another format in one
single-source observation reports `MixedPhysicalSourceAdapters`.

Session metadata uses pure-file sidecars and a pure-Zig read-only SQLite3/WAL
reader for `<app_dir>/conversation_summaries.db`: conversation UUIDs come from
canonical `brain/<uuid>/.system_generated/logs/transcript_full.jsonl(.zst)`
paths, worker lineage and Tier 1 `cwd` come from
`<parent>/.system_generated/subagents/<child>.json`, workspace URIs, fallback
titles, and fallback previews come from `conversation_summaries.db` (reading
committed `-wal` frames in memory without creating `-shm` or mutating the DB),
Tier 2 root `cwd` falls back to inherited-workspace `invoke_subagent` results,
and titles prioritize `annotations/<uuid>.pbtxt` over summary-DB titles.
Regular `.md` files directly under `brain/<uuid>/` populate
`artifact_paths_json`. Artifact paths and the conversation directory, database,
and WAL mtimes contribute to both `corpus.digest` and `source_metadata_digest`.
The corpus also binds sidecar bytes and the summary row, including its preview.
Discovery counters include database and WAL opens and bytes once per load,
including retry reads. Reusing the same summary cache adds no database I/O.
When streaming lineage
uses a session for discovery alone, the corpus digest covers its parsed prefix,
sidecars, summary-DB row digest, and any matching repository probe. Unread
transcript data stays outside the digest. Discovery reads do not increase the
corpus file or byte counts. Root sessions with no workspace metadata from any
source retain `cwd: null` and under `--repo` report
`antigravity_root_cwd_unavailable`. Missing/unreadable worker sidecars or
deleted parent transcripts set `lineage_conflict` and emit
`antigravity_worker_parent_unread` or `antigravity_worker_parent_missing`.
Unreadable annotations or summary databases degrade cleanly and emit
`antigravity_annotation_unreadable`, `antigravity_summary_db_unavailable`, or
`antigravity_summary_db_schema_unsupported`. A rollback-mode database beside a
hot `-journal`, or a WAL holding more valid frames than the reader's bound, is
unavailable rather than read in a possibly uncommitted or truncated state. So is
a database whose header read version is neither 1 nor 2, a WAL whose magic
matches but whose format version is not 3007000, and a summary table holding
more rows than the reader's bound, counting duplicate and non-UUID rows. An
empty journal or a PERSIST journal with a fully zeroed 28-byte header is idle. A
`conversation_summaries` table that declares generated columns or non-empty column
defaults on decoded columns is an unsupported schema, because stored records need
not carry those columns.
A summary row naming more than 32 distinct workspaces keeps the first 32, sets
`workspaces_incomplete`, and reports `antigravity_workspaces_incomplete`.
When `workspace_uris` exceeds 64 KiB, Seq reports the same limitation and keeps
the title, preview and up to 32 complete workspaces from the first 64 KiB.
Artifact discovery sets
`artifacts_incomplete` and reports `antigravity_artifacts_incomplete` when
the scan reaches 1,024 directory entries or 64 artifacts, skips a name that is
not valid UTF-8, or cannot inspect the directory or a candidate file. A partial
workspace or artifact list is ineligible for cache reuse.

`token_events` emits per-request rows (`usage_model = "per-request"`,
`request_key = "<session_id>:step-<step_index>"`, `request_record = "here"` or
`"unplaced"` on lineage conflict) for both `PLANNER_RESPONSE` and usage-bearing
`CHECKPOINT` compaction records, with `input_tokens = raw.input_tokens +
raw.cache_read_tokens`, `cached_input_tokens = raw.cache_read_tokens`,
`cache_creation_input_tokens = null`, and `reasoning_output_tokens = null`.
An explicit canonical `--path` admits its Antigravity conversation family
(ascending to the root and descending through `subagents/*.json`) for lineage
observations. `seq session-graph --format dot` names an Antigravity corpus
`antigravity_sessions`, deduplicating redundant call-less child edges when a
parent-side call edge agrees and marking parent disagreements with
`[contradiction=true]`. `seq tail --current` reads `ANTIGRAVITY_CONVERSATION_ID`.

### Explicit durable inputs

Compose durable structural facts explicitly:

```bash
ledger project \
  --definition <artifact-definition.json> \
  --projection facts \
  --repo <repo> \
  --payload-only \
  --format json >facts.json

seq observe \
  --definition <observation.json> \
  --input facts=facts.json \
  --projection summary \
  --format json
```

`seq capabilities --format json` reports only observation ABIs, physical
source adapters, native operators, renderers, cache format, and generic limits.
