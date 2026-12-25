// Spec of the broker: node --test broker/aws/lambda/index.spec.mjs
// Fixtures stand in for GitHub, SQS and the lending function; no AWS SDK is loaded.
import test from 'node:test';
import assert from 'node:assert/strict';

const OWNERS = ['example-owner', 'lent-org'];
process.env.OWNERS = OWNERS.join(',');
process.env.LENT_APPS = JSON.stringify({ 'lent-org': 'arn:aws:lambda:us-east-1:222222222222:function:lent-runners-token' });
process.env.HOST_ROLE_NAME = 'runners-host';
const { checkJitRequest, checkRepo, jitBody, callerAllowed, queuedEvent, handler, BadRequest, SWEEP_RUN_STATUSES, pool, deps, lentApps, OPS, sweepDue, LENT_SWEEP_MINUTES } = await import('./index.mjs');

const ok = { repo: 'example-owner/dotfiles', job_id: 42, label: 'self-2vcpu-ubuntu-2404', name: 'gh-job-cli-2c-0123abcd' };

test('a JIT request names one queued local job and a runner that matches its label', () => {
  assert.deepEqual(checkJitRequest(ok), { repo: ok.repo, jobId: 42, label: ok.label, name: ok.name });
  assert.doesNotThrow(() => checkJitRequest({ ...ok, label: 'self-4vcpu-ubuntu-2404-gui', name: 'gh-job-gui-4c-0123abcd' }));
  assert.doesNotThrow(() => checkJitRequest({ ...ok, label: 'self-4vcpu-ubuntu-2404-agent', name: 'gh-job-agent-4c-0123abcd' }));
});

test('the host cannot register runners for other labels, names or owners', () => {
  for (const bad of [
    { label: 'self-2vcpu-ubuntu-2404-arm' },          // the AWS fleet's label
    { label: 'self-hosted' },
    { label: 'self-4vcpu-ubuntu-2404' },              // size differs from the name
    { label: 'self-2vcpu-ubuntu-2404-gui' },          // kind differs from the name
    { label: 'self-2vcpu-ubuntu-2404-agent' },        // kind differs from the name
    { name: 'attacker' },
    { name: 'gh-job-cli-2c-0123abcd/../x' },
    { repo: 'someone-else/repo' },
    { repo: 'example-owner/dotfiles/../x' },
    { job_id: '42' },
    { job_id: -1 },
  ]) {
    assert.throws(() => checkJitRequest({ ...ok, ...bad }), BadRequest, JSON.stringify(bad));
  }
});

test('the work folder is derived from the runner name, not from the caller', () => {
  assert.deepEqual(jitBody(ok.name, ok.label), { name: ok.name, runner_group_id: 1, labels: [ok.label], work_folder: '/w/0123abcd' });
});

test('only the host role may call the function URL', () => {
  const event = (arn) => ({ requestContext: { authorizer: { iam: { userArn: arn } } } });
  assert.equal(callerAllowed(event('arn:aws:sts::111111111111:assumed-role/runners-host/host1')), true);
  assert.equal(callerAllowed(event('arn:aws:sts::111111111111:assumed-role/AWSReservedSSO_AdministratorAccess_x/admin')), false);
  assert.equal(callerAllowed({ requestContext: {} }), false);
});

test('the HTTP handler refuses unknown callers and operations before any GitHub call', async () => {
  const host = { authorizer: { iam: { userArn: 'arn:aws:sts::1:assumed-role/runners-host/host1' } }, http: { method: 'POST' } };
  assert.equal((await handler({ requestContext: { ...host, authorizer: {} }, body: '{}' })).statusCode, 403);
  assert.equal((await handler({ requestContext: host, body: '{"op":"delete-repo"}' })).statusCode, 400);
  assert.equal((await handler({ requestContext: host, body: 'not json' })).statusCode, 400);
  assert.equal((await handler({ requestContext: host, body: JSON.stringify({ op: 'jit', ...ok, label: 'x' }) })).statusCode, 400);
});

test('sweep events have the webhook event shape the host parses', () => {
  const event = queuedEvent({ id: 7, run_id: 3, labels: [ok.label], status: 'queued', head_branch: 'main', created_at: 't' }, ok.repo);
  assert.equal(event.detail.workflow_job.id, 7);
  assert.equal(event.detail.repository.full_name, ok.repo);
});

