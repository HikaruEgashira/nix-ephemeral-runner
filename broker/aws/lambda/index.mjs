// Broker: the only GitHub credential path of a runner host.
//
// The host holds no GitHub token. It signs requests with a non-exportable TPM key
// through IAM Roles Anywhere and may only ask this function to perform a few
// narrow operations, each validated against GitHub before it runs:
//
//   jit      register one JIT runner for a job that is queued right now with a host label
//   runner   read the status of a runner this broker registered (name <unit prefix>-*)
//   release  delete a runner this broker registered
//   jobs     read the status of a few jobs (to drop jobs that are no longer queued)
//
// A scheduled sweep re-enqueues queued jobs whose webhook was lost, so the host's
// SQS queue is the only signal it needs.
//
// Owners in LENT_APPS use another AWS account's GitHub App instead of this one. That
// App's key never leaves its account; a function there lends one-hour tokens narrowed
// to one repository or to Actions read access, and that account forwards its owners'
// workflow_job events to this account's event bus. Their runs are swept only every
// LENT_SWEEP_MINUTES unless SWEEP_INTERVAL_MINUTES says otherwise: every listing is an
// api.request in the owner's audit log.
//
// Owners in REPOSITORIES are served only for the repositories listed there: every operation
// refuses the others, and the sweep neither lists nor enqueues their jobs.
import { createSign } from 'node:crypto';
// The AWS SDK ships with the Lambda runtime; load it lazily so the spec runs without it.

const env = process.env;
const escape = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
// The label table the NixOS module renders: <prefix><N>vcpu-<os>[-gui|-agent] (variables LABEL_PREFIX, LABEL_OS).
export const LOCAL_LABEL_RE = new RegExp(`^${escape(env.LABEL_PREFIX ?? 'self-')}([1-9][0-9]?)vcpu-${escape(env.LABEL_OS ?? 'ubuntu-2404')}(-gui|-agent)?$`);
// Unit and runner names of the dispatcher: <prefix>-<kind>-<N>c-<8 hex> (variable UNIT_PREFIX).
export const RUNNER_NAME_RE = new RegExp(`^${escape(env.UNIT_PREFIX ?? 'gh-job')}-(cli|gui|agent)-([1-9][0-9]?)c-[0-9a-f]{8}$`);
const REPO_RE = /^[A-Za-z0-9-]+\/[A-Za-z0-9._-]+$/;
const SWEEP_AFTER_MS = 120 * 1000;
const owners = () => (env.OWNERS || '').split(',').filter(Boolean);

let ssm, sqs, app, lambda;

// owner -> ARN of the function that lends that owner's App tokens.
export const lentApps = () => JSON.parse(env.LENT_APPS || '{}');

// Repository names served for an owner in REPOSITORIES (owner -> names), or undefined when all are.
function allowedNames(owner) {
  const allowed = JSON.parse(env.REPOSITORIES || '{}');
  return Object.hasOwn(allowed, owner) ? allowed[owner] : undefined;
}

export function servesRepo(repo) {
  const [owner, name] = repo.split('/');
  return owners().includes(owner) && (allowedNames(owner)?.includes(name) ?? true);
}

