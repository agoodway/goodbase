# Coordinated deployment

Use one coordinator per environment, including first install. Start with an
empty database or a tested backup. Keep old and new code compatible throughout
schema expansion. Preserve the coordinator records and immutable images.
Test your actual provider on an isolated target before production.

## Setup

Use a trusted checkout with Elixir, OTP, Just, Docker and the provider CLI.
Provision an Ed25519 key pair per environment. Put the standard Base64 raw
32-byte seed in the coordinator's `GOODBASE_DEPLOY_SIGNING_KEY` secret and the
standard Base64 raw public key in the target's `GOODBASE_DEPLOY_PUBLIC_KEY`.
Set `GOODBASE_COORDINATED_ENVIRONMENT` on the target to the selected environment.
Keep private keys out of release configuration. Configure database, mailer,
encryption and endpoint secrets on the target. The build embeds
`GOODBASE_BUILD_ID` before compilation. Inspect the pinned artifact with
`bin/data-migrations plan`.

Set `GOODBASE_VAULT_KEY` on the target before the first deploy. Generate it
once with `openssl rand -base64 32`. Every node must have the same value.
It encrypts stored secrets, such as webhook signing secrets, and the app
refuses to start without it when a required namespace, like webhooks, is on.
Back it up separately from database backups. Without the key, the secrets in a
backup cannot be read, and anyone holding both can read every secret. Never
generate a new key as a recovery step. The vault detects a key that did not
write the existing data and stops boot, so restore the old key instead. To
rotate it, follow the README's [rotation steps](../app/README.md#rotating-a-key).

For a dedicated development host, set the signing secret privately and run
from the repository root with a single shared private state directory.

```sh
export GOODBASE_DEPLOY_ENVIRONMENT=development GOODBASE_DEPLOY_PROVIDER=fly
export GOODBASE_DEPLOY_STATE="$HOME/.local/state/demo-deploy"
just deploy
just deploy-status
just deploy-verify
```

* **Fly** — replace the placeholder app, primary region and host in
  `app/fly.toml` for production. For staging copy this file to
  `app/fly.staging.toml` with a distinct app and host. Set the protected
  environment variable `GOODBASE_FLY_APP` to the matching app name. Local
  development reads `app/fly.toml` from a dedicated development checkout.
  Configure `FLY_API_TOKEN` and authenticate Docker using
  `fly auth docker`. For multiple groups set `GOODBASE_FLY_GROUPS` to e.g.
  `{"app":["web","iad"],"worker":["worker","iad"]}`. Provide checks for each
  group. Keep a healthy Machine for execution. Follow the [Fly contract](../tools/goodbase_deploy_fly/README.md).
* **SSH** — select `ssh`, configure `GOODBASE_SSH_APP`, `GOODBASE_SSH_HOST`,
  `GOODBASE_SSH_PORT`, `GOODBASE_SSH_REPOSITORY` and an absolute
  `GOODBASE_SSH_KNOWN_HOSTS` file. Install the [host controller and traffic
  commands](../tools/goodbase_deploy_ssh/README.md). Verify overlapping
  capacity, both Docker logins, host keys and worker drain before rollout.

For staging and production use the manual **Coordinated deployment** workflow
from the default branch. Protect each GitHub environment with reviewers and
branch rules. Set these **GitHub Environment variables**:

* `GOODBASE_DEPLOY_WORKFLOW` — exact workflow ref, e.g.
  `owner/repo/.github/workflows/deploy.yml@refs/heads/main`.
* `GOODBASE_DEPLOY_BUCKET`, `DEPLOY_ROLE_ARN` and `AWS_REGION` — private,
  versioned S3 store with [conditional writes and scoped OIDC access](../tools/goodbase_deploy/README.md).
* Fly: `GOODBASE_FLY_APP` and optionally `GOODBASE_FLY_GROUPS`.
* SSH: `GOODBASE_SSH_APP`, `GOODBASE_SSH_HOST`, `GOODBASE_SSH_REPOSITORY`,
  `GOODBASE_SSH_PORT`, `SSH_REGISTRY` and `SSH_REGISTRY_USER`.

Set these **GitHub Environment secrets**:

* Coordinator: `GOODBASE_DEPLOY_SIGNING_KEY`.
* Fly: `FLY_API_TOKEN`.
* SSH: `SSH_KNOWN_HOSTS`, `DEPLOY_SSH_KEY` and `SSH_REGISTRY_PASSWORD`.

Select environment, provider and operation.
Keep concurrency protection through verification. Never reset the workflow
counter or cancel a running rollout to start another.

## Recovery

Fly runs `/app/bin/migrate` as its release command. SSH runs it explicitly.
Both use the pinned image, check fleet replacement and old worker drain,
then run signed `bin/postdeploy` and verify durable receipts. A plain provider
deploy leaves synchronization unverified. The readiness probe checks required
schema versions and database access. It does not attest to activation.

Read `just deploy-status` or the workflow status operation for the current ID.
Check `bin/data-migrations status` on the target and inspect fleet health.
Postdeploy exit 75 signals retryable contention or work. Exit 1 or a blocked
result requires investigation. Check identity, pending effects, settings and
plugin admission. Resolve blockers and use `just deploy-resume ID` or the
resume operation with that ID. If transport failed, recover the receipt first.
A confirmed unstarted step may require another resume. If evidence remains
ambiguous, stop and reconcile provider and ledger state before advancing.
Never force success by editing records. Verify the same generation and digest.
Track asynchronous work [separately](data-migrations.md).

For rollback, verify old code against the expanded schema, pending work,
plugin history and funds. Supply the reviewed `GOODBASE_COMPATIBLE_DIGEST`
for Fly or the workflow's compatible digest input. SSH checks compatibility
on the host. Use `just deploy-rollback PRIOR_ID` or the rollback operation.
This issues a newer generation for the prior pinned image. Retain the schema,
journal and completed effects. Prefer a forward fix for incompatible changes.

## Other providers

On an uncoordinated installation only, serialize deployment externally, run
`bin/migrate`, then `bin/goodbase eval 'GoodBase.Release.check_plugins!()'`.
Roll all web and worker instances, check `GET /health/ready`, drain the prior
fleet and run `bin/goodbase eval 'GoodBase.Release.sync_plugins!()'`. Check
the result before enabling traffic. Repeat after rollback. This compatibility
path lacks the signed migration lifecycle. For full migration execution on
another provider, implement `GoodBase.Deploy.Adapter` per the
[runner contract](../tools/goodbase_deploy/README.md) and register the provider
atom and migration mode in `GoodBase.Deploy.Config`, `GoodBase.Deploy.Runner`
and `GoodBase.Deploy.CLI`. Once coordinated, raw commands cannot replace the
protected workflow.