test('repos outside the served owners are refused', () => {
  assert.throws(() => checkRepo('someone-else/x'), BadRequest);
});

test('sweep covers runs held by a job-level concurrency group', () => {
  // A queued agent job inside a pending run lost its webhook and was never re-enqueued for two days.
  for (const status of ['queued', 'in_progress', 'pending', 'waiting', 'requested']) assert.ok(SWEEP_RUN_STATUSES.includes(status), status);
});

test('pool visits every item once and bounds concurrency', async () => {
  const seen = []; let active = 0, peak = 0;
  await pool([...Array(20).keys()], 8, async x => {
    active++; peak = Math.max(peak, active);
    await new Promise(r => setTimeout(r, 5));
    seen.push(x); active--;
  });
  assert.deepEqual(seen.sort((a, b) => a - b), [...Array(20).keys()]);
  assert.ok(peak <= 8 && peak > 1, String(peak));
  await pool([], 8, async () => assert.fail());
});

// GitHub stand-in: answers by path; records the token and conditional header of every call.
function fakeGitHub(routes) {
  const calls = [];
  globalThis.fetch = async (url, init) => {
    const path = url.replace('https://api.github.com', '');
    calls.push({ path, auth: init.headers.authorization, etag: init.headers['if-none-match'] });
    const route = routes(path, init.headers['if-none-match']);
    if (route === 304) return new Response(null, { status: 304 });
    if (!route) return new Response('{}', { status: 404 });
    return new Response(JSON.stringify(route.body), { status: 200, headers: route.etag ? { etag: route.etag } : {} });
  };
  return calls;
}

test('a lent owner uses the lent App, never this one', async () => {
  assert.match(lentApps()['lent-org'], /^arn:aws:lambda:us-east-1:222222222222:function:lent-runners-token$/);
  const asked = [];
  deps.invoke = async (arn, request) => { asked.push({ arn, request }); return { token: 'lent' }; };
  const calls = fakeGitHub((path) => path.endsWith('/actions/jobs/7') ? { body: { status: 'queued' } } : null);
  // This App's key is in SSM and the spec has no AWS SDK: reaching it would throw.
  const out = await OPS.jobs({ repo: 'lent-org/ci', job_ids: [7] });
  assert.deepEqual(out, { jobs: { 7: 'queued' } });
  assert.deepEqual(asked, [{ arn: lentApps()['lent-org'], request: { repo: 'lent-org/ci', permissions: { actions: 'read' } } }]);
  assert.ok(calls.every(c => c.auth === 'Bearer lent'));
});

test('stale jobs: only a completed or superseding run invalidates a queued job', async () => {
  deps.invoke = async () => ({ token: 'lent' });
  const calls = fakeGitHub(path => {
    const id = Number(path.split('/').at(-1));
    if (path.includes('/jobs/')) return { body: {
      status: id === 7 ? 'in_progress' : 'queued', run_id: id <= 2 ? 46060757275 : id,
      run_attempt: id === 5 ? undefined : 1, created_at: '2026-11-27T00:00:00Z',
    } };
    if (id === 6) return null;
    return { body: { status: id === 46060757275 ? 'completed' : 'queued', run_attempt: id === 3 ? 1 : 2 } };
  });
  const out = await OPS.jobs({ repo: 'lent-org/app', job_ids: [1, 2, 3, 4, 5, 6, 7] });
  assert.deepEqual(out.jobs, { 1: 'gone', 2: 'gone', 3: 'queued', 4: 'gone', 5: 'queued', 6: 'queued', 7: 'in_progress' });
  assert.equal(calls.filter(call => call.path.endsWith('/runs/46060757275')).length, 1);
  assert.ok(!calls.some(call => call.path.endsWith('/runs/7')));
});

test('unknown parent attempts defer JIT without discarding queued jobs', async () => {
  deps.invoke = async () => ({ token: 'lent' });
  for (const parent of [null, { body: { status: 'queued' } }, { body: { status: 'queued', run_attempt: 1 } }]) {
    const calls = fakeGitHub(path => path.includes('/jobs/')
      ? { body: { status: 'queued', labels: [ok.label], run_id: 42, run_attempt: 2 } } : parent);
    const request = { ...ok, repo: 'lent-org/app', retry: true };
    await assert.rejects(OPS.jit(request), /parent attempt unavailable/);
    assert.deepEqual((await OPS.jobs({ repo: request.repo, job_ids: [42] })).jobs, { 42: 'queued' });
    assert.ok(!calls.some(call => call.path.includes('generate-jitconfig')));
  }
});

