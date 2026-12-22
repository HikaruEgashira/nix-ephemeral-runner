# Broker interface

The host needs two things from outside: a queue of `workflow_job` events for its labels, and an
endpoint that registers JIT runners. Any implementation that provides both with the contracts below
works with the dispatcher; [`aws/`](aws) is the reference implementation (EventBridge, SQS, a Node.js
Lambda behind an IAM-authenticated function URL, and IAM Roles Anywhere for the host's TPM key).

## Queue

An SQS queue. Each message body is an EventBridge envelope around a GitHub `workflow_job` webhook:

```json
{
  "detail-type": "workflow_job",
  "detail": {
    "action": "queued",
    "workflow_job": { "id": 42, "labels": ["self-4vcpu-ubuntu-2404"], "head_branch": "main", "runner_name": "" },
    "repository": { "full_name": "my-org/app", "owner": { "login": "my-org" } }
  }
}
```

- `action` is `queued`, `in_progress` or `completed`. All three are needed: a JIT runner may pick up a
  different queued job of the same label than the one it was started for, so the dispatcher drops a job
  only when GitHub reports it started or finished.
- Jobs with more than one label, unknown owners, labels not in the host's table, and envelopes whose
  `owner.login` disagrees with `full_name` are ignored.
- Delivery is at least once. The dispatcher deduplicates by `(repository, job id)` and deletes messages
  only after saving its state.
- Lost events must be recovered by re-sending `queued` for jobs still queued after a delay (jobs older than two minutes in the reference implementation).
  The App's own repositories are checked on each [scheduled invocation](aws/terraform/main.tf).
  Lent repositories are checked at the UTC interval defined by [`LENT_SWEEP_HOURS` and `sweepsLent`](aws/lambda/index.mjs).

## Endpoint

`POST` with a JSON body `{"op": ..., ...}`, authenticated as the host (SigV4 with the Roles Anywhere
credentials in the reference implementation). Errors are `{"error": "..."}` with a 4xx status for
refusals and 502 for upstream failures.

| `op` | Request | Reply | Checks |
| --- | --- | --- | --- |
| `jit` | `repo`, `job_id`, `label`, `name`, `retry` | `runner_id`, `encoded_jit_config`, `env` | owner served; job queued now (else 409); the job's single label equals `label`; `name` is `<unitPrefix>-<kind>-<N>c-<8 hex>` matching the label's kind and size; for old or retried jobs, the run attempt is still open (else 409) |
| `runner` | `repo`, `runner_id` | `status`, `busy` | the runner's name was issued by the broker |
| `release` | `repo`, `runner_id` | `released` | same; deletes the registration |
| `jobs` | `repo`, `job_ids` (1-50) | `jobs: {id: status}` | owner served; queued jobs of closed attempts are reported `gone` |

The work folder of a JIT runner is derived from its name (`/w/<last 8 characters>`), never from the request.
`env` is a map of extra environment variables for the job; the reference implementation returns `{}`.

## AWS reference implementation

- `aws/lambda/index.mjs`: the function (no dependencies beyond the AWS SDK in the Lambda runtime).
  `node --test aws/lambda/index.spec.mjs` runs its spec against fixtures.
- `aws/terraform`: queue, rule, function, function URL, sweep schedule, error alarm, Roles Anywhere
  trust anchor, profile and host role. The `broker` output fills `services.ephemeral-runner.broker`.
- Owners whose GitHub App lives in another AWS account can be served through `lent_apps` (a function
  there lends narrowed one-hour tokens) and `forwarders` (that account forwards its owners' events).
