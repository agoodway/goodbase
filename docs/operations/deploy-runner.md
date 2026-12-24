# GoodBase.Deploy

Standalone Elixir 1.18+ library. The umbrella, a running application and database
are unnecessary. From this directory on Linux with GNU timeout, flock and
Python 3 (synthetic S3 CLI only), run

```sh
HEX_OFFLINE=1 mix test --no-start
mix compile --warnings-as-errors
mix format --check-formatted
```

The host CLI selects a compiled adapter from explicit configuration. With
the adapter package on its code path, call the library as follows, adding the
adapter's required options to the target.

```elixir
alias GoodBase.Deploy.Runner
target = %{provider: :ssh, app: "demo", environment: "development",
           revision: revision, coordinator: {:local, "/var/lib/demo/deploy"}}
{:ok, release} = Runner.deploy(adapter, target)
Runner.resume(adapter, target, release.deployment_id)
Runner.deploy(adapter, Map.put(target, :rollback, prior_deployment_id))
```

On failure the result is `{:error, code}`. Use `just deploy-status` to find the pinned
deployment. If preparation fails, `current.json` retains the preceding
release in `previous_release` while recording the new dispatch counter. Only the current intent can resume.
Rollback issues a new intent. It never reverses SQL or business effects.

## Coordinator setup for the host

Local mode accepts only `development`. Give every local caller the same private
directory on one host. The runner holds flock for the entire operation and
increments a durable counter under it. Never point development at production.

For protected deployments use
`{:github, "owner/repo/.github/workflows/deploy.yml@refs/heads/main", "private-bucket"}`.
Set GOODBASE_DEPLOY_ENVIRONMENT to the selected protected environment. Pin the
workflow ref and bucket in trusted host configuration. Use one workflow,
a GitHub environment with branch restrictions and a concurrency group per
environment with cancel-in-progress disabled. Keep the group through final
verification. Reject direct production calls in the host CLI.

Install AWS CLI v2 with S3 conditional PutObject support. Use short-lived
role credentials restricted to that protected workflow and environment.
The role needs GetObject and conditional PutObject under the environment
prefix, plus prefix-scoped ListBucket to distinguish absence from denial.
Deny deletes, public access and writes by other identities, enable versioning,
and retain all records. Restrict provider credentials the same way. IAM and
GitHub concurrency enforce exclusivity. Environment variables alone cannot
prove authorization. No credentials belong in the target or argv.

GITHUB_RUN_NUMBER orders dispatches. GITHUB_RUN_ID and GITHUB_RUN_ATTEMPT
distinguish a rerun from reuse of the counter. The ID is lowercase SHA-256
of the JSON array [workflow ref, environment, run number]. A new resume
dispatch advances the dispatch counter while retaining the original release
generation. A conditional write to ENV/current.json fences earlier attempts.
ENV/ID.json stores the pinned release, in-flight phase and completed receipts.
Never reset the workflow counter or edit these objects to unblock a release.
After storage failure, inspect both records and provider status before rerunning.
A missing bound object requires recovery from versioned storage.

## Adapter contract

* Implement GoodBase.Deploy.Adapter. Currently `GoodBase.Deploy.Config` and
  `GoodBase.Deploy.Runner` allowlist `:fly` (`:provider`, migration inside
  rollout) and `:ssh` (`:explicit`); additional providers must also be
  registered in `Config`, `Runner` and `GoodBase.Deploy.CLI`. See
  [shared traces](../../tools/goodbase_deploy/test/fixtures/traces.json) and [release fixtures](../../tools/goodbase_deploy/test/fixtures/release/).
* prepare receives target.intent with environment, deployment_id and generation,
  and target.prior (nil or the exact rollback artifact). Embed build_id before
  building. Resolve the registry digest independently and run the database-free
  plan on that pinned image. Match the embedded build ID and return
  `{:ok, %{image: "registry/app@sha256:…", digest: "sha256:…", revision: revision,
  build_id: build_id, plugin_fingerprint: fp, migration_plan_digest: plan}}`.
  Hashes are 64 lowercase hex characters. Rollback must verify availability
  and compatibility of the prior image and add `compatible: true`.
* Later callbacks receive target.release with those six artifact fields plus the
  three intent fields (`compatible` is verified during `prepare` and not
  persisted on `target.release`). Always use release.image and release.revision, including on
  resume. Check availability on status and before use. Return
  `{:error, :missing_image}` if absent. Merge Evidence.env(target, release) into Command.env(release) for
  migration. Append Evidence.args(target, release) to Command.args(release)
  for postdeploy after fleet verification. Use Command.exec(program, argv, timeout_ms)
  for bounded execution. It returns private `{:ok, exit_code, stdout}` or
  `{:error, :unknown}`. Never log raw output. After transport success call
  Command.result(release, remote_exit_code, remote_stdout) for postdeploy.
* await_ready must verify every expected group and region, worker drain,
  configuration of stopped machines and running checks before returning :ok.
  status must independently observe the pinned image and durable release result.
  Return `{:ok, %{release: observed_release, machines: machines, postdeploy: :ok}}`
  only for completed postdeploy. Include every web and worker machine as
  `%{group: :web | :worker, state: :running | :stopped, digest: digest,
  revision: revision, checks: :passed | :configured}`. Use :configured only
  for verified stopped configurations. At least one healthy running web
  machine is required. A missing group or incomplete observation must fail.
* On recovery status may report :migrate, :rollout and :postdeploy independently.
  Use :ok for durable success and :not_started only with affirmative evidence
  that no send occurred. Unknown outcomes stay pending. Confirmed non-delivery
  clears the marker for the next explicit resume. Return `{:error, :unknown}`
  for interrupted, ambiguous or malformed results. Other errors indicate a
  definitive failure. Only :busy authorizes automatic retry, with exponential
  backoff within target.retry_ms (default 5000, maximum 60000). Adapters must
  bound individual commands and polling separately.

## Release evidence

Supply a signer callback in the target for coordinated deployments. It returns
a raw Ed25519 signature of the JSON array of phase ("migrate" or "postdeploy"),
environment, deployment ID, integer generation, image digest, plugin fingerprint,
build ID and migration plan digest, in order. Keep the private key in protected
CI. Configure only the corresponding public key on the release. Adapters send
the URL-safe unpadded signature through GOODBASE_DEPLOY_PROOF during migration
and --proof after fleet verification. Both phases bind the same pinned image.
Development fakes can omit the signer. An unsigned fake does not exercise the
release admission guard.

### Native termination budgets

Each deploy, resume and rollback checks the pinned image and all serving
processes before mutation. A successful empty inventory permits installation.
Failed observations, unknown states and older releases missing the read-only
`bin/data-migrations shutdown` command block replacement. Rehearse the
transition with a compatible outgoing release before enabling these adapters.

Fly uses the local integer kill_timeout in seconds (up to 300). Put measured
GOODBASE_PROVIDER_DEADLINE_MS and GOODBASE_HOST_SHUTDOWN_MS in the plain
Fly env table for native owners. The offline budget command uses these values
without application secrets. It skips `config/user_app.runtime.exs`, so shutdown
limits set there must also be in the Fly env table. SSH runs the candidate offline with each slot
role's env files and inspects running containers with docker exec. Its stop
window is 60 seconds. Both providers reject requirements beyond the window.
The SSH check skips created and exited containers, which have no owners to drain.
Do not shorten a media timeout to make deployment pass.