test('old and retried JITs reject closed attempts before registration without polling every new run', async () => {
  deps.invoke = async () => ({ token: 'lent' });
  const request = { ...ok, repo: 'lent-org/app' };
  for (const [age, retry, status, attempt, rejected] of [
    [120000, false, 'completed', 1, true], [0, true, 'completed', 1, true],
    [120000, false, 'queued', 2, true], [0, true, 'queued', 2, true],
    [119999, false, 'queued', 1, false], [120000, true, 'queued', 1, false],
  ]) {
    const now = deps.now;
    deps.now = () => Date.parse('2026-12-12T10:00:00Z') + age;
    const calls = fakeGitHub(path => {
      if (path.endsWith('/jobs/42')) return { body: { status: 'queued', labels: [ok.label], run_id: 46060757275,
        run_attempt: 1, created_at: '2026-12-12T10:00:00Z' } };
      if (path.endsWith('/runs/46060757275')) return { body: { status, run_attempt: attempt } };
      throw new Error('registration reached');
    });
    try {
      await assert.rejects(OPS.jit({ ...request, retry }), rejected
        ? error => error instanceof BadRequest && error.status === 409 && /closed attempt/.test(error.message)
        : /registration reached/);
    } finally { deps.now = now; }
    assert.equal(calls.some(call => call.path.includes('/runs/')), retry || age >= 120000);
    assert.equal(calls.some(call => call.path.includes('generate-jitconfig')), !rejected);
  }
});

test('sweep retries only failed batch entries, continues other batches and reports permanent loss', async () => {
  const original = { sendBatch: deps.sendBatch, sleep: deps.sleep };
  deps.sleep = async () => {};
  try {
    for (const permanent of [false, true]) {
      const sent = [];
      deps.sendBatch = async entries => {
        sent.push(entries.map(entry => Number(entry.MessageBody)));
        const failed = entries.filter(entry => entry.Id === '3' && (permanent || sent.length === 1));
        return { Successful: entries.filter(entry => !failed.includes(entry)), Failed: failed };
      };
      const result = deps.enqueue(Array.from({ length: 11 }, (_, index) => index));
      if (permanent) await assert.rejects(result, /1\/11 messages unacknowledged/);
      else await result;
      assert.deepEqual(sent.slice(1), permanent ? [[3], [3], [10]] : [[3], [10]]);
    }
  } finally { Object.assign(deps, original); }
});

test('a full stale-job batch checks jobs and distinct runs with bounded concurrency', async () => {
  deps.invoke = async () => ({ token: 'lent' });
  let active = 0, peak = 0;
  globalThis.fetch = async url => {
    peak = Math.max(peak, ++active);
    await new Promise(resolve => setImmediate(resolve));
    active--;
    return Response.json({ status: 'queued', run_id: Number(url.split('/').at(-1)) });
  };
  const result = await OPS.jobs({ repo: 'lent-org/app', job_ids: Array.from({ length: 50 }, (_, index) => index + 1) });
  assert.equal(Object.keys(result.jobs).length, 50);
  assert.ok(peak > 1 && peak <= 8);
});

test('a refused loan fails the request instead of falling back to another App', async () => {
  deps.invoke = async () => ({ error: 'repository is not served' });
  await assert.rejects(OPS.jobs({ repo: 'lent-org/ci', job_ids: [7] }), /not lent/);
  // 403, not 502: the host drops the job instead of asking again every second.
  await assert.rejects(OPS.jobs({ repo: 'lent-org/ci', job_ids: [7] }), (e) => e instanceof BadRequest && e.status === 403);
});

