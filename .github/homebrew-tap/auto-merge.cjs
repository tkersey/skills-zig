const assert = require('node:assert/strict');
const { execFileSync, spawnSync } = require('node:child_process');
const { readFileSync, statSync } = require('node:fs');
const { setTimeout } = require('node:timers/promises');
const { tapApps } = require('./apps.cjs');

const repository = 'tkersey/homebrew-tap';
const contexts = ['test-bot (macos-latest)', 'test-bot (ubuntu-latest)'];
const notAcquiredMarker = 'was not acquired by Runner';
const defaultBotName = 'github-actions[bot]';
const defaultBotEmail = '41898282+github-actions[bot]@users.noreply.github.com';
const maxFormulaBytes = 1024 * 1024;
const ghExecOptions = { encoding: 'utf8', timeout: 60000, maxBuffer: 16 * 1024 * 1024 };

function validateFormulaPr({ app, pr, files, content, expectedContent, head, version }) {
  assert.ok(tapApps.includes(app), 'Unsupported tap product');
  assert.match(head, /^[0-9a-f]{40}$/);
  assert.match(version, /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/);
  assert.equal(pr.draft, false);
  assert.equal(pr.base.repo.full_name, repository);
  assert.equal(pr.base.ref, 'main');
  assert.equal(pr.head.repo.full_name, repository);
  assert.equal(pr.head.ref, `automation/${app}-${version}`);
  assert.equal(pr.head.sha, head, 'Tap PR head changed');
  assert.equal(files.length, 1, 'Only the verified formula may change');
  assert.equal(files[0].filename, `Formula/${app}.rb`);
  assert.equal(files[0].status, 'modified');
  assert.equal(content, expectedContent, 'PR formula differs from verified release formula');
}

function validateAutoMerge({ app, pr, files, content, expectedContent, head, version, rules, repo, review }) {
  assert.equal(pr.state, 'open');
  validateFormulaPr({ app, pr, files, content, expectedContent, head, version });
  assert.equal(repo.allow_squash_merge, true);
  assert.ok(rules.some(rule => rule.type === 'pull_request' &&
    rule.parameters.required_review_thread_resolution), 'Review resolution must be enforced');
  const required = rules.filter(rule => rule.type === 'required_status_checks')
    .flatMap(rule => rule.parameters.required_status_checks);
  for (const context of contexts) {
    assert.ok(required.some(check => check.context === context && check.integration_id === 15368),
      `Required GitHub Actions check missing: ${context}`);
  }
  assert.notEqual(review.reviewDecision, 'CHANGES_REQUESTED');
  assert.deepEqual(review.reviewRequests, [], 'Review requests require human disposition');
}

function checksReady(checks) {
  let ready = true;
  for (const context of contexts) {
    const matches = checks.filter(check => check.name === context);
    if (matches.length === 0) { ready = false; continue; }
    assert.equal(matches.length, 1, `Ambiguous check: ${context}`);
    if (matches[0].bucket === 'pending' || matches[0].bucket === 'cancel') { ready = false; continue; }
    assert.equal(matches[0].bucket, 'pass', `Required check did not pass: ${context}`);
  }
  return ready;
}

function cancelledRequiredChecks(checks) {
  const cancelled = [];
  for (const context of contexts) {
    const matches = checks.filter(check => check.name === context);
    if (matches.length === 0) return [];
    assert.equal(matches.length, 1, `Ambiguous check: ${context}`);
    if (matches[0].bucket === 'pending') return [];
    if (matches[0].bucket === 'cancel') {
      cancelled.push(matches[0]);
      continue;
    }
    assert.equal(matches[0].bucket, 'pass', `Required check did not pass: ${context}`);
  }
  return cancelled;
}

