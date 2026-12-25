const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
  validateAutoMerge,
  checksReady,
  cancelledRequiredChecks,
  parseCheckJobId,
  isUnacquiredRunnerCancellation,
} = require('./auto-merge.cjs');
const { tapApps } = require('./apps.cjs');

function fixture(app = 'ledger') {
  return {
    app,
    pr: { state: 'open', draft: false,
      base: { ref: 'main', repo: { full_name: 'tkersey/homebrew-tap' } },
      head: { ref: `automation/${app}-1.8.1`, sha: 'a'.repeat(40), repo: { full_name: 'tkersey/homebrew-tap' } } },
    files: [{ filename: `Formula/${app}.rb`, status: 'modified' }],
    content: 'verified formula', expectedContent: 'verified formula', head: 'a'.repeat(40), version: '1.8.1',
    rules: [
      { type: 'pull_request', parameters: { required_review_thread_resolution: true } },
      { type: 'required_status_checks', parameters: { required_status_checks:
        ['test-bot (macos-latest)', 'test-bot (ubuntu-latest)']
          .map(context => ({ context, integration_id: 15368 })) } },
    ],
    repo: { allow_squash_merge: true },
    review: { reviewDecision: '', reviewRequests: [] },
  };
}

test('admits only the exact verified formula PR under both platform requirements', () => {
  for (const app of tapApps) assert.doesNotThrow(() => validateAutoMerge(fixture(app)));
});

test('a product cannot merge another product\'s formula or branch', () => {
  for (const change of [
    f => { f.app = 'seq'; },
    f => { f.app = 'siwc'; },
    f => { f.files[0].filename = 'Formula/seq.rb'; f.pr.head.ref = 'automation/seq-1.8.1'; },
  ]) {
    const f = fixture(); change(f); assert.throws(() => validateAutoMerge(f));
  }
});

test('head drift, unrelated changes, forks and different formula bytes fail closed', () => {
  for (const change of [
    f => { f.pr.head.sha = 'b'.repeat(40); },
    f => { f.pr.head.repo.full_name = 'other/homebrew-tap'; },
    f => { f.pr.base.ref = 'other'; },
    f => { f.pr.head.ref = 'human-change'; },
    f => { f.pr.draft = true; },
    f => { f.pr.state = 'closed'; },
    f => { f.files.push({ filename: 'README.md', status: 'modified' }); },
    f => { f.files[0].filename = 'Formula/seq.rb'; },
    f => { f.files[0].status = 'renamed'; },
    f => { f.content += '\nunverified change'; },
  ]) {
    const f = fixture(); change(f); assert.throws(() => validateAutoMerge(f));
  }
});

test('missing requirements, spoofed check providers and review intervention block auto-merge', () => {
  for (const change of [
    f => { f.rules[1].parameters.required_status_checks.pop(); },
    f => { f.rules[1].parameters.required_status_checks.shift(); },
    f => { f.rules[1].parameters.required_status_checks[0].integration_id = -1; },
    f => { f.rules = []; },
    f => { f.rules[0].parameters.required_review_thread_resolution = false; },
    f => { f.repo.allow_squash_merge = false; },
    f => { f.review.reviewDecision = 'CHANGES_REQUESTED'; },
    f => { f.review.reviewRequests = [{ login: 'reviewer' }]; },
  ]) {
    const f = fixture(); change(f); assert.throws(() => validateAutoMerge(f));
  }
});

test('both required checks must pass; missing, pending, cancelled, failed or skipped checks do not admit merging', () => {
  const checks = ['test-bot (macos-latest)', 'test-bot (ubuntu-latest)'].map(name =>
    ({ name, bucket: 'pass' }));
  assert.equal(checksReady(checks), true);
  assert.equal(checksReady([]), false);
  assert.equal(checksReady(checks.slice(0, 1)), false);
  assert.equal(checksReady(checks.map(c => ({ ...c, bucket: 'pending' }))), false);
  assert.equal(checksReady([checks[0], { ...checks[1], bucket: 'cancel' }]), false);
  for (const bucket of ['fail', 'skipping', 'unknown']) {
    assert.throws(() => checksReady([checks[0], { ...checks[1], bucket }]));
  }
  assert.throws(() => checksReady([...checks, checks[0]]));
});