test('lent owners are swept once every few hours, by one rate(3 minutes) invocation', () => {
  // Every listing is an api.request in the owner's audit log; their jobs arrive forwarded.
  assert.equal(LENT_SWEEP_MINUTES, 180);
  let hits = 0;
  const start = Date.parse('2026-11-17T00:01:00Z');
  for (let t = start; t < start + 24 * 3600e3; t += 180e3) if (sweepDue('lent-org', new Date(t).toISOString())) hits++;
  assert.equal(hits, 24 * 60 / LENT_SWEEP_MINUTES);
  assert.equal(sweepDue('lent-org', '2026-11-17T01:01:00Z'), false);
  assert.equal(sweepDue('lent-org', undefined), false);
  // This App's owners are swept by every invocation.
  assert.equal(sweepDue('example-owner', '2026-11-17T01:01:00Z'), true);
  assert.equal(sweepDue('example-owner', undefined), true);
});

test('a sweep outside the lent window never asks the lent App or lists its runs', async () => {
  const asked = [];
  deps.invoke = async (arn) => { asked.push(arn); return { token: 'lent' }; };
  deps.enqueue = async () => {};
  const calls = fakeGitHub(() => null);
  process.env.OWNERS = 'lent-org';
  try {
    // this App's own installations need its key (SSM); with the lent owner only, none is listed.
    await handler({ source: 'aws.events', time: '2026-11-17T01:01:00Z' }).catch(() => {});
    assert.deepEqual(asked, []);
    // In the window the lent App is asked (then this App's key, absent here, stops the sweep).
    await handler({ source: 'aws.events', time: '2026-11-17T03:01:00Z' }).catch(() => {});
  } finally { process.env.OWNERS = OWNERS.join(','); }
  assert.deepEqual(asked, [lentApps()['lent-org']]);
  assert.ok(calls.every(c => !c.path.includes('/actions/runs')), JSON.stringify(calls));
});

test("a lent owner's failed loan does not stop the sweep of the other owners", async () => {
  deps.invoke = async () => { throw new Error('422 Unprocessable Entity'); };
  const enqueued = [];
  deps.enqueue = async (events) => { enqueued.push(events); };
  fakeGitHub(() => null);
  process.env.OWNERS = 'lent-org';
  const errors = [];
  const original = console.error;
  console.error = (line) => errors.push(line);
  let result;
  try {
    // With the lent owner only, this App has no installation to list, so no SSM key is needed after the loan.
    result = await handler({ source: 'aws.events', time: '2026-11-17T03:01:00Z' }).catch(e => e);
  } finally { process.env.OWNERS = OWNERS.join(','); console.error = original; }
  assert.ok(errors.some(l => l.includes('"sweep_error"') && l.includes('lent-org')), JSON.stringify(errors));
  assert.ok(!(result instanceof Error) || !/422/.test(result.message), String(result?.message));
});

// Runs fn with the given environment variables, then restores them.
async function withEnv(vars, fn) {
  const before = Object.fromEntries(Object.keys(vars).map(name => [name, process.env[name]]));
  Object.assign(process.env, vars);
  try { return await fn(); } finally {
    for (const [name, value] of Object.entries(before)) {
      if (value === undefined) delete process.env[name]; else process.env[name] = value;
    }
  }
}

test('an owner with its own interval is swept once per interval, whichever App serves it', async () => {
  await withEnv({ SWEEP_INTERVAL_MINUTES: JSON.stringify({ 'example-owner': 60, 'lent-org': 3 }) }, () => {
    const start = Date.parse('2026-11-17T00:02:00Z');
    const hits = { 'example-owner': 0, 'lent-org': 0 };
    for (let t = start; t < start + 24 * 3600e3; t += 180e3) {
      for (const owner of OWNERS) if (sweepDue(owner, new Date(t).toISOString())) hits[owner]++;
    }
    assert.deepEqual(hits, { 'example-owner': 24, 'lent-org': 480 });
  });
});

test('an owner in the allow-list is served only for its listed repositories', async () => {
  await withEnv({ REPOSITORIES: JSON.stringify({ 'lent-org': ['ci'] }) }, async () => {
    assert.equal(checkRepo('lent-org/ci'), 'lent-org/ci');
    assert.equal(checkRepo('example-owner/anything'), 'example-owner/anything');
    let asked = 0;
    deps.invoke = async () => { asked++; return { token: 'lent' }; };
    const calls = fakeGitHub(() => null);
    const repo = 'lent-org/app';
    for (const [op, request] of Object.entries({
      jit: { ...ok, repo }, runner: { repo, runner_id: 1 }, release: { repo, runner_id: 1 }, jobs: { repo, job_ids: [1] },
    })) {
      await assert.rejects(async () => OPS[op](request), e => e instanceof BadRequest && e.status === 403, op);
    }
    assert.equal(asked, 0);
    assert.deepEqual(calls, []);
  });
});