function parseCheckJobId(link) {
  const match = /\/(?:actions\/runs\/[0-9]+\/job|runs)\/([0-9]+)(?:[/?#]|$)/.exec(String(link ?? ''));
  assert.ok(match, `Required check cancelled without inspectable job link: ${link ?? '<missing>'}`);
  return match[1];
}

function isUnacquiredRunnerCancellation(job, annotations) {
  return Boolean(
    job &&
    job.conclusion === 'cancelled' &&
    Array.isArray(job.steps) &&
    job.steps.length === 0 &&
    !job.runner_name &&
    Array.isArray(annotations) &&
    annotations.some(entry => typeof entry?.message === 'string' && entry.message.includes(notAcquiredMarker)),
  );
}

async function readTapPublicJson(api, path) {
  try {
    return api(path);
  } catch (apiError) {
    if (process.env.TAP_DISABLE_PUBLIC_FALLBACK === '1') throw apiError;
    const base = (process.env.TAP_PUBLIC_API_BASE || 'https://api.github.com').replace(/\/+$/, '');
    const response = await fetch(`${base}/repos/${repository}/${path}`, {
      signal: AbortSignal.timeout(15000),
      headers: {
        Accept: 'application/vnd.github+json',
        'User-Agent': 'skills-zig-tap-handoff',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    });
    if (!response.ok) throw apiError;
    return response.json();
  }
}

function createTapClient(ctx) {
  const gh = (...args) => execFileSync('gh', args, ghExecOptions);
  const api = path => JSON.parse(gh('api', `repos/${repository}/${path}`));
  const apiJson = (method, path, payload) => JSON.parse(execFileSync(
    'gh',
    ['api', '--method', method, `repos/${repository}/${path}`, '--input', '-'],
    { ...ghExecOptions, input: JSON.stringify(payload) },
  ));
  const pages = path => JSON.parse(gh('api', '--paginate', '--slurp', `repos/${repository}/${path}`));

  function verifyMergedReadback(alreadyMerged) {
    const result = JSON.parse(gh('pr', 'view', ctx.number, '--repo', repository,
      '--json', 'state,headRefOid,mergedAt,mergeCommit'));
    assert.equal(result.headRefOid, ctx.head);
    assert.equal(result.state, 'MERGED');
    assert.ok(result.mergedAt && result.mergeCommit?.oid, 'Merged-state proof missing');
    const verb = alreadyMerged ? 'already merged' : 'merged';
    console.log(`${ctx.app} ${ctx.version}: PR #${ctx.number} ${verb} at ${result.mergeCommit.oid}`);
  }

  function checkClosedOrValidate() {
    const pr = api(`pulls/${ctx.number}`);
    const encoded = api(`contents/Formula/${ctx.app}.rb?ref=${ctx.head}`).content;
    const content = Buffer.from(encoded, 'base64').toString('utf8');
    const files = pages(`pulls/${ctx.number}/files?per_page=100`).flat();
    if (pr.state === 'closed') {
      validateFormulaPr({ ...ctx, pr, files, content });
      assert.ok(pr.merged || pr.merged_at, `Tap PR #${ctx.number} closed without merging`);
      verifyMergedReadback(true);
      return 'merged';
    }
    validateAutoMerge({
      ...ctx, pr, files, content,
      rules: pages('rules/branches/main?per_page=100').flat(),
      repo: JSON.parse(gh('api', `repos/${repository}`)),
      review: JSON.parse(gh('pr', 'view', ctx.number, '--repo', repository,
        '--json', 'reviewDecision,reviewRequests')),
    });
    return 'open';
  }

  return { gh, api, apiJson, verifyMergedReadback, checkClosedOrValidate };
}

async function redispatchSameTree(ctx, client) {
  if (client.checkClosedOrValidate() === 'merged') return 'merged';
  assert.ok(ctx.redispatches < ctx.maxRedispatches,
    `Required tap check was not acquired by hosted runner after ${ctx.redispatches} re-dispatch(es)`);
  const oldCommit = client.api(`git/commits/${ctx.head}`);
  assert.equal(oldCommit.sha, ctx.head);
  assert.match(oldCommit.tree?.sha ?? '', /^[0-9a-f]{40}$/, 'Invalid commit tree SHA');
  assert.equal(oldCommit.parents?.length, 1, 'Expected single-parent automation commit');
  const parentSha = oldCommit.parents[0].sha;
  assert.match(parentSha, /^[0-9a-f]{40}$/, 'Invalid parent commit SHA');
  const branchRef = `heads/automation/${ctx.app}-${ctx.version}`;
  assert.equal(client.api(`git/ref/${branchRef}`).object?.sha, ctx.head, 'Tap branch moved before re-dispatch');

  const prevMs = Date.parse(oldCommit.committer?.date || oldCommit.author?.date || '') || 0;
  const nextDate = new Date(Math.max(Date.now(), prevMs + 1000 * (ctx.redispatches + 1)))
    .toISOString()
    .replace(/\.\d{3}Z$/, 'Z');
  const created = client.apiJson('POST', 'git/commits', {
    message: oldCommit.message || `${ctx.app} ${ctx.version}`,
    tree: oldCommit.tree.sha,
    parents: [parentSha],
    author: {
      name: oldCommit.author?.name || defaultBotName,
      email: oldCommit.author?.email || defaultBotEmail,
      date: nextDate,
    },
    committer: {
      name: oldCommit.committer?.name || defaultBotName,
      email: oldCommit.committer?.email || defaultBotEmail,
      date: nextDate,
    },
  });
  assert.match(created.sha ?? '', /^[0-9a-f]{40}$/, 'Invalid re-dispatched commit SHA');
  assert.notEqual(created.sha, ctx.head, 'Re-dispatched commit SHA did not advance');
  assert.equal(created.tree?.sha, oldCommit.tree.sha, 'Re-dispatched commit tree drifted');

  const updatedRef = client.apiJson('PATCH', `git/refs/${branchRef}`, { sha: created.sha, force: true });
  assert.equal(updatedRef.object?.sha, created.sha, 'Tap branch update did not land expected SHA');

  let synced = false;
  for (let i = 0; i < ctx.syncPollsMax; i += 1) {
    const pr = client.api(`pulls/${ctx.number}`);
    if (pr.head.sha === created.sha) { synced = true; break; }
    assert.equal(pr.head.sha, ctx.head, 'Tap PR head changed unexpectedly during re-dispatch');
    await setTimeout(ctx.syncPollMs);
  }
  assert.ok(synced, `Timed out waiting for tap PR #${ctx.number} to synchronize to ${created.sha}`);
  ctx.head = created.sha;
  ctx.redispatches += 1;
  if (client.checkClosedOrValidate() === 'merged') return 'merged';
  console.log(`Re-dispatched tap checks on verified tree (${ctx.head}, attempt ${ctx.redispatches} of ${ctx.maxRedispatches})`);
  return 'redispatched';
}

function readConfig() {
  const app = process.env.TAP_APP;
  assert.ok(tapApps.includes(app), 'TAP_APP must name a tap product');
  const number = process.env.TAP_PR;
  const head = process.env.TAP_HEAD;
  const version = process.env.TAP_VERSION;
  assert.match(number, /^[1-9][0-9]*$/);
  assert.match(head, /^[0-9a-f]{40}$/);
  const formulaPath = process.argv[2];
  assert.ok(formulaPath, 'Verified formula path is required');
  assert.ok(statSync(formulaPath).size <= maxFormulaBytes, 'Formula file exceeds size bound');
  const pollMs = Number(process.env.TAP_POLL_MS ?? 10000);
  const pollsMax = Number(process.env.TAP_POLLS_MAX ?? 1080);
  const timeoutMs = Number(process.env.TAP_TIMEOUT_MS ?? 90 * 60 * 1000);
  const maxRedispatches = Number(process.env.TAP_MAX_REDISPATCHES ?? 4);
  const syncPollMs = Number(process.env.TAP_SYNC_POLL_MS ?? 1000);
  const syncPollsMax = Number(process.env.TAP_SYNC_POLLS_MAX ?? 15);
  assert.ok(Number.isFinite(pollMs) && pollMs >= 0, 'Invalid TAP_POLL_MS');
  assert.ok(Number.isInteger(pollsMax) && pollsMax >= 1, 'Invalid TAP_POLLS_MAX');
  assert.ok(Number.isFinite(timeoutMs) && timeoutMs > 0, 'Invalid TAP_TIMEOUT_MS');
  assert.ok(Number.isInteger(maxRedispatches) && maxRedispatches >= 0, 'Invalid TAP_MAX_REDISPATCHES');
  assert.ok(Number.isFinite(syncPollMs) && syncPollMs >= 0, 'Invalid TAP_SYNC_POLL_MS');
  assert.ok(Number.isInteger(syncPollsMax) && syncPollsMax >= 1, 'Invalid TAP_SYNC_POLLS_MAX');
  return {
    app, number, head, version, expectedContent: readFileSync(formulaPath, 'utf8'),
    pollMs, pollsMax, timeoutMs, maxRedispatches, syncPollMs, syncPollsMax, redispatches: 0,
  };
}

async function main() {
  const ctx = readConfig();
  const client = createTapClient(ctx);
  if (client.checkClosedOrValidate() === 'merged') return;
  const deadline = Date.now() + ctx.timeoutMs;
  let readyToMerge = false;

  for (let poll = 0; poll < ctx.pollsMax; poll += 1) {
    const currentPr = client.api(`pulls/${ctx.number}`);
    assert.equal(currentPr.head.sha, ctx.head, 'Tap PR head changed while waiting');
    if (currentPr.state === 'closed') {
      assert.equal(client.checkClosedOrValidate(), 'merged');
      return;
    }
    const observed = spawnSync('gh', ['pr', 'checks', ctx.number, '--repo', repository,
      '--required', '--json', 'name,bucket,link'], ghExecOptions);
    assert.ok(observed.status === 0 || observed.status === 8 ||
      (observed.status === 1 && /no (?:required )?checks reported on /.test(observed.stderr)),
      observed.stderr || 'Could not read required checks');
    const checks = observed.stdout.trim() ? JSON.parse(observed.stdout) : [];
    if (checksReady(checks)) { readyToMerge = true; break; }
    const cancelled = cancelledRequiredChecks(checks);
    if (cancelled.length > 0) {
      for (const check of cancelled) {
        const jobId = parseCheckJobId(check.link);
        const job = await readTapPublicJson(client.api, `actions/jobs/${jobId}`);
        const annotations = await readTapPublicJson(client.api, `check-runs/${jobId}/annotations`);
        assert.ok(isUnacquiredRunnerCancellation(job, annotations),
          `Required check was cancelled: ${check.name}`);
      }
      assert.ok(Date.now() < deadline, 'Timed out waiting for required tap checks');
      if (await redispatchSameTree(ctx, client) === 'merged') return;
      await setTimeout(ctx.pollMs);
      continue;
    }
    assert.ok(Date.now() < deadline, 'Timed out waiting for required tap checks');
    console.log('Waiting for macOS and Linux checks on the verified head');
    await setTimeout(ctx.pollMs);
  }
  assert.ok(readyToMerge, 'Timed out waiting for required tap checks');
  if (client.checkClosedOrValidate() === 'merged') return;
  try {
    client.gh('pr', 'merge', ctx.number, '--repo', repository, '--squash', '--match-head-commit', ctx.head);
  } catch (mergeError) {
    if (client.api(`pulls/${ctx.number}`).state === 'closed' && client.checkClosedOrValidate() === 'merged') return;
    throw mergeError;
  }
  client.verifyMergedReadback(false);
}

module.exports = {
  validateAutoMerge,
  checksReady,
  cancelledRequiredChecks,
  parseCheckJobId,
  isUnacquiredRunnerCancellation,
};
if (require.main === module) main().catch(error => { console.error(error); process.exitCode = 1; });