// Seams for the spec; production uses the AWS SDK that ships with the Lambda runtime.
export const deps = {
  async invoke(arn, payload) {
    const { LambdaClient, InvokeCommand } = await import('@aws-sdk/client-lambda');
    lambda ??= new LambdaClient({});
    const out = await lambda.send(new InvokeCommand({ FunctionName: arn, Payload: Buffer.from(JSON.stringify(payload)) }));
    if (out.FunctionError) throw new Error(`${arn}: ${out.FunctionError}`);
    return JSON.parse(Buffer.from(out.Payload).toString());
  },
  async sendBatch(entries) {
    const { SQSClient, SendMessageBatchCommand } = await import('@aws-sdk/client-sqs');
    sqs ??= new SQSClient({});
    return sqs.send(new SendMessageBatchCommand({ QueueUrl: env.QUEUE_URL, Entries: entries }));
  },
  async enqueue(events) {
    let failed = 0;
    for (let offset = 0; offset < events.length; offset += 10) {
      let entries = events.slice(offset, offset + 10).map((event, index) => ({ Id: String(index), MessageBody: JSON.stringify(event) }));
      for (let attempt = 0; entries.length && attempt < 3; attempt++) {
        if (attempt) await deps.sleep(100 * attempt);
        const result = await deps.sendBatch(entries);
        const accepted = new Set(result.Successful?.map(entry => entry.Id));
        for (const entry of result.Failed || []) accepted.delete(entry.Id);
        entries = entries.filter(entry => !accepted.has(entry.Id));
      }
      failed += entries.length;
    }
    if (failed) throw new Error(`sweep: ${failed}/${events.length} messages unacknowledged by SQS`);
  },
  async appCredentials() {
    const { SSMClient, GetParametersCommand } = await import('@aws-sdk/client-ssm');
    ssm ??= new SSMClient({});
    const names = [env.APP_ID_PARAMETER, env.APP_KEY_PARAMETER];
    const { Parameters } = await ssm.send(new GetParametersCommand({ Names: names, WithDecryption: true }));
    const [id, appSecret] = names.map((name) => Parameters.find((p) => p.Name === name).Value);
    return { id, key: Buffer.from(appSecret, 'base64').toString() };
  },
  sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
  now: () => Date.now(),
};

async function lentToken(owner, request) {
  const result = await deps.invoke(lentApps()[owner], request);
  // A refusal (repository not served, permission not lent) is final: answer 403 so the host drops the job
  // instead of retrying a 502 every second.
  if (result?.error) throw new BadRequest(`token for ${owner} was not lent: ${result.error}`, 403);
  if (!result?.token) throw new Error(`token for ${owner} was not lent: ${result?.error || 'no token'}`);
  return result.token;
}

export class BadRequest extends Error {
  constructor(message, status = 400) { super(message); this.status = status; }
}

const b64url = (data) => Buffer.from(data).toString('base64url');

async function appJwt() {
  const { id, key } = app ??= await deps.appCredentials();
  const now = Math.floor(Date.now() / 1000);
  const unsigned = `${b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))}.${b64url(JSON.stringify({ iat: now - 60, exp: now + 540, iss: id }))}`;
  return `${unsigned}.${createSign('RSA-SHA256').update(unsigned).sign(key, 'base64url')}`;
}

