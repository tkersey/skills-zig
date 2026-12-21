# Assay

Assay answers one bounded question: given this exact subject, this accepted
contract, and this supplied evidence, which obligations are supported, refuted,
or unresolved? It makes that derivation inspectable and compares two assessments
made under the same contract and controls.

Assay is passive. It reads local documents and, on request, the files a subject
manifest names. It does not run candidate code or evaluators, use the network,
acquire credentials, mutate repositories, or grant permission to adopt, publish,
repair, or close out work. Every result carries `authority_granted: false` and
`storage_mutated: false`.

The legacy kernel preserves the Assay CLI v1 specification
([gist](https://gist.github.com/tkersey/ce1d7d3c15b3b27d467c2e3a20bb4407),
revision `631d061bfb6a0dc260548c4c386be1848c85675c`), with one owner-approved
revision: `explain` emits `assay-explanation/v2`, described under
[Receipts, explain, and compare](#receipts-explain-and-compare).

## Commands

```text
assay capabilities [--kernel assay-kernel/v1|assay-kernel/v2]
assay assess --contract CONTRACT.json --subject SUBJECT.json \
             --evidence EVIDENCE.json [--subject-root DIRECTORY] [--format json|text]
assay compare --baseline BASELINE.json --candidate CANDIDATE.json [--format json|text]
assay explain --assessment ASSESSMENT.json [--format json|text]
assay --help | -h
assay --version | -V | version
```

JSON is the default format. `capabilities` always emits JSON. Output is rendered
completely, bounded, and then written to stdout in one write; redirect stdout to
keep a receipt. A failed stdout write is an `io_error` with exit 2, reported on
stderr. Flags take separate values (`--flag VALUE`); repeated, unknown, or
misplaced flags and positional arguments are `invalid_usage`. Following the shared
CLI convention, help and version are recognized only as the first argument, so a
stray `--help` or `-h` later is `invalid_usage`, never a success exit. A flag value
may not begin with `--`. Errors render as text only for commands that accept
`--format`.

| Exit | `assess` | `compare` / `explain` |
|---:|---|---|
| 0 | every required obligation supported | receipts valid; processing complete |
| 1 | a required obligation refuted | unused |
| 2 | command, document, integrity, resource, or I/O error; no result | same |
| 3 | none refuted, at least one unresolved | unused |

In JSON mode an error is one `assay-command-error/v1` object on stdout with a
stable `code`, a bounded `message`, and a JSON Pointer `location` (or null). In
text mode the same code and message go to stderr and stdout stays empty. If the
error itself cannot be written to stdout, an `io_error` notice goes to stderr.
Text output, including text-mode error messages and locations, quotes all
document-derived text as JSON strings with non-ASCII escaped, so control and
bidirectional-override characters stay inert in a terminal.
Messages name the document and never echo input bodies or environment values.
A location stops at the nearest enclosing value when a key on its path exceeds
128 bytes, so oversized keys are never echoed; otherwise it is reported whole. When
a receipt's embedded documents are invalid, the error is `receipt_mismatch` at
`/inputs`, and its message names the inner code and the JSON-escaped inner
location (abbreviated at a segment boundary beyond 1 KiB, or `none`).

## Finite decision checks in Assay 0.3.0

Start with `assay capabilities --kernel assay-kernel/v2`. A compatible
executable advertises `finite_wp/v1`, the supported queries and the limits
below. The default and explicit `--kernel assay-kernel/v1` retain v1.
Only `capabilities` takes this option. Other commands use the input schemas.

| Kernel | Contract, evidence, assessment, capabilities | Subject, command error | Explanation | Comparison |
| --- | --- | --- | --- | --- |
| v1 | v1 | v1 | v2 | v1 with another v1 |
| v2 | v2 | v1 | v3 | v2 with either version |

Use the existing commands with matching contract and evidence versions.
Comparing two valid receipts of different versions reports `kernel_changed`
first and produces no aligned rows. A v2 identity uses the same digest
frame as v1 with `assay-kernel/v2` on the first line. Replay reconstructs
the finite results from the original embedded documents, including witness
ordering, with no access to the original files.

### Describe the promise

Give the v2 contract at least one structural `finite_wp` check and add the
`hoare` object. Here is a complete model for a one-step choice.

```json
{
  "profile": "finite_wp/v1", "horizon": 1, "actions": ["A", "B"],
  "initial": ["available", "refuses"],
  "raw_target": null, "deployed_target": null,
  "states": [
    {"id":"available","view":"start","phase":"active","rows":[
      [{"to":"done","ok":true}], [{"to":"done","ok":true}]]},
    {"id":"refuses","view":"start","phase":"active","rows":[
      [{"to":"done","ok":true}], [{"to":"miss","ok":true}]]},
    {"id":"done","view":"receipt","phase":"goal","rows":[]},
    {"id":"miss","view":"refusal","phase":"failed","rows":[]}
  ]
}
```

Initial states and action IDs are nonempty and distinct within their lists.
States sharing a view must share a phase. Each active state has one nonempty
row per action in declaration order. Each row lists every allowed reaction
once per target. A false `ok` records a safety violation even when the next
state is a goal. Terminal states have no rows. Each action costs one step.

Use a single evaluator for the finite rows. Every observed finite record
supplies only `{"kind":"finite_wp"}` as its observation and belongs to the
same run. Add this example `hoare` payload to the v2 evidence, using the
declared run ID. With no observed finite records the payload must be null.

```json
{
  "run_id":"trial", "raw_utf8":null, "deployed_utf8":null,
  "episode":{"start":"start","audit_path":["available","done"],
             "steps":[{"proposed":"B","executed":"A","view":"receipt"}]}
}
```

An episode can be null. Its initial view and the executed actions and
returned views determine what the chooser knew. An optional audit path
gives one concrete state per cut, including the initial state. It can settle
actual safety without changing earlier choices. An impossible projection
retains the consistent prefix and marks the first conflicting cut.
A null proposal records missing telemetry.

### Ask a precise question

Each check has `"kind":"finite_wp"` plus the indicated selector fields.
A cut counts already executed actions. In the example, the proposal of B
risks refusal even though the audit later shows B would have succeeded.
A preserves completion. The logged substitution supplies no explanation
of why it happened.

| `query` | Extra fields | Claim |
| --- | --- | --- |
| `capability` | none | Some strategy wins from every starting view |
| `residual` | `cut` | A winning suffix remains at that public cut |
| `proposal`, `executed` | `cut` | The named choice preserves a winning suffix |
| `trace_safe`, `trace_goal` | none | The recorded prefix stayed safe or achieved the goal safely, respectively |
| `policy` | `side` | The specified table wins from every initial state |
| `policy_case` | `side`, `state` | That table wins from this particular initial state |

A policy side is `raw` or `deployed`. Bind the corresponding model target
to a subject artifact of role `target`, distinct across sides. The matching
evidence string is the exact UTF-8 table, including any trailing newline.
For example, the decoded body could be
`{"schema":"assay-policy/v1","entries":[{"start":"start","path":[],"action":"A"}]}`.
Each path lists prior pairs of executed action and returned view. A reachable
missing entry leaves that branch unresolved. An independent failure refutes
the policy. Each table follows its own histories, independent of the episode.
An invalid embedded policy points to the evidence field `/hoare/raw_utf8`
or `/hoare/deployed_utf8`. The message includes the inner location when
available.

The solver groups all possible successors by public view, including those
behind losing actions. A goal wins immediately. An active state at the
deadline loses. A move is viable exactly when all its edges are safe and
each possible view leaves a winning continuation with one fewer step.
Read `derivation.finite` for the shared game, policy paths, trace and
findings before the ordinary completion gates. Masks use 16 lowercase hex
digits with bit zero for the first declared item. Findings refer to nodes,
cases and cuts by zero-based index. Use `explain --format text` to inspect
the choices and adverse alternatives. A challenge is evidence only.

### Bounds and interpretation

In addition to the common limits, allow up to 64 states, 16 actions,
4,096 edges, 12 steps, and 2,048 entries and 524,288 decoded bytes per
policy. Hard violations are command errors. Analysis allows 4,096 distinct
game nodes and 65,536 history and state pairs per policy. The game and
each policy have separate limits of 1,048,576 edge visits. Each key is
charged once, on first expansion. Text explanations can revisit edges
to reconstruct challenges from the model. An overrun yields `analysis_limit`
with no partial certificate for that component. Independent checks still run.

Results cover the supplied finite model. Real guarantees also need evidence
of response completeness, observation fidelity and correspondence to the
installed procedure. A single run cannot establish a policy or a frequency.
For executable examples see [the publication and reservation cases](scripts/hoare_acceptance.py)
and [the codec and settlement controls](scripts/hoare_controls.py).

## Documents

Inputs are strict UTF-8 JSON without a byte order mark. Unpaired surrogate
escapes, duplicate keys at any depth (compared after decoding escapes), unknown
fields, duplicate identifiers, and unknown references are rejected. The `schema`
string is checked before any other field, so a newer schema is
`unsupported_schema` rather than an unknown-field error. Identifiers match
`[A-Za-z0-9][A-Za-z0-9._:/-]*` (1–128 bytes, fixed by the protocol); digests are
64 lowercase hex digits of SHA-256. Counts and byte sizes accept any JSON number
spelling that denotes an exact non-negative integer (`224`, `224.0`, `2.24e2`);
fractions and negatives are invalid, and values beyond `u64` or a published limit
are `resource_limit`.

- `assay-contract/v1`: `schema`, `id`, `claim_kind` (`artifact`, `repair`,
  `procedure`), `scope`, `context_sha256`, `evaluators`, `obligations`. Each
  obligation has `id`, `required`, `statement`, `scope`, `basis`,
  `evaluator_id`, `decisive_when` (`supported` and `refuted`, each
  `observation` or `complete_run`), and one `check`: `scalar_equal` with
  `expected`, or `domain_judgment` with `qualification`. At least one obligation
  must be required.
- `assay-subject/v1`: `schema`, `id`, `context_artifact`, `artifacts`. Each
  artifact has `id`, `role` (`target`, `context`, `evaluator`, `support`),
  relative POSIX `path`, `sha256`, and `size_bytes`. At least one target and
  exactly one context are required; IDs and paths are unique. Paths reject
  absolute forms, empty, `.`, and `..` components, backslashes, NUL, trailing
  slashes, and drive prefixes (a letter then `:`), as the spec requires. Path
  uniqueness is byte-exact; on case-insensitive filesystems two spellings can
  name one file, so keeping the manifest adequate stays the producer's
  responsibility.
- `assay-evidence/v1`: `schema`, the raw `contract_sha256`, `subject_sha256`,
  and `context_sha256` bindings, `runs`, `records`, and `artifacts`. A run
  reports `complete`, `interrupted`, `timed_out`, or `error` with a reason
  (nonempty unless complete). Each obligation has at most one record: observed
  (a scalar or a judgment with a reason) or `skipped`/`unavailable` with a
  reason.

Document identity is SHA-256 of the exact file bytes. Formatting changes create
new identities. `assessment_id` is SHA-256 of
`assay-kernel/v1\ncontract=<hex>\nsubject=<hex>\nevidence=<hex>\n`.

The contract's context digest must equal the subject's context artifact, and each
contract evaluator must name a subject artifact with role `evaluator` and the
same digest. Evidence must bind the raw contract and subject bytes and that
context, each run must name a contract evaluator with its digest, and each
record's run must use the obligation's evaluator. Mismatches are
`identity_mismatch` errors, not unresolved obligations.

## Derivation

Obligations are derived in contract order:

- no record: `unresolved`, `missing_observation`;
- skipped or unavailable: `unresolved`, `skipped` or `unavailable`;
- an `unresolved` domain judgment: `unresolved`, `evaluator_unresolved`;
- a scalar proposes `supported` when typed-equal to `expected` and `refuted`
  otherwise; a domain judgment proposes its own judgment. The applicable gate
  (`decisive_when.supported` or `.refuted`) downgrades the proposal to
  `unresolved` with `run_incomplete` when it requires `complete_run` and the
  run did not complete.

Scalar equality is typed: null equals only null, false differs from zero, and
strings compare decoded Unicode scalars without normalization. Numbers compare
as exact decimals from their original tokens (`1`, `1.0`, and `1e0` are equal;
negative zero equals zero) using the shared exact-number module.

The overall judgment covers required obligations only: any refuted is `refuted`,
otherwise any unresolved is `unresolved`, otherwise `supported`. There is no
score. Evidence artifact availability is always `not_checked`.

## Receipts, explain, and compare

An `assay-assessment/v1` receipt carries the three input documents verbatim as
JSON strings, the derivation, producer metadata, and the invocation-local
verification report. `explain` and `compare` recover the inputs, rerun every
validation and derivation rule, and compare each stored derivation field with
the recomputed one; object key order and equivalent number spellings in the
envelope do not matter. A mismatch is `receipt_mismatch`. Recorded verification
is returned only as an `unauthenticated_receipt_claim`; `explain` reports
`subject_bytes: "not_reverified"`.

`explain` emits `assay-explanation/v2`:

- **Top-level fields:** `schema`, `assessment_id`, `receipt_consistency`,
  `derivation`, `runs`, `explanations`, `subject_bytes`, `recorded_verification`,
  `authority_granted`, and `storage_mutated`.
- **`runs`:** lists each evidence run once, with `id`, `evaluator_id`, `outcome`,
  and `reason`.
- **Each explanation item:** has `obligation_id`, `statement`, `scope`, `check`,
  `observation`, `reason_code`, `run_id`, `run_outcome`, `completion_gate`, and
  `record_reason`. It references its run by `run_id` and does not repeat the run's
  reason.

This revises the specification's per-item `run_reason` field (the v1 shape) by
owner decision on 2026-11-23. With it, explanation output stays proportional to
the receipt, rather than repeating a run's reason for every obligation recorded
against it.

Receipts are integrity-checked, not
authenticated: a consistently rewritten receipt has a different identity, and
telling it from the intended one needs an external trusted digest.

Two assessments are comparable only when their kernel and raw contract digest
match, their context digests match, and every non-target subject artifact matches
by ID, role, path, digest, and size. Otherwise `compare` reports applicable differences in order,
`kernel_changed`, `contract_changed`, `context_changed`, and `support_artifacts_changed` (with the
sorted affected IDs) and aligns no obligations. Comparable pairs report each
obligation's transition and the preservation of required obligations the
baseline supported. Neither exit 0 nor any field is an adoption recommendation.

## Subject verification

Without `--subject-root` the manifest is an assertion (`not_checked`). With it,
Assay opens the root one component at a time from `/` or the working directory
without following links, so a symbolic link anywhere in the root path is an
`identity_mismatch` (pass a physical path, for example from `realpath`). A `..`
component opens the real parent of the already verified directory. It opens each artifact path component without
following links, then opens the file once with `O_NOFOLLOW | O_NONBLOCK`, so a
substituted FIFO or device cannot block it. It decides file kind and size from
that open descriptor (a regular file of the manifest size), streams SHA-256
through a 64 KiB buffer until end of file whatever the read sizes, and rejects
changes in size or timestamps of the opened file during the read. After hashing it
walks the whole path again from the root without following links and requires
the file it names to have the opened file's inode, size, and timestamps, so a
replaced file or ancestor directory is rejected. Any failure is exit 2; a
requested verification is never downgraded. Success proves which bytes Assay read
during this invocation, not that they were executed or that the manifest omits
nothing.

## Limits

`assay capabilities` publishes the common limits (the 128-byte identifier
length is fixed by the protocol): 2 MiB per source document, 6 MiB
combined, 64 MiB per receipt input or result, JSON depth 32, 4,096 obligations,
runs, records, subject artifacts, and evidence artifacts, 256 evaluators, 16 KiB
per text field or scalar string, 1,024-byte number tokens, 4,096-byte paths and
locators, 4 GiB per verified artifact, 16 GiB in total, 4 KiB error messages, and
a 512 MiB allocation budget enforced by a bounded allocator. Number tokens must
also fit the exact-number exponent range; larger ones are `resource_limit`. Both
JSON and text output list each run's reason once.

## Tests

The process smoke lane needs `python3`; the acceptance lane needs `python3` and
`node`.

```bash
zig build test-assay              # routine: core, entry point, and process smoke
zig build test-assay-core         # kernel unit and behavior matrix
zig build test-assay-cli-smoke    # executable process contract (python3)
zig build test-assay-hoare
zig build test-assay-acceptance   # finite and retained codec controls (python3, node)
zig build test-full               # routine lanes plus the acceptance controls
```

The acceptance controls include timeout and output-exhaustion probes, so they run
in `test-full`, PR CI, and release qualification rather than routine `test`.

The acceptance lane vendors the retained codec fixture from
`tkersey/dotfiles@82f46ad1dffacbbe1600abda0210722d0cde5e59`
(`agents/skills/actuating/tests/review-action-fixture.mjs`, SHA-256
`f09102531a5ae7b8ed8d37a1eb39746f3a35965d52b1ae93426d1a51c9caa560`, and
`fixtures/episode-codec.mjs`, SHA-256
`e909932c2fa27551a27a8bba191be51b5c693cdad4bcc17785c506547daa3440`) unchanged.
`fixtures/codec/observe-codec.mjs` is the evaluator adapter. It keeps the
fixture's semantic oracle and maps each finite case to its effective meaning. A
thrown encode or decode error on a required-valid input is observed as
`"rejected"` (a refutation). An out-of-domain value that the fixture's worker
catches is `unavailable`. Unavailable execution, a changed candidate, or changed
protected inputs make every record `unavailable` with the run's reason. The
suite checks the defect, a real repair, placebo and unrelated changes, an invalid
restriction, zero-loss against null-loss with equal counts, a later regression,
the compact episode codec as a valid alternative, the coalesced-null task as an
incomparable contract, and timeout, output exhaustion, invalid runtime values,
source mutation, protected-input changes, and symlink substitution. These are
adequacy probes, not proof that no blind spot remains.
