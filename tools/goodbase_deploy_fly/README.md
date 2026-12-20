# GoodBase.Deploy.Fly

Run `HEX_OFFLINE=1 mix test --no-start`, `mix compile --warnings-as-errors`
and `mix format --check-formatted` here. Tests inject an argv executor and use
synthetic provider responses, shared release fixtures and the local coordinator.

## Host integration

Use `GoodBase.Deploy.Fly.Adapter` with `GoodBase.Deploy.Runner`. Supply a trusted checkout of
the selected revision, absolute app directory containing Dockerfile and fly.toml,
and every expected process group and region. Example target fields follow.

```elixir
%{provider: :fly, app: "demo", dir: "/checkout/app", revision: revision,
  environment: "staging", coordinator: protected_coordinator,
  groups: %{"app" => {:web, ["iad"]}}, poll_ms: 180_000}
```

For separate workers include e.g. `"worker" => {:worker, ["iad", "ord"]}`.
Every running Machine needs passing checks. Configure web readiness at
`/health/ready` and a suitable worker probe. Keep one running web Machine.
A stopped Machine must have matching pinned configuration. Unknown groups,
extra regions, transitional Machines and missing checks block synchronization.
Use a single-platform image matching Docker and Fly. For rollback supply
`rollback: prior_deployment_id` and a trusted `compatible_digest: "sha256:…"`
only after verifying schema and business compatibility. The adapter rechecks
availability and packaged metadata. Approval is external to the adapter.

Install flyctl (options checked with v0.5.25), curl 8.3+ and Docker on the
Linux runner. Disable Fly updates with FLY_NO_UPDATE_CHECK=1. Supply
FLY_API_TOKEN through the protected environment, with no conflicting Fly
login override. Authenticate Docker with `fly auth docker` in an isolated
DOCKER_CONFIG before deployment. curl expands the same token internally
for registry Basic auth. Keep credentials outside the build context.
The adapter verifies the raw manifest against Docker-Content-Digest and
explicitly pulls the pinned image for a network-disabled plan container.
The host should clean up its isolated Docker credentials and image cache.

## Release integration

Declare the GOODBASE_BUILD_ID build argument before compiling the release.
Never overwrite that ID with a deployment variable. `/app/bin/data-migrations plan`
must run without secrets or databases and finish with the [plan fields](../goodbase_deploy/test/fixtures/release/plan.json).
Keep `[deploy].release_command` equal to `/app/bin/migrate`. Fly deploy receives
the five GOODBASE_DEPLOY_* identity fields plus GOODBASE_DEPLOY_PROOF,
GOODBASE_DEPLOY_REVISION,
GOODBASE_DEPLOY_BUILD_ID and GOODBASE_DEPLOY_MIGRATION_PLAN_DIGEST via --env.
Compare expected metadata with the local package and the durable intent.
Postdeploy receives the five identity flags and `--proof`. The final line of
`/app/bin/data-migrations status` must be a flat JSON object from the durable
ledger with the five identity fields (integer generation), build_id,
migration_plan_digest, migrate and postdeploy. Report "ok" only for committed
phases. Use "pending" for unfinished postdeploy. A lost response can only
advance on observed success. An ambiguous rollout or sync remains pending
until verified. Inspect provider and ledger state before a new deployment.

## Authorized live rehearsal only

No live Fly behavior was verified. Confirm registry credentials and tag format,
release Machine environment propagation, single-platform digest and config.image
representation, check names, exec timeout and JSON shape on a disposable app.
Provision a dedicated gb-smoke-* app and synthetic database, a single default
app group, and the release configuration above. Use a disposable
`GOODBASE_DEPLOY_SIGNING_KEY` and matching release public key as described
in the [deployment guide](../../docs/deployment.md). Set the target's
`GOODBASE_COORDINATED_ENVIRONMENT` to `development`. From this directory use absolute
paths and a private, persistent coordinator directory outside the build context.

```sh
AUTHORIZED_FLY_SMOKE_APP=gb-smoke-example test/smoke.sh gb-smoke-example /checkout/app /private/smoke
```

This deploys and verifies a resume, may incur charges and leaves the app
running. The operator owns removal of the disposable app and database.