async function github(path, token, { method, body, redirect } = {}) {
  const res = await fetch(`https://api.github.com${path}`, {
    method: method || (body === undefined ? 'GET' : 'POST'),
    redirect: redirect || 'follow',
    headers: {
      authorization: `Bearer ${token}`, accept: 'application/vnd.github+json', 'x-github-api-version': '2022-11-28',
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (redirect === 'manual') return res;
  if (res.status === 404) return null;
  if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`);
  return res.status === 204 ? {} : res.json();
}

async function* pages(path, token, key) {
  for (let page = 1; ; page++) {
    const result = await github(`${path}${path.includes('?') ? '&' : '?'}per_page=100&page=${page}`, token);
    const items = (key ? result?.[key] : result) || [];
    yield* items;
    if (items.length < 100) return;
  }
}

// One installation token per call, limited to one repository and to the
// permissions that call needs. Nothing is cached across invocations.
async function repoToken(repo, permissions) {
  const owner = repo.split('/')[0];
  if (owner in lentApps()) return lentToken(owner, { repo, permissions });
  const jwt = await appJwt();
  const installation = await github(`/repos/${repo}/installation`, jwt);
  if (!installation) throw new BadRequest(`app is not installed on ${repo}`, 403);
  const { token } = await github(`/app/installations/${installation.id}/access_tokens`, jwt, {
    body: { repositories: [repo.split('/')[1]], permissions },
  });
  return token;
}

export function checkRepo(repo) {
  if (typeof repo !== 'string' || !REPO_RE.test(repo)) throw new BadRequest('invalid repo');
  if (!owners().includes(repo.split('/')[0])) throw new BadRequest(`owner of ${repo} is not served`, 403);
  if (!servesRepo(repo)) throw new BadRequest(`${repo} is not served`, 403);
  return repo;
}

const positiveInt = (value, name) => {
  if (!Number.isSafeInteger(value) || value <= 0) throw new BadRequest(`invalid ${name}`);
  return value;
};

export function checkJitRequest({ repo, job_id: jobId, label, name }) {
  checkRepo(repo);
  positiveInt(jobId, 'job_id');
  if (typeof label !== 'string' || !LOCAL_LABEL_RE.test(label)) throw new BadRequest('label is not a local runner label');
  if (typeof name !== 'string' || !RUNNER_NAME_RE.test(name)) throw new BadRequest('invalid runner name');
  // The runner's size and kind are part of its name; they must match the label it registers for.
  const [, kind, vcpu] = RUNNER_NAME_RE.exec(name);
  const [, labelVcpu, suffix] = LOCAL_LABEL_RE.exec(label);
  if (vcpu !== labelVcpu || kind !== (suffix ? suffix.slice(1) : 'cli')) throw new BadRequest('runner name does not match label');
  return { repo, jobId, label, name };
}

// The JIT runner is useless for anything but this one queued job's label, and
// GitHub deletes it after one job. The work folder is fixed by the name.
export function jitBody(name, label) {
  return { name, runner_group_id: 1, labels: [label], work_folder: `/w/${name.slice(-8)}` };
}

async function superseded(repo, job, token, runs = new Map()) {
  if (!Number.isSafeInteger(job.run_id) || job.run_id <= 0) return undefined;
  if (!runs.has(job.run_id)) runs.set(job.run_id, github(`/repos/${repo}/actions/runs/${job.run_id}`, token));
  const run = await runs.get(job.run_id);
  if (run?.status === 'completed') return true;
  if (!run?.status || !Number.isSafeInteger(job.run_attempt) || job.run_attempt <= 0 ||
      !Number.isSafeInteger(run.run_attempt) || run.run_attempt < job.run_attempt) return undefined;
  return run.run_attempt > job.run_attempt;
}

async function jit(request) {
  const { repo, jobId, label, name } = checkJitRequest(request);
  const token = await repoToken(repo, { administration: 'write', actions: 'read' });
  const job = await github(`/repos/${repo}/actions/jobs/${jobId}`, token);
  if (!job || job.status !== 'queued') throw new BadRequest(`job ${jobId} is not queued`, 409);
  if (job.labels.length !== 1 || job.labels[0] !== label) throw new BadRequest(`job ${jobId} does not request ${label}`, 409);
  const age = deps.now() - Date.parse(job.created_at);
  if (request.retry === true || !(age >= 0 && age < SWEEP_AFTER_MS)) {
    const closed = await superseded(repo, job, token);
    if (closed === undefined) throw new Error(`job ${jobId} parent attempt unavailable`);
    if (closed) throw new BadRequest(`job ${jobId} belongs to a closed attempt`, 409);
  }
  const data = await github(`/repos/${repo}/actions/runners/generate-jitconfig`, token, { body: jitBody(name, label) });
  console.log(JSON.stringify({ event_type: 'jit', repo, job_id: jobId, label, runner: name, runner_id: data.runner.id }));
  return { runner_id: data.runner.id, encoded_jit_config: data.encoded_jit_config, env: {} };
}

async function ownRunner(repo, runnerId, token) {
  const runner = await github(`/repos/${repo}/actions/runners/${runnerId}`, token);
  if (runner && !RUNNER_NAME_RE.test(runner.name)) throw new BadRequest('runner was not registered by this broker', 403);
  return runner;
}

async function runnerStatus({ repo, runner_id: runnerId }) {
  checkRepo(repo); positiveInt(runnerId, 'runner_id');
  const runner = await ownRunner(repo, runnerId, await repoToken(repo, { administration: 'read' }));
  return runner ? { status: runner.status, busy: runner.busy } : { status: 'gone', busy: false };
}

async function release({ repo, runner_id: runnerId }) {
  checkRepo(repo); positiveInt(runnerId, 'runner_id');
  const token = await repoToken(repo, { administration: 'write' });
  if (await ownRunner(repo, runnerId, token)) {
    await github(`/repos/${repo}/actions/runners/${runnerId}`, token, { method: 'DELETE' });
  }
  return { released: true };
}

async function jobs({ repo, job_ids: jobIds }) {
  checkRepo(repo);
  if (!Array.isArray(jobIds) || jobIds.length === 0 || jobIds.length > 50) throw new BadRequest('job_ids must hold 1-50 ids');
  jobIds.forEach((id) => positiveInt(id, 'job_id'));
  const token = await repoToken(repo, { actions: 'read' });
  const out = {}, runs = new Map();
  await pool([...new Set(jobIds)], SWEEP_CONCURRENCY, async id => {
    const job = await github(`/repos/${repo}/actions/jobs/${id}`, token);
    out[id] = job?.status || 'gone';
    if (out[id] === 'queued' && await superseded(repo, job, token, runs)) out[id] = 'gone';
  });
  return { jobs: out };
}

export const OPS = { jit, runner: runnerStatus, release, jobs };

// Function URL (AuthType AWS_IAM) already rejects unsigned callers; this also
// pins the caller to the host role so a broader IAM grant cannot reuse it.
export function callerAllowed(event) {
  const arn = event.requestContext?.authorizer?.iam?.userArn || '';
  return arn.includes(`:assumed-role/${env.HOST_ROLE_NAME}/`);
}

const reply = (statusCode, body) => ({ statusCode, headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });

async function http(event) {
  if (!callerAllowed(event)) return reply(403, { error: 'caller is not the local runner host role' });
  if (event.requestContext?.http?.method !== 'POST') return reply(405, { error: 'POST only' });
  let request;
  try {
    request = JSON.parse(event.isBase64Encoded ? Buffer.from(event.body || '', 'base64').toString() : event.body || '{}');
  } catch {
    return reply(400, { error: 'body is not JSON' });
  }
  const op = OPS[request?.op];
  if (!op) return reply(400, { error: 'unknown op' });
  try {
    return reply(200, await op(request));
  } catch (error) {
    if (error instanceof BadRequest) return reply(error.status, { error: error.message });
    console.error(JSON.stringify({ event_type: 'error', op: request.op, message: String(error?.message || error) }));
    return reply(502, { error: 'upstream failure' });
  }
}

// Same shape as the EventBridge event the webhook publishes, so the host has one parser.
export function queuedEvent(job, repo) {
  return {
    'detail-type': 'workflow_job', source: 'local-broker.sweep',
    detail: {
      action: 'queued',
      workflow_job: { id: job.id, run_id: job.run_id, labels: job.labels, status: job.status, head_branch: job.head_branch, created_at: job.created_at },
      repository: { full_name: repo },
    },
  };
}

// Run statuses whose jobs can still be queued. A run with one started job is in_progress; a run whose
// later job waits on a job-level concurrency group is pending (or waiting/requested) while that job's
// own status is already queued, so sweeping only queued/in_progress runs lost such a job forever.
export const SWEEP_RUN_STATUSES = ['queued', 'in_progress', 'pending', 'waiting', 'requested'];

export const SWEEP_CONCURRENCY = 8;

// Runs fn over items with at most `limit` calls in flight.
export async function pool(items, limit, fn) {
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (next < items.length) await fn(items[next++]);
  }));
}

const READ_ACTIONS = { actions: 'read', metadata: 'read' };

// Repositories of owners served through a lent App and due now, each with that App's Actions-read token.
async function lentRepos(time) {
  const repos = [];
  for (const owner of Object.keys(lentApps())) {
    if (!owners().includes(owner) || !sweepDue(owner, time)) continue;
    // One owner's refusal (e.g. a renamed repository in the lender's list makes GitHub answer 422) must not
    // stop the sweep of the other owners.
    try {
      const token = await lentToken(owner, { permissions: READ_ACTIONS });
      for await (const repo of pages('/installation/repositories', token, 'repositories')) {
        if (!repo.archived && repo.owner.login === owner && servesRepo(repo.full_name)) repos.push({ repo: repo.full_name, token });
      }
    } catch (error) {
      console.error(JSON.stringify({ event_type: 'sweep_error', owner, message: String(error?.message || error) }));
    }
  }
  return repos;
}

// The schedule invokes the sweep every SWEEP_RATE_MINUTES (aws_cloudwatch_event_rule.sweep).
export const SWEEP_RATE_MINUTES = 3;
export const LENT_SWEEP_MINUTES = 180;

// Whether this invocation sweeps the owner. An owner's interval is SWEEP_INTERVAL_MINUTES[owner]; without one,
// this App's owners are swept by every invocation and lent ones every LENT_SWEEP_MINUTES. Intervals count from
// 00:00 UTC on 1970-01-01, and the one invocation in the first SWEEP_RATE_MINUTES of an interval does the sweep.
export function sweepDue(owner, time) {
  const intervals = JSON.parse(env.SWEEP_INTERVAL_MINUTES || '{}');
  const interval = Object.hasOwn(intervals, owner) ? intervals[owner]
    : Object.hasOwn(lentApps(), owner) ? LENT_SWEEP_MINUTES : SWEEP_RATE_MINUTES;
  if (interval <= SWEEP_RATE_MINUTES) return true;
  // An unreadable time gives NaN, which is never due.
  return Math.floor(Date.parse(time) / 60000) % interval < SWEEP_RATE_MINUTES;
}

// Repositories of this App's owners that are due now. Installations are not listed when none is.
async function ownRepos(time) {
  const due = owners().filter((owner) => !(owner in lentApps()) && sweepDue(owner, time));
  const repos = [];
  if (due.length === 0) return repos;
  const jwt = await appJwt();
  for await (const installation of pages('/app/installations', jwt)) {
    const owner = installation.account.login;
    if (!due.includes(owner)) continue;
    // Like the tokens of the operations, this one reaches no repository outside the allow-list.
    const names = allowedNames(owner);
    const { token } = await github(`/app/installations/${installation.id}/access_tokens`, jwt, {
      body: { ...(names && { repositories: names }), permissions: READ_ACTIONS },
    });
    for await (const repo of pages('/installation/repositories', token, 'repositories')) {
      if (!repo.archived && servesRepo(repo.full_name)) repos.push({ repo: repo.full_name, token });
    }
  }
  return repos;
}

async function sweep(time) {
  const now = Date.now();
  const found = [];
  const repos = [...await lentRepos(time), ...await ownRepos(time)];
  // Five run listings per repository done one at a time exceeded the 120 s timeout, so no sweep finished.
  await pool(repos, SWEEP_CONCURRENCY, async ({ repo, token }) => {
    try {
      const lists = await Promise.all(SWEEP_RUN_STATUSES.map(async status => {
        const runs = [];
        for await (const run of pages(`/repos/${repo}/actions/runs?status=${status}`, token, 'workflow_runs')) runs.push(run);
        return runs;
      }));
      for (const run of lists.flat()) {
        for await (const job of pages(`/repos/${repo}/actions/runs/${run.id}/jobs?filter=latest`, token, 'jobs')) {
          if (job.status !== 'queued' || job.labels.length !== 1 || !LOCAL_LABEL_RE.test(job.labels[0])) continue;
          if (now - Date.parse(job.created_at) < SWEEP_AFTER_MS) continue;
          found.push(queuedEvent({ ...job, head_branch: run.head_branch }, repo));
        }
      }
    } catch (error) {
      console.error(JSON.stringify({ event_type: 'sweep_error', repo, message: String(error?.message || error) }));
    }
  });
  await deps.enqueue(found);
  console.log(JSON.stringify({ event_type: 'sweep', requeued: found.length }));
  return { requeued: found.length };
}

export async function handler(event) {
  if (event.requestContext?.http) return http(event);
  if (event.source === 'aws.events') return sweep(event.time);
  throw new Error('unsupported event');
}