test('cancelled check classifier distinguishes settled unacquired cancellations from pending or human cancellations', () => {
  const macCancel = {
    name: 'test-bot (macos-latest)',
    bucket: 'cancel',
    link: 'https://github.com/tkersey/homebrew-tap/actions/runs/51217013449/job/987654321',
  };
  const linuxPass = { name: 'test-bot (ubuntu-latest)', bucket: 'pass' };
  const linuxPending = { name: 'test-bot (ubuntu-latest)', bucket: 'pending' };

  assert.deepEqual(cancelledRequiredChecks([macCancel, linuxPending]), []);
  assert.deepEqual(cancelledRequiredChecks([macCancel]), []);
  assert.deepEqual(cancelledRequiredChecks([macCancel, linuxPass]), [macCancel]);
  assert.equal(parseCheckJobId(macCancel.link), '987654321');
  assert.equal(parseCheckJobId('https://github.com/tkersey/homebrew-tap/runs/12345?check_suite_focus=true'), '12345');
  assert.throws(() => parseCheckJobId('https://github.com/tkersey/homebrew-tap/pull/81'));

  const unacquiredAnn = [{ message: 'The job was not acquired by Runner of type hosted even after multiple attempts' }];
  assert.equal(isUnacquiredRunnerCancellation(
    { conclusion: 'cancelled', steps: [], runner_name: '' },
    unacquiredAnn,
  ), true);
  assert.equal(isUnacquiredRunnerCancellation(
    { conclusion: 'cancelled', steps: [{}], runner_name: 'MacCloud' },
    unacquiredAnn,
  ), false);
  assert.equal(isUnacquiredRunnerCancellation(
    { conclusion: 'cancelled', steps: [], runner_name: '' },
    [{ message: 'Canceled by user' }],
  ), false);
});

