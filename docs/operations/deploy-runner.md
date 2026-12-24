# GoodBase.Deploy

`GoodBase.Deploy` is a standalone Elixir 1.18+ library. It does not require the
umbrella, a running application, or a database. From `tools/goodbase_deploy/` on
Linux with GNU `timeout`, `flock`, and Python 3 installed, run these verification
commands. The test suite uses Python 3 only for its synthetic S3 CLI.

```sh
HEX_OFFLINE=1 mix test --no-start
mix compile --warnings-as-errors
mix format --check-formatted
```

The host CLI selects a compiled adapter from explicit configuration. With the
adapter package on its code path, call the library as shown below and include the
adapter's required options in `target`.

```elixir
alias GoodBase.Deploy.Runner
target = %{provider: :ssh, app: "demo", environment: "development",
           revision: revision, coordinator: {:local, "/var/lib/demo/deploy"}}
{:ok, release} = Runner.deploy(adapter, target)
Runner.resume(adapter, target, release.deployment_id)
Runner.deploy(adapter, Map.put(target, :rollback, prior_deployment_id))
```

On failure, the runner returns `{:error, code}`. Run `just deploy-status` to find
the pinned deployment. If preparation fails, `current.json` retains the preceding
release in `previous_release` while recording the new dispatch counter. Only the
current intent can resume. A rollback issues a new intent and never reverses SQL
or business effects.

After postdeploy and final verification, the runner calls the adapter's optional
`setup_check/2`, stores the classified result (`GoodBase.Deploy.Setup`) as `setup`
on the run object, and passes it to `target.report_setup` when set. Only a
strict-mode failure changes the result, to `{:error, :setup}` with the release
live. Resuming the same ID reruns the check.

## Coordinator setup for the host

Local mode accepts only the `development` environment. Point every local caller at
the same private directory on one host. The runner holds `flock` on `deploy.lock`
for the entire operation and increments a durable counter under that lock. Never
point a development checkout at production.

For protected deployments, configure the coordinator as
`{:github, "owner/repo/.github/workflows/deploy.yml@refs/heads/main", "private-bucket"}`.
Set `GOODBASE_DEPLOY_ENVIRONMENT` to the selected protected environment, and pin
the workflow ref and bucket in trusted host configuration. Use one workflow, a
GitHub environment with branch restrictions, and a concurrency group per
environment with `cancel-in-progress: false`. Keep that concurrency group active
through final verification. Reject direct production calls in the host CLI.

Install AWS CLI v2 with S3 conditional `PutObject` support. Use short-lived role
credentials restricted to the protected workflow and environment. Grant the role
`GetObject` and conditional `PutObject` under the environment prefix, plus
prefix-scoped `ListBucket` so the runner can distinguish missing keys from denied
reads. Deny deletes, public access, and writes by other identities, enable bucket
versioning, and retain all records. Restrict provider credentials the same way.
IAM and GitHub concurrency enforce exclusivity, because environment variables
alone cannot prove authorization. Never pass credentials in the target map or
command arguments.

`GITHUB_RUN_NUMBER` orders dispatches, while `GITHUB_RUN_ID` and
`GITHUB_RUN_ATTEMPT` distinguish a rerun from reuse of the counter. The deployment
ID is the lowercase SHA-256 hex digest of the JSON array
`[workflow_ref, environment, run_number]`. A new resume dispatch advances the
dispatch counter while keeping the original release generation. A conditional
write to `<ENV>/current.json` fences earlier attempts, and `<ENV>/<ID>.json`
stores the pinned release, in-flight phase, and completed receipts. Never reset
the workflow counter or edit these objects to unblock a release. After a storage
failure, inspect both coordinator records and provider status before rerunning. If
a bound object is missing, recover it from versioned storage.

## Adapter contract

* Implement the `GoodBase.Deploy.Adapter` behaviour: `prepare/1`, `preflight/2`,
  `migration_mode/0`, `run/3`, `rollout/2`, `await_ready/2`, and `status/1`.
  `GoodBase.Deploy.Config` and `GoodBase.Deploy.Runner` allowlist `:fly` with
  `:provider` migration mode, where rollout runs migrations, and `:ssh` with
  `:explicit` migration mode. Register any additional provider in
  `GoodBase.Deploy.Config`, `GoodBase.Deploy.Runner`, and `GoodBase.Deploy.CLI`.
  See [shared traces](../../tools/goodbase_deploy/test/fixtures/traces.json) and
  [release fixtures](../../tools/goodbase_deploy/test/fixtures/release/).
* `prepare/1` receives `target.intent` with `environment`, `deployment_id`, and
  `generation`, plus `target.prior`, which is `nil` or the exact rollback
  artifact. Embed `build_id` before building. Resolve the registry digest
  independently and run the database-free plan on that pinned image. Match the
  embedded build ID and return
  `{:ok, %{image: "registry/app@sha256:...", digest: "sha256:...", revision: revision, build_id: build_id, plugin_fingerprint: fp, migration_plan_digest: plan}}`.
  All digests and fingerprints use 64 lowercase hex characters. On rollback,
  verify availability and compatibility of the prior image and add
  `compatible: true`.
