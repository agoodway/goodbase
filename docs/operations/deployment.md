# Coordinated deployment

Use one coordinator per environment, including on the first install. Start with an
empty database or a tested backup. Keep old and new code compatible throughout
schema expansion. Preserve the coordinator records and immutable images. Test
your actual provider on an isolated target before deploying to production.

## Setup

Use a trusted checkout with Elixir, OTP, Just, Docker, and the provider CLI
installed. Provision an Ed25519 key pair for each environment. Store the standard
Base64 raw 32-byte seed in the coordinator's `GOODBASE_DEPLOY_SIGNING_KEY` secret
and store the standard Base64 raw public key in the target's
`GOODBASE_DEPLOY_PUBLIC_KEY`. Set `GOODBASE_COORDINATED_ENVIRONMENT` on the target
to the selected environment. Keep private keys out of release configuration.
Configure database, mailer, encryption, and endpoint secrets on the target. The
image build embeds `GOODBASE_BUILD_ID` before compilation. Inspect the pinned
artifact with `bin/data-migrations plan`.

Set `GOODBASE_VAULT_KEY` on the target before the first deploy. Generate it once
with `openssl rand -base64 32`, and give every node the same value. The vault
encrypts stored secrets such as webhook signing secrets, and the app refuses to
start without it when a required namespace such as webhooks is enabled. Back up
the key separately from database backups. Without the key, you cannot read secrets
in a backup, and anyone holding both can read every secret. Never generate a new
key as a recovery step. The vault detects a key that did not write the existing
data and stops boot, so restore the old key instead. To rotate the key, follow the
[key rotation steps](../core/platform-services.md#rotating-a-key).

For a dedicated development host, set `GOODBASE_DEPLOY_SIGNING_KEY` privately and
run the deploy commands from the repository root with a single shared private
state directory.

```sh
export GOODBASE_DEPLOY_ENVIRONMENT=development GOODBASE_DEPLOY_PROVIDER=fly
export GOODBASE_DEPLOY_STATE="$HOME/.local/state/demo-deploy"
just deploy
just deploy-status
just deploy-verify
```

* **Fly.** Replace the placeholder app, primary region, and host in `app/fly.toml`
  for production. For staging, copy that file to `app/fly.staging.toml` with a
  distinct app and host. Set the protected environment variable `GOODBASE_FLY_APP`
  to the matching app name. Local development reads `app/fly.toml` from a
  dedicated development checkout. Configure `FLY_API_TOKEN` and authenticate
  Docker with `fly auth docker`. For multiple process groups, set
  `GOODBASE_FLY_GROUPS` to a JSON map such as
  `{"app":["web","iad"],"worker":["worker","iad"]}`. Configure health checks for
  each group, keep at least one healthy web Machine for execution, and follow the
  [Fly contract](deploy-fly.md).
* **SSH.** Set `GOODBASE_DEPLOY_PROVIDER=ssh` and configure `GOODBASE_SSH_APP`,
  `GOODBASE_SSH_HOST`, `GOODBASE_SSH_REPOSITORY`, an optional `GOODBASE_SSH_PORT`
  that defaults to `22`, and an absolute path in `GOODBASE_SSH_KNOWN_HOSTS`. Install
  the [host controller and traffic commands](deploy-ssh.md). Verify overlapping
  slot capacity, Docker logins on both hosts, pinned host keys, and worker drain
  before rollout.

For staging and production, run the manual **Coordinated deployment** workflow
from the default branch. Protect each GitHub environment with required reviewers
and branch rules. Set these GitHub Environment variables:

* `GOODBASE_DEPLOY_WORKFLOW` set to the exact workflow ref, for example
  `owner/repo/.github/workflows/deploy.yml@refs/heads/main`.
* `GOODBASE_DEPLOY_BUCKET`, `DEPLOY_ROLE_ARN`, and `AWS_REGION` pointing to a
  private, versioned S3 bucket with
  [conditional writes and scoped OIDC access](deploy-runner.md).
* `GOODBASE_FLY_APP` and optionally `GOODBASE_FLY_GROUPS` when deploying to Fly.
* `GOODBASE_SSH_APP`, `GOODBASE_SSH_HOST`, `GOODBASE_SSH_REPOSITORY`, optionally
  `GOODBASE_SSH_PORT`, `SSH_REGISTRY`, and `SSH_REGISTRY_USER` when deploying
  over SSH.

Set these GitHub Environment secrets:

* `GOODBASE_DEPLOY_SIGNING_KEY` for the coordinator.
* `FLY_API_TOKEN` for Fly.
* `SSH_KNOWN_HOSTS`, `DEPLOY_SSH_KEY`, and `SSH_REGISTRY_PASSWORD` for SSH.

When you dispatch the workflow, select the environment, provider, and operation.
Keep concurrency protection enabled through final verification. Never reset the
workflow run counter or cancel a running rollout to start another.

## Recovery

Fly runs `/app/bin/migrate` as its release command, and SSH runs it explicitly
before rollout. Both providers deploy the pinned image, verify fleet replacement
and old worker drain, run signed `bin/postdeploy`, and verify durable receipts. A
plain provider deploy leaves synchronization unverified. The `/health/ready`
probe checks database connectivity, applied schema migrations, and required local
plugin runtimes, and does not attest to postdeploy activation.

Run `just deploy-status` or the workflow `status` operation to inspect the current
deployment ID. Check `bin/data-migrations status` on the target and inspect fleet
health. A `bin/postdeploy` exit code of 75 signals retryable contention or pending
work. Exit code 1 or a blocked result requires investigation. Check deployment
identity, pending effects, settings, and plugin admission. After you resolve the
blocker, run `just deploy-resume ID` or dispatch the workflow `resume` operation
with that ID. If transport failed, recover the receipt first. A confirmed
unstarted step may require another resume. If evidence remains ambiguous, stop and
reconcile provider and ledger state before advancing. Never force success by
editing coordinator or ledger records. Verify that the generation and image digest
match. Track asynchronous work [separately](data-migrations.md).

Before rolling back, verify the old code against the expanded schema, pending
work, plugin history, and financial state. For Fly, set
`GOODBASE_COMPATIBLE_DIGEST` or pass the workflow's `compatible_digest` input
after review. For SSH, the host checks compatibility through its traffic
controller. Run `just deploy-rollback PRIOR_ID` or dispatch the workflow
`rollback` operation. Rollback issues a newer generation for the prior pinned
image and retains the schema, journal, and completed effects. Prefer a forward fix
for incompatible changes.

## Setup check

After postdeploy succeeds and the fleet verifies, the coordinator runs
`bin/setup-check --json` on the target, the same checklist superadmins see at
`/admin/setup` (see [Setup checks](setup-checks.md)). It prints one line such as
`Setup: 1 required step pending: payments/prices. See /admin/setup.` and stores the
report on the deployment record, where `just deploy-status` shows it under `setup`.
Pending steps only warn. A setup check that cannot run, such as on an image built
before `bin/setup-check` existed or an SSH host controller without the
`setup_check` phase, also only warns and leaves the deploy result unchanged.

To make pending required steps fail the deploy, set `GOODBASE_SETUP_STRICT=1` on
the target: in the Fly app's environment, or in `release.env` for SSH. A strict
failure ends with `setup`, never `blocked`. The release is live and postdeploy
succeeded, so skip the recovery steps above. Finish the steps at `/admin/setup` or
with `mix goodbase.setup`, then resume the same deployment ID. Resume finds every
phase done, so it only re-verifies the fleet and reruns the setup check.

## Other providers

On an uncoordinated installation only, serialize deployment externally, run
`bin/migrate`, and run `bin/goodbase eval 'GoodBase.Release.check_plugins!()'`.
Roll all web and worker instances, check `GET /health/ready`, drain the prior
fleet, and run `bin/goodbase eval 'GoodBase.Release.sync_plugins!()'`. Confirm the
result before enabling traffic, then run `bin/setup-check` and finish any pending
steps at `/admin/setup`. Repeat the sequence after a rollback. This
standalone path lacks the signed migration lifecycle. To run the full coordinated
lifecycle on another provider, implement `GoodBase.Deploy.Adapter` following the
[runner contract](deploy-runner.md), and register the provider atom and migration
mode in `GoodBase.Deploy.Config`, `GoodBase.Deploy.Runner`, and
`GoodBase.Deploy.CLI`. Once an installation records a coordinated deployment,
standalone commands cannot replace the protected workflow.