test('CLI merges only the revalidated head and requires terminal merged readback', () => {
  const { mkdtempSync, writeFileSync, existsSync, rmSync } = require('node:fs');
  const { tmpdir } = require('node:os');
  const { join, resolve } = require('node:path');
  const { spawnSync } = require('node:child_process');
  for (const [app, scenario] of [['ledger', 'success'], ['seq', 'success'], ['ledger', 'head-drift'],
    ['seq', 'unmerged'], ['ledger', 'no-checks'], ['seq', 'no-required-checks'],
    ['siwc', 'success'], ['cas', 'unsupported'], ['lift', 'unsupported'], ['memory-note', 'unsupported']]) {
    const dir = mkdtempSync(join(tmpdir(), 'tap-merge-test-'));
    try {
      writeFileSync(join(dir, 'fixture.json'), JSON.stringify(fixture(app)));
      writeFileSync(join(dir, 'formula.rb'), 'verified formula');
      writeFileSync(join(dir, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs');
const f = JSON.parse(fs.readFileSync(process.env.FIXTURE, 'utf8'));
const a = process.argv.slice(2);
const out = v => console.log(JSON.stringify(v));
const countFile = process.env.FIXTURE + '.count';
if (a[0] === 'api') {
  const path = a.at(-1);
  if (path.includes('/contents/')) out({content: Buffer.from(f.content).toString('base64')});
  else if (path.includes('/files?')) out([f.files]);
  else if (path.includes('/rules/')) out([f.rules]);
  else if (path.endsWith('/pulls/81')) {
    const count = fs.existsSync(countFile) ? Number(fs.readFileSync(countFile)) + 1 : 1;
    fs.writeFileSync(countFile, String(count));
    if (process.env.SCENARIO === 'head-drift' && count >= 3) f.pr.head.sha = 'b'.repeat(40);
    out(f.pr);
  } else if (path === 'repos/tkersey/homebrew-tap') out(f.repo);
  else throw Error('Unexpected API call ' + path);
} else if (a[1] === 'checks') {
  if (process.env.SCENARIO.startsWith('no-') && !fs.existsSync(countFile + '.checks')) {
    fs.writeFileSync(countFile + '.checks', 'seen');
    console.error(process.env.SCENARIO === 'no-checks' ? "no checks reported on the 'branch' branch" : "no required checks reported on the 'branch' branch");
    process.exit(1);
  }
  out(['test-bot (macos-latest)', 'test-bot (ubuntu-latest)'].map(name => ({name,bucket:'pass'})));
} else if (a[1] === 'merge') {
  require('node:assert/strict').deepEqual(a, ['pr','merge','81','--repo','tkersey/homebrew-tap','--squash','--match-head-commit',f.head]);
  fs.writeFileSync(process.env.FIXTURE + '.merged', 'yes');
} else if (a.at(-1) === 'reviewDecision,reviewRequests') out(f.review);
else if (a.at(-1) === 'state,headRefOid,mergedAt,mergeCommit') {
  out({state:process.env.SCENARIO === 'unmerged' ? 'OPEN' : 'MERGED',headRefOid:f.head,mergedAt:'2026-11-14T00:00:00Z',mergeCommit:{oid:'c'.repeat(40)}});
} else throw Error('Unexpected gh call ' + a.join(' '));
`, { mode: 0o755 });
      const child = spawnSync(process.execPath, [resolve(__dirname, 'auto-merge.cjs'), join(dir, 'formula.rb')], {
        encoding: 'utf8', timeout: 15000,
        env: { ...process.env, PATH: dir + ':' + process.env.PATH, FIXTURE: join(dir, 'fixture.json'),
          SCENARIO: scenario, TAP_APP: app, TAP_PR: '81', TAP_HEAD: 'a'.repeat(40), TAP_VERSION: '1.8.1' },
      });
      assert.equal(child.status, ['head-drift', 'unmerged', 'unsupported'].includes(scenario) ? 1 : 0, child.stderr);
      assert.equal(existsSync(join(dir, 'fixture.json.merged')), !['head-drift', 'unsupported'].includes(scenario));
    } finally { rmSync(dir, { recursive: true, force: true }); }
  }
});

test('CLI handles already-merged PRs, closed-unmerged PRs, and active fresh-head unacquired runner re-dispatch', async () => {
  const { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } = require('node:fs');
  const http = require('node:http');
  const { tmpdir } = require('node:os');
  const { join, resolve } = require('node:path');
  const { spawn } = require('node:child_process');

  function runCliAsync(dir, envOverrides) {
    return new Promise((resolvePromise, rejectPromise) => {
      const child = spawn(process.execPath, [resolve(__dirname, 'auto-merge.cjs'), join(dir, 'formula.rb')], {
        env: {
          ...process.env,
          PATH: dir + ':' + process.env.PATH,
          TAP_POLL_MS: '10',
          TAP_SYNC_POLL_MS: '5',
          TAP_DISABLE_PUBLIC_FALLBACK: '1',
          ...envOverrides,
        },
      });
      let stdout = '';
      let stderr = '';
      child.stdout.on('data', chunk => { stdout += chunk; });
      child.stderr.on('data', chunk => { stderr += chunk; });
      child.on('error', rejectPromise);
      child.on('close', status => resolvePromise({ status, stdout, stderr }));
    });
  }

  for (const scenario of [
    'already-merged-at-entry',
    'merged-while-waiting',
    'closed-unmerged',
    'unacquired-redispatch-403-fallback',
    'human-cancelled',
    'redispatch-cap',
  ]) {
    const dir = mkdtempSync(join(tmpdir(), 'tap-merge-adv-'));
    const server = http.createServer((req, res) => {
      if (req.url === '/repos/tkersey/homebrew-tap/actions/jobs/555') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          id: 555,
          conclusion: 'cancelled',
          steps: scenario === 'human-cancelled' ? [{ name: 'Set up job' }] : [],
          runner_name: scenario === 'human-cancelled' ? 'GitHub Actions 9' : '',
        }));
        return;
      }
      if (req.url === '/repos/tkersey/homebrew-tap/check-runs/555/annotations') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(
          scenario === 'human-cancelled'
            ? [{ message: 'The operation was canceled.' }]
            : [{ message: 'The job was not acquired by Runner of type hosted even after multiple attempts' }],
        ));
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise(r => server.listen(0, '127.0.0.1', r));
    const port = server.address().port;

    try {
      const state = {
        ...fixture('seq'),
        treeSha: 't'.replace(/t/g, '1').repeat(40),
        parentSha: '2'.repeat(40),
        branchSha: 'a'.repeat(40),
        pullsCalls: 0,
        checksCalls: 0,
        commitsCreated: [],
        pendingRefSha: null,
        syncCountdown: 0,
        mergedCalled: false,
      };
      if (scenario === 'already-merged-at-entry') {
        state.pr.state = 'closed';
        state.pr.merged = true;
        state.pr.merged_at = '2026-12-25T00:00:00Z';
      } else if (scenario === 'closed-unmerged') {
        state.pr.state = 'closed';
        state.pr.merged = false;
        state.pr.merged_at = null;
      }
      const statePath = join(dir, 'state.json');
      writeFileSync(statePath, JSON.stringify(state));
      writeFileSync(join(dir, 'formula.rb'), 'verified formula');
      writeFileSync(join(dir, 'gh'), `#!/usr/bin/env node
const fs = require('node:fs');
const s = JSON.parse(fs.readFileSync(process.env.STATE_FILE, 'utf8'));
const save = () => fs.writeFileSync(process.env.STATE_FILE, JSON.stringify(s));
const a = process.argv.slice(2);
const out = v => console.log(JSON.stringify(v));
const scenario = process.env.SCENARIO;

if (a[0] === 'api') {
  const methodIdx = a.indexOf('--method');
  const method = methodIdx === -1 ? 'GET' : a[methodIdx + 1];
  const path = a.find(arg => arg.startsWith('repos/'));
  if (method === 'POST' && path === 'repos/tkersey/homebrew-tap/git/commits') {
    const body = JSON.parse(fs.readFileSync(0, 'utf8'));
    const nextChar = String(3 + s.commitsCreated.length);
    const sha = nextChar.repeat(40);
    s.commitsCreated.push({ sha, body });
    save();
    out({ sha, tree: { sha: body.tree } });
  } else if (method === 'PATCH' && path === 'repos/tkersey/homebrew-tap/git/refs/heads/automation/seq-1.8.1') {
    const body = JSON.parse(fs.readFileSync(0, 'utf8'));
    if (body.force !== true) throw new Error('Expected force=true on automation ref update');
    s.branchSha = body.sha;
    s.pendingRefSha = body.sha;
    s.syncCountdown = 1;
    save();
    out({ object: { sha: body.sha } });
  } else if (path.includes('/contents/Formula/seq.rb?ref=')) {
    out({ content: Buffer.from(s.content).toString('base64') });
  } else if (path.includes('/files?')) {
    out([s.files]);
  } else if (path.includes('/rules/')) {
    out([s.rules]);
  } else if (path.endsWith('/pulls/81')) {
    s.pullsCalls += 1;
    if (s.pendingRefSha) {
      if (s.syncCountdown > 0) {
        s.syncCountdown -= 1;
      } else {
        s.pr.head.sha = s.pendingRefSha;
        s.head = s.pendingRefSha;
        s.pendingRefSha = null;
      }
    }
    if (scenario === 'merged-while-waiting' && s.pullsCalls >= 3) {
      s.pr.state = 'closed';
      s.pr.merged = true;
      s.pr.merged_at = '2026-12-25T00:05:00Z';
    }
    save();
    out(s.pr);
  } else if (path === 'repos/tkersey/homebrew-tap') {
    out(s.repo);
  } else if (path.includes('/git/commits/')) {
    const sha = path.split('/').at(-1);
    out({
      sha,
      message: 'seq 1.8.1',
      tree: { sha: s.treeSha },
      parents: [{ sha: s.parentSha }],
      author: { name: 'bot', email: 'bot@example.com', date: '2026-12-25T00:00:00Z' },
      committer: { name: 'bot', email: 'bot@example.com', date: '2026-12-25T00:00:00Z' },
    });
  } else if (path === 'repos/tkersey/homebrew-tap/git/ref/heads/automation/seq-1.8.1') {
    out({ object: { sha: s.branchSha } });
  } else if (path.includes('/actions/jobs/') || path.includes('/check-runs/')) {
    console.error('HTTP 403: Resource not accessible by personal access token');
    process.exit(1);
  } else {
    throw new Error('Unexpected API call: ' + method + ' ' + path);
  }
} else if (a[1] === 'checks') {
  s.checksCalls += 1;
  save();
  if (scenario === 'merged-while-waiting') {
    out([
      { name: 'test-bot (macos-latest)', bucket: 'pending' },
      { name: 'test-bot (ubuntu-latest)', bucket: 'pass' },
    ]);
  } else if (scenario === 'unacquired-redispatch-403-fallback' && s.commitsCreated.length === 0) {
    out([
      { name: 'test-bot (macos-latest)', bucket: 'cancel', link: 'https://github.com/tkersey/homebrew-tap/actions/runs/500/job/555' },
      { name: 'test-bot (ubuntu-latest)', bucket: 'pass', link: 'https://github.com/tkersey/homebrew-tap/actions/runs/500/job/556' },
    ]);
  } else if (scenario === 'human-cancelled' || scenario === 'redispatch-cap') {
    out([
      { name: 'test-bot (macos-latest)', bucket: 'cancel', link: 'https://github.com/tkersey/homebrew-tap/actions/runs/500/job/555' },
      { name: 'test-bot (ubuntu-latest)', bucket: 'pass', link: 'https://github.com/tkersey/homebrew-tap/actions/runs/500/job/556' },
    ]);
  } else {
    out(['test-bot (macos-latest)', 'test-bot (ubuntu-latest)'].map(name => ({ name, bucket: 'pass' })));
  }
} else if (a[1] === 'merge') {
  require('node:assert/strict').deepEqual(a, [
    'pr', 'merge', '81', '--repo', 'tkersey/homebrew-tap', '--squash', '--match-head-commit', s.pr.head.sha,
  ]);
  s.mergedCalled = true;
  save();
} else if (a.at(-1) === 'reviewDecision,reviewRequests') {
  out(s.review);
} else if (a.at(-1) === 'state,headRefOid,mergedAt,mergeCommit') {
  out({
    state: 'MERGED',
    headRefOid: s.pr.head.sha,
    mergedAt: '2026-12-25T00:05:00Z',
    mergeCommit: { oid: 'f'.repeat(40) },
  });
} else {
  throw new Error('Unexpected gh call ' + a.join(' '));
}
`, { mode: 0o755 });

      const result = await runCliAsync(dir, {
        STATE_FILE: statePath,
        SCENARIO: scenario,
        TAP_APP: 'seq',
        TAP_PR: '81',
        TAP_HEAD: 'a'.repeat(40),
        TAP_VERSION: '1.8.1',
        TAP_MAX_REDISPATCHES: scenario === 'redispatch-cap' ? '2' : '4',
        TAP_DISABLE_PUBLIC_FALLBACK: '0',
        TAP_PUBLIC_API_BASE: `http://127.0.0.1:${port}`,
      });
      const finalState = JSON.parse(readFileSync(statePath, 'utf8'));

      if (scenario === 'already-merged-at-entry' || scenario === 'merged-while-waiting') {
        assert.equal(result.status, 0, result.stderr);
        assert.equal(finalState.mergedCalled, false);
        assert.match(result.stdout, /already merged at f{40}/);
      } else if (scenario === 'closed-unmerged') {
        assert.equal(result.status, 1);
        assert.match(result.stderr, /closed without merging/);
        assert.equal(finalState.mergedCalled, false);
      } else if (scenario === 'unacquired-redispatch-403-fallback') {
        assert.equal(result.status, 0, result.stderr);
        assert.equal(finalState.commitsCreated.length, 1);
        assert.equal(finalState.commitsCreated[0].body.tree, finalState.treeSha);
        assert.deepEqual(finalState.commitsCreated[0].body.parents, [finalState.parentSha]);
        assert.equal(finalState.pr.head.sha, '3'.repeat(40));
        assert.equal(finalState.mergedCalled, true);
      } else if (scenario === 'human-cancelled') {
        assert.equal(result.status, 1);
        assert.match(result.stderr, /Required check was cancelled: test-bot \(macos-latest\)/);
        assert.equal(finalState.commitsCreated.length, 0);
        assert.equal(finalState.mergedCalled, false);
      } else if (scenario === 'redispatch-cap') {
        assert.equal(result.status, 1);
        assert.match(result.stderr, /not acquired by hosted runner after 2 re-dispatch/);
        assert.equal(finalState.commitsCreated.length, 2);
        assert.equal(finalState.mergedCalled, false);
      }
    } finally {
      await new Promise(r => server.close(r));
      rmSync(dir, { recursive: true, force: true });
    }
  }
});
