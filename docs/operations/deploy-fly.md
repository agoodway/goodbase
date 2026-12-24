# GoodBase.Deploy.Fly

From `tools/goodbase_deploy_fly/`, run `HEX_OFFLINE=1 mix test --no-start`,
`mix compile --warnings-as-errors`, and `mix format --check-formatted`. The tests
inject an argv executor and use synthetic provider responses, shared release
fixtures, and the local coordinator.

## Host integration

Use `GoodBase.Deploy.Fly.Adapter` with `GoodBase.Deploy.Runner`. Supply a trusted
checkout of the selected revision, an absolute app directory containing
`Dockerfile` and `fly.toml`, and every expected process group and region. The
example below shows the target fields.

```elixir
%{provider: :fly, app: "demo", dir: "/checkout/app", revision: revision,
  environment: "staging", coordinator: protected_coordinator,
  groups: %{"app" => {:web, ["iad"]}}, poll_ms: 180_000}
```

For separate workers, include an entry such as `"worker" => {:worker, ["iad", "ord"]}`.
Every running Machine needs passing health checks. Configure web readiness at
`/health/ready` and add a suitable worker probe. Keep at least one running web
Machine. Any stopped Machine must have the matching pinned configuration. Unknown
groups, extra regions, transitional Machines, and missing checks block
synchronization. Use a single-platform image matching Docker and Fly. For
rollback, pass `rollback: prior_deployment_id` and a reviewed
`compatible_digest: "sha256:..."` only after verifying schema and business
compatibility. The adapter rechecks image availability and packaged metadata.
Rollback approval happens outside the adapter.

Install `flyctl`, `curl` 8.3 or newer, and Docker on the Linux runner. The adapter
targets `flyctl` v0.5.25 flags. Disable Fly update checks with
`FLY_NO_UPDATE_CHECK=1`. Supply `FLY_API_TOKEN` through the protected environment
with no conflicting Fly login override. Authenticate Docker with `fly auth docker`
in an isolated `DOCKER_CONFIG` directory before deployment. The adapter expands
`FLY_API_TOKEN` internally in `curl` for registry Basic authentication. Keep all
credentials outside the Docker build context. The adapter verifies the raw
manifest against `Docker-Content-Digest` and explicitly pulls the pinned image for
a network-disabled plan container. Clean up the isolated Docker credentials and
image cache on the host after deployment.

## Release integration

Declare the `GOODBASE_BUILD_ID` build argument before compiling the release, and
never overwrite that ID with a deployment variable. `/app/bin/data-migrations plan`
must run without secrets or a database and print a final JSON line containing the
[plan fields](../../tools/goodbase_deploy/test/fixtures/release/plan.json).
Preflight checks also invoke `/app/bin/data-migrations budget` offline on the
candidate image and `/app/bin/data-migrations shutdown` on each running Machine.
Keep `[deploy].release_command` equal to `/app/bin/migrate`. During rollout, Fly
deploy receives the five `GOODBASE_DEPLOY_*` identity fields plus
`GOODBASE_DEPLOY_PROOF`, `GOODBASE_DEPLOY_REVISION`, `GOODBASE_DEPLOY_BUILD_ID`,
and `GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST` through `--env`. The release compares
that metadata with the local package and the durable intent. Postdeploy receives
the five identity flags and `--proof`. After it succeeds,
`/app/bin/setup-check --json` runs on the same verified web Machine with a
120 second limit.

The final line of `/app/bin/data-migrations status` must be a flat JSON object
from the durable ledger containing the five identity fields with an integer
`generation`, plus `build_id`, `migration_plan_digest`, `migrate`, `postdeploy`,
and boolean `postdeploy_started`. Report `"ok"` only for committed phases, and
report `"pending"` for unfinished postdeploy so `postdeploy_started` distinguishes
unstarted work from in-progress or interrupted work. A lost response can advance
only on observed success. An ambiguous rollout or sync remains pending until
verified. Inspect provider and ledger state before starting a new deployment.

## Authorized live rehearsal only

The test suite does not run against live Fly infrastructure. Before production,
confirm registry credentials and tag format, release Machine environment
propagation, single-platform digest and `config.image` representation, check
names, exec timeout, and JSON output shape on a disposable app. Provision a
dedicated `gb-smoke-*` app and a synthetic database, a single default `app`
process group, and the release configuration above. Create a disposable
`GOODBASE_DEPLOY_SIGNING_KEY` and matching release public key as described in the
[deployment guide](deployment.md). Set the target's
`GOODBASE_COORDINATED_ENVIRONMENT` to `development`. From
`tools/goodbase_deploy_fly/`, run the smoke script with absolute paths and a
private, persistent coordinator directory outside the build context.

```sh
AUTHORIZED_FLY_SMOKE_APP=gb-smoke-example test/smoke.sh gb-smoke-example /checkout/app /private/smoke
```

This command deploys the release, verifies a resume, may incur Fly charges, and
leaves the app running. Remove the disposable app and database yourself when done.