// GitHub stand-in for a sweep: each installation reaches every repository in `repos`, and each repository has
// one run with one job queued long ago. Records the request bodies of the installation tokens.
function fakeSweep(installations, repos) {
  const tokens = [], listed = new Set();
  globalThis.fetch = async (url, init) => {
    const { pathname } = new URL(url);
    if (pathname === '/app/installations') return Response.json(installations.map((login, id) => ({ id: id + 1, account: { login } })));
    if (pathname.endsWith('/access_tokens')) {
      const owner = installations[Number(pathname.split('/')[3]) - 1];
      tokens.push({ owner, ...JSON.parse(init.body) });
      return Response.json({ token: owner });
    }
    if (pathname === '/installation/repositories') {
      const owner = init.headers.authorization.replace('Bearer ', '');
      return Response.json({ repositories: repos.filter(r => r.startsWith(`${owner}/`)).map(r => ({ full_name: r, owner: { login: owner } })) });
    }
    const [, , owner, name] = pathname.split('/');
    listed.add(`${owner}/${name}`);
    if (pathname.endsWith('/actions/runs')) return Response.json({ workflow_runs: url.includes('status=queued') ? [{ id: 1, head_branch: 'main' }] : [] });
    return Response.json({ jobs: [{ id: 1, run_id: 1, status: 'queued', labels: [ok.label], created_at: '2026-01-01T00:00:00Z' }] });
  };
  return { tokens, listed };
}

test('the sweep lists, asks tokens for and enqueues only due owners and allowed repositories', async () => {
  const { generateKeyPairSync } = await import('node:crypto');
  const key = generateKeyPairSync('rsa', { modulusLength: 2048, privateKeyEncoding: { type: 'pkcs8', format: 'pem' }, publicKeyEncoding: { type: 'spki', format: 'pem' } }).privateKey;
  const original = { ...deps };
  deps.appCredentials = async () => ({ id: '1', key });
  deps.invoke = async () => ({ token: 'lent-org' });
  let enqueued;
  deps.enqueue = async (events) => { enqueued = events.map(e => e.detail.repository.full_name).sort(); };
  const repos = ['example-owner/app', 'example-owner/other', 'second-owner/any', 'lent-org/ci', 'lent-org/other'];
  const run = async (time) => {
    const github = fakeSweep(['example-owner', 'second-owner', 'stranger'], repos);
    await handler({ source: 'aws.events', time });
    assert.deepEqual([...github.listed].sort(), enqueued);
    return github.tokens;
  };
  const read = { actions: 'read', metadata: 'read' };
  try {
    await withEnv({ OWNERS: 'example-owner,second-owner,lent-org' }, async () => {
      // No new variable: the token requests and repositories of earlier releases.
      assert.deepEqual(await run('2026-11-17T01:01:00Z'), [{ owner: 'example-owner', permissions: read }, { owner: 'second-owner', permissions: read }]);
      assert.deepEqual(enqueued, ['example-owner/app', 'example-owner/other', 'second-owner/any']);

      await withEnv({
        REPOSITORIES: JSON.stringify({ 'example-owner': ['app'], 'lent-org': ['ci'] }),
        SWEEP_INTERVAL_MINUTES: JSON.stringify({ 'example-owner': 180, 'lent-org': 3 }),
      }, async () => {
        assert.deepEqual(await run('2026-11-17T01:01:00Z'), [{ owner: 'second-owner', permissions: read }]);
        assert.deepEqual(enqueued, ['lent-org/ci', 'second-owner/any']);
        assert.deepEqual(await run('2026-11-17T03:01:00Z'), [{ owner: 'example-owner', repositories: ['app'], permissions: read }, { owner: 'second-owner', permissions: read }]);
        assert.deepEqual(enqueued, ['example-owner/app', 'lent-org/ci', 'second-owner/any']);
      });
    });
  } finally { Object.assign(deps, original); }
});