* `preflight/2` runs on every deploy, resume, and rollback right after `prepare/1`
  or release restore, before any phase mutates the target. Verify that the pinned
  image is available and that both the candidate image and all running processes
  fit within the provider's termination window.
* Later callbacks receive `target.release` with the six artifact fields and the
  three intent fields. The runner verifies `compatible` during `prepare/1` and
  does not persist it on `target.release`. Always use `release.image` and
  `release.revision`, including on resume. Check image availability on `status/1`
  and before use, returning `{:error, :missing_image}` if absent. Merge
  `GoodBase.Deploy.Evidence.env(target, release)` into
  `GoodBase.Deploy.Command.env(release)` for migration. Append
  `GoodBase.Deploy.Evidence.args(target, release)` to
  `GoodBase.Deploy.Command.args(release)` for postdeploy after fleet verification.
  Use `GoodBase.Deploy.Command.exec(program, argv, timeout_ms)` for bounded
  execution; it returns `{:ok, exit_code, stdout}` or `{:error, :unknown}`. Never
  log raw output. After transport succeeds for postdeploy, call
  `GoodBase.Deploy.Command.result(release, remote_exit_code, remote_stdout)`.
* `await_ready/2` must verify every expected group and region, old worker drain,
  configuration of stopped machines, and passing checks on running machines before
  returning `:ok`. `status/1` must independently observe the pinned image and the
  durable release result, returning
  `{:ok, %{release: observed_release, machines: machines, postdeploy: :ok}}` only
  when postdeploy has committed. Include every web and worker machine as
  `%{group: :web | :worker, state: :running | :stopped, digest: digest, revision: revision, checks: :passed | :configured}`.
  Use `:configured` only for verified stopped configurations. Require at least one
  healthy running web machine, and fail on any missing group or incomplete
  observation.
* `setup_check/2` (optional) runs `/app/bin/setup-check --json` against the pinned
  release after postdeploy and returns `{:ok, exit_code, stdout}` or
  `{:error, reason}`. It must not mutate anything. A missing callback, an error, or
  output without a setup report only warns.
* During recovery, `status/1` may report `:migrate`, `:rollout`, and `:postdeploy`
  independently. Report `:ok` for durable success, `:not_started` only with
  affirmative evidence that no send occurred, and `:pending` for an in-progress or
  interrupted `:postdeploy`. Unknown outcomes stay pending. Confirmed non-delivery
  clears the in-flight marker for the next explicit resume, while `:pending` on
  `:postdeploy` clears the marker and retries when resuming. Return
  `{:error, :unknown}` for interrupted, ambiguous, or malformed results. Other
  errors indicate a definitive failure. Only `{:error, :busy}` authorizes
  automatic retry, using exponential backoff within `target.retry_ms`, which
  defaults to 5000 ms and allows up to 60000 ms. Adapters must bound individual
  commands and polling separately.

## Release evidence

Supply a `signer` callback in `target` for coordinated deployments. The callback
returns a raw 64-byte Ed25519 signature of the JSON array
`[phase, environment, deployment_id, generation, digest, plugin_fingerprint, build_id, migration_plan_digest]`,
where `phase` is `"migrate"` or `"postdeploy"` and `generation` is an integer.
Keep the private key in protected CI and configure only the corresponding public
key on the release. Adapters send the URL-safe unpadded Base64 signature through
`GOODBASE_DEPLOY_PROOF` during migration and `--proof` during postdeploy after
fleet verification. Both phases bind the same pinned image. Development fakes may
omit `signer`, though an unsigned fake does not exercise the release admission
guard.

### Native termination budgets

Each deploy, resume, and rollback runs `preflight/2` to check the pinned image and
all serving processes before mutation. A successful empty inventory permits first
installation. Failed observations, unknown states, and older releases missing the
read-only `bin/data-migrations shutdown` command block replacement. Rehearse the
transition with a compatible outgoing release before enabling these adapters.

Fly reads the integer `kill_timeout` in seconds, from 1 to 300, from the local Fly
configuration. Set measured `GOODBASE_PROVIDER_DEADLINE_MS` and
`GOODBASE_HOST_SHUTDOWN_MS` values in the Fly `[env]` table when native runtime
owners are present. During candidate preflight, Fly runs
`/app/bin/data-migrations budget` offline with `GOODBASE_PROVIDER_CEILING_MS` set
from `kill_timeout` and passes only `GOODBASE_PROVIDER_DEADLINE_MS` and
`GOODBASE_HOST_SHUTDOWN_MS` from the Fly `[env]` table, without application
secrets. The offline command sets `GOODBASE_OFFLINE_PLAN=1`, which still evaluates
`config/user_app.runtime.exs`. Guard any secret fetches there with
`System.get_env("GOODBASE_OFFLINE_PLAN") != "1"`, and keep environment-driven
shutdown limits in the Fly `[env]` table rather than in Fly secrets. SSH runs
`/app/bin/data-migrations shutdown` offline on the candidate image with each slot
role's env files and inspects running containers with `docker exec`. Its stop
window is 60 seconds, and it skips `created` and `exited` containers because they
have no live owners to drain. Both providers reject shutdown requirements that
exceed the window. Do not shorten a plugin or media shutdown timeout to make
deployment pass.
