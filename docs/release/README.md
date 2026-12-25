# Release Automation

This monorepo uses independent GitHub Actions release workflows per CLI:

- `seq`: `.github/workflows/release-seq.yml` on tag `seq-v*`
- `ledger`: `.github/workflows/release-ledger.yml` on tag `ledger-v*`
- `siwc`: `.github/workflows/release-siwc.yml` on tag `siwc-v*`

See [retirement migration](#cli-retirement-migration) for existing installations
of Lift, `memory-note`, CAS, and TypeSafe.

Per-app VERSION files:

- `apps/seq/VERSION`
- `apps/ledger/VERSION`
- `apps/siwc/VERSION`

Release contract:

1. If a PR changes a release-relevant CLI surface, it must also bump that CLI's `VERSION` file.
2. Release-relevant surfaces are conservative:
   - `apps/<cli>/**` except the per-app `README.md` counts for that CLI.
   - `build/apps/<cli>.zig` owns each app's root-build assembly and counts for that CLI.
   - Root `build.zig`, `build.zig.zon`, shared `build/support.zig`, and unknown `build/**` or `libs/**` paths count for every shipped CLI. Classification uses both sides of renamed or moved paths; root-build diff text is never interpreted as ownership.
   - broad shared shipped surfaces (`libs/core/**`) count for every shipped CLI.
   - shared install admission (`apps/seq/build_support.zig` and `tools/install_guard.zig`) counts for every shipped CLI, regardless of its source directory.
   - `libs/definition_core/**` counts for its shipped consumers: `seq` and `ledger`.
   - `libs/definition_compat/**` counts for its shipped consumers: `seq` and `ledger`.
   - `libs/durable_store/**` and `libs/jsonl_core/**` count for their shipped consumers: `seq`, `ledger`, and `siwc`.
   - `libs/trace_core/**` counts for its shipped consumers: `seq`.
   - `libs/siwc/**` counts for SIWC, its sole shipped consumer.
   - `.github/workflows/release-<cli>.yml` counts for that CLI's packaged artifact contract.
   Durable-store changes that alter lease locks, fencing counters, CAS writes, transaction recovery, or semantic concurrency errors must be treated as release-relevant for every shipped consumer whose command behavior depends on those paths.
3. When those `VERSION` bumps land on `main`, `.github/workflows/auto-release.yml` dispatches the matching release workflows. For Seq, Auto Release dispatches `release-seq.yml` from `main` with the exact merged `commit_sha`; the workflow qualifies both release targets before its dependent publish job creates a missing tag. Other CLI workflows retain tag-first dispatch. A manual release dispatch normally selects the existing release tag as its workflow ref and passes the same `tag_name`, for example `gh workflow run release-<cli>.yml --ref <tag> -f tag_name=<tag>`. A deliberate tagless Seq dispatch must also pass the exact commit with `-f commit_sha=<sha>`.
4. Do not treat a local `./zig-out/bin` binary as release closure for a shipped CLI. Closure requires a tagged release, tap formula update, Homebrew audit/test proof, and installed binary version proof.
5. Generic release builds must declare their target architecture and use Zig's baseline CPU. Build-time dependencies carried by a release binary must be content-addressed rather than inherited from the build runner. Direct Zig downloads must match the pinned archive checksum; setup-zig verifies the upstream signature. Clean runners prepare the package-cache directory before fetching dependencies. macOS artifacts require macOS 15 and use the explicit `aarch64-macos.15.0` target; tap formulas must declare the same minimum.

Root build assembly creates the shared modules once through `build/support.zig` and
passes them to each `build/apps/<cli>.zig` owner. The root package includes the
whole `build/` directory; PR CI, Auto Release, cache inputs, and lint cover it.
The install guard remains in `apps/seq/build_support.zig` so both root and standalone
Seq builds share the same make-time admission. Releases build the repository checkout
and package the surviving executable names without a CAS sibling layout.

`affected` selects release-relevant applications, `ci-affected` additionally selects
all applications for CI/classifier changes, and `version-changed` selects only edited
application VERSION files. Documentation-only and established tool-only changes
retain their existing treatment. Root/package edits are intentionally conservative,
even when their text mentions only one product or a retired application.

Release tags must match file versions:

- `seq-v<version>` where `<version>` equals `apps/seq/VERSION`
- `ledger-v<version>` where `<version>` equals `apps/ledger/VERSION`
- `siwc-v<version>` where `<version>` equals `apps/siwc/VERSION`

Each workflow publishes two release archives for its independently versioned CLI.

- `<tag>-linux-x86_64.tar.gz`
- `<tag>-darwin-arm64.tar.gz`

Examples:

- `seq-v1.2.3-linux-x86_64.tar.gz`
- `seq-v1.2.3-darwin-arm64.tar.gz`
- `ledger-v1.2.3-linux-x86_64.tar.gz`
- `ledger-v1.2.3-darwin-arm64.tar.gz`
- `siwc-v1.2.3-linux-x86_64.tar.gz`
- `siwc-v1.2.3-darwin-arm64.tar.gz`

SIWC qualifies its offline authentication and command tests in Debug and
ReleaseSafe on native Linux, compiles its Darwin unit test targets in Debug and
ReleaseSafe on `ubuntu-latest`, and validates the Darwin Mach-O binary and
ad-hoc SHA-256 signature before producing release archives. Its Linux
target is `x86_64-linux-musl`; macOS uses `aarch64-macos.15.0`. Each archive
contains only `siwc`, and qualification verifies its version and help surface.
No release or CI job uses a real ChatGPT account or performs paid inference.
Its formula update flows through the automated tap handoff below.

## Hosted macOS runner capacity

GitHub-hosted macOS arm64 runners can be capacity-constrained. A job that no runner
acquires is cancelled after about 15 minutes with zero steps, the annotation "The
job was not acquired by Runner of type hosted even after multiple attempts", and a
"capacity constraints" notice. On 2026-11-23 this hit both `macos-15` and
`macos-latest` (macOS 26), so changing the label does not avoid it.

To keep binary releases off contested macOS runners while preserving native macOS
installation verification before formulas land:

- `pr-ci.yml` and all three `release-<cli>.yml` workflows cross-compile
  `darwin-arm64` (`-Dtarget=aarch64-macos.15.0 -Dcpu=baseline -Doptimize=fast`)
  and compile-check all Darwin unit test targets (`compile-tests` /
  `compile-test-siwc`) on `ubuntu-latest`, then validate every Darwin executable
  with `.github/scripts/verify_darwin_macho.py` (64-bit ARM64 `MH_EXECUTE`,
  `LC_BUILD_VERSION` `minos 15.0.0`, sole `/usr/lib/libSystem.B.dylib` import,
  page-by-page SHA-256 `CodeDirectory` ad-hoc signature, embedded release
  version, and forbidden domain vocabulary). Native macOS runtime verification
  runs once per release on `tkersey/homebrew-tap` PRs via `test-bot (macos-latest)`
  (`brew test`).
- Auto Release dispatches version-bumped releases one at a time
  (`max-parallel: 1`). Each dispatch step supervises its run with
  `.github/scripts/runner_retry.sh supervise`, tolerating transient post-dispatch
  `gh run view` 404 propagation lag before polling completion.
- `.github/workflows/retry-unacquired-runners.yml` remains as a backstop sweep
  for completed runs from the last six hours whose branch or tag has not moved.

Both `runner_retry.sh` modes re-run failed jobs (`gh run rerun --failed`) only
when every failed job is a zero-step cancellation that never had a runner and
carries the not-acquired annotation. Retries are capped at four attempts per run
and back off between attempts. Any real test, build, or timeout failure is
reported unchanged and never retried. `.github/scripts/test_runner_retry.sh`
covers these rules in PR CI.

## Homebrew Tap Handoff

Homebrew formula updates are intentionally handled in a separate tap repository.
This repo does not support installing its CLIs into user-global paths from source builds.
Build artifacts are only allowed under repo-local `zig-out/bin`; shipped installs must flow through a tagged release plus the tap formula update.

Every shipped CLI has an automated tap handoff through one reusable workflow,
`.github/workflows/tap-handoff.yml` ("Update tap"). It covers `seq`, `ledger`, and
`siwc`. `.github/homebrew-tap/apps.cjs` lists
those products, and a test keeps that list equal to the release classifier's
apps.

- `Release seq` and `Release ledger` dispatch their thin callers, `Update Seq tap`
  (`seq-tap.yml`) and `Update Ledger tap` (`ledger-tap.yml`), after both platform
  archives are published. Each caller passes the exact release tag and commit.
- For the other CLIs, Auto Release supervises each release run until it
  succeeds, then dispatches `tap-handoff.yml` with the app, tag, and commit.
- GitHub does not emit `workflow_run` events for runs started with
  `GITHUB_TOKEN`, so every handoff is an explicit dispatch. A failed dispatch
  fails the dispatching job, so it is never silently lost.

The handoff runs these checks:

1. It verifies the tag against the commit's VERSION and the tag target.
2. It downloads both archives and checks their SHA256 digests against GitHub's
   release metadata.
3. It changes only the version and the two platform checksums in
   `Formula/<app>.rb`, then opens or updates `automation/<app>-<version>` in
   `tkersey/homebrew-tap`. An older release never downgrades the formula on the
   tap's main branch.

It then squash-merges only after verifying the exact PR head, the repository and
branch, the sole changed file, and the formula bytes against the verified release:

- **Required checks:** an active tap ruleset without bypass actors must require
  both `test-bot (macos-latest)` and `test-bot (ubuntu-latest)` from GitHub
  Actions (app ID 15368), plus resolved review conversations.
- **Review blocks:** active change requests or review requests block the merge.
- **Waiting and recovery:** the job waits up to ninety minutes for both checks on
  the verified head. If the verified head is merged externally while waiting,
  `auto-merge.cjs` verifies the formula bytes, sole modified file, and terminal
  `MERGED` state at that exact head and exits cleanly. If a required check settles
  as `cancel`, `auto-merge.cjs` inspects the job steps and check-run annotations:
  zero-step unacquired hosted-runner cancellations re-dispatch a fresh `attempt = 1`
  commit over the identical verified Git `tree` SHA on `automation/<app>-<version>`
  (capped at four re-dispatches) and revalidate the new head, whereas any other
  cancellation fails closed immediately. Before merging, the job revalidates and
  uses an exact-head merge guard.
- **No auto-merge:** it does not arm GitHub auto-merge for unverified successor
  commits.

GitHub also enforces the required checks. Manual retries use the same
verification and merge path. Repo settings are configured through GitHub. The
workflow verifies the effective status-check and review-thread requirements
before merging.

One-time setup: add the Actions secret `HOMEBREW_TAP_TOKEN` to this repository.
Use a fine-grained personal access token scoped only to
`tkersey/homebrew-tap`, with **Contents: read and write** and
**Pull requests: read and write**. The tap credential allows the resulting PR
to trigger its normal CI. A missing credential fails the tap workflow without
changing the already-published release.

The tap workflows must be on this repository's default branch for their
automatic handoffs. To retry a published release without rebuilding it, dispatch
the handoff on `main`. Manual retries also verify both published assets and
refuse draft or prerelease releases.

```bash
gh workflow run tap-handoff.yml --ref main -f app=<cli> -f tag_name=<cli>-v<VERSION>
gh workflow run seq-tap.yml --ref main -f tag_name=seq-v<VERSION>      # equivalent for seq
gh workflow run ledger-tap.yml --ref main -f tag_name=ledger-v<VERSION> # equivalent for ledger
```

For a manual fallback:

1. Copy the release asset URL and SHA256 for the relevant CLI archive.
2. Open the separate tap repo and update only that CLI formula.
3. Ship the formula change from the tap repo as a separate PR/release step.

Binary publishing and tap PR maintenance remain separate workflows.

## Queue Triage (Tag Pushes)

When a release tag is pushed and no new run appears in a default `gh run list` view,
do not assume the workflow failed to trigger.

Use explicit queue checks first:

```bash
gh run list --workflow release-seq.yml --status queued --limit 20
gh run list --workflow release-ledger.yml --status queued --limit 20
gh run view <run-id> --json status,jobs,headBranch,createdAt
```

If runs are queued for several minutes with no steps started, check GitHub service health:

```bash
curl -fsSL https://www.githubstatus.com/api/v2/status.json
curl -fsSL https://www.githubstatus.com/api/v2/components.json \
  | jq -r '.components[] | select(.name=="Actions") | [.name,.status,.updated_at] | @tsv'
```

## Outage Fallback (Manual Publish)

If GitHub Actions is degraded/outage and tag runs remain queued, publish manually so tap
propagation is not blocked:

1. On a clean checkout of the exact release tag, run the affected CLI's build and test lanes and retain the successful command output with the tag commit SHA.
2. Build and package the exact two release archives for the CLI:
   `<tag>-darwin-arm64.tar.gz` and `<tag>-linux-x86_64.tar.gz`.
3. Create the release directly on the existing tag:
   - `gh release create <tag> <asset1> <asset2> --verify-tag`
4. Update `homebrew-tap` formula version + SHA256 from the published assets.
5. Prove end-to-end with:
   - `brew audit --strict tkersey/tap/<cli>`
   - `brew upgrade --formula tkersey/tap/<cli>`
   - `brew test tkersey/tap/<cli>`
   - `<cli> --version`

## CLI retirement migration

### Lift and memory-note

Lift (`bench_stats`) and `memory-note` are retired. Their build steps, performance
cases, and release workflows have been removed. Removing the two formulas from
`tkersey/homebrew-tap` is a separate change. Existing installations and historical
releases remain available to their owners.

Check scripts and scheduled jobs for calls to `bench_stats` or `memory-note`
before uninstalling. Preserve existing notes under both `memories/extensions/`
and `memories_v2/extensions/` in the selected Codex home. Retirement neither
moves nor rewrites them. Read historical performance capsules with the source
revision and toolchain recorded for the measurement.

### CAS

CAS is retired after the native-Codex skill migration in
[dotfiles #387](https://github.com/tkersey/dotfiles/pull/387). This source removal
eliminates its executables, runtime library, benchmarks, packaging, and release
selection. It does not install a compatibility shim, mutate Codex data, stop a
scheduler, uninstall a package, or remove historical releases and evidence.
The root-build change follows the existing conservative release rule: all five
surviving CLIs receive VERSION bumps and normal release qualification.

Before uninstalling an existing CAS package, inspect the actual local scheduler
and external callers. In particular, the old launchd job can invoke
`cas automation run-due` or the `cas_automation` sibling. The default label was
`com.openai.codex.automation-runner`; custom labels and independent installations
are possible. A repository scan does not establish absence of host dependencies.
Migrate needed schedules or deliberately retire them with the owner's authority
before removing their executable. Native Codex execution is not an automatic
replacement for the old automation store/scheduler semantics.

Preserve `~/.codex/sqlite/codex-dev.db`, `~/.codex/automations/`, run history,
memories, logs, and historical review evidence. Do not rewrite these into a new
store or delete them during package cleanup. Unresolved scheduler inventory is
a blocker to local uninstallation, not permission to assume no jobs exist.

The linked Homebrew tap change removes `Formula/cas.rb` and its installation
listing. It does not uninstall existing kegs. Once dependencies are resolved,
use Homebrew's supported uninstall operation for the verified owned package;
check `brew list --versions`, `brew list --pinned`, and command resolution first.
Do not unpin automatically, delete same-name files manually, or remove an
independently installed tool. No local uninstallation is implied by merging
these repository PRs.

Historical CAS performance capsules keep their original bytes. Their removed
cases are not active performance workloads; use the recorded original revision
and toolchain for historical readback/reproduction. Compare-and-swap operations
in the surviving generic storage libraries are unrelated to the retired CLI.

### Earlier retirements and package cleanup

TypeSafe and Lift's earlier `perf_report` command are also retired. Check
`brew list --versions` and `brew list --pinned` before making changes.

Upgrade only installed surviving formulas, without automatically unpinning any:

```bash
brew update
brew upgrade --formula tkersey/tap/seq tkersey/tap/ledger tkersey/tap/siwc
# Only if the owned TypeSafe package is installed:
brew uninstall --formula tkersey/tap/typesafe
```

If a removed formula name cannot be resolved, inspect the existing keg's recorded
identity and use Homebrew's supported uninstall path for that installation.
Verify actual prefixes, versions, and executable inventories; old unlinked kegs
are not active commands. Independent copies and alternate prefixes remain
separate observations.
