# Coordinated deployment

Deploy each environment from one trusted machine, including on the first install.
Start with an empty database or a tested backup. Keep old and new code compatible throughout
schema expansion. Preserve the coordinator records and immutable images. Test
your actual provider on an isolated target before deploying to production.

## Setup

Use a trusted checkout on a machine with Elixir, OTP, Just, Docker, the provider
CLI, `flock`, and GNU `timeout`. Linux includes the last two. On macOS, install
both and put them on `PATH` under those names.

List your environments in `app/user_deploy.exs`. This file belongs to your
product, so upstream never ships it. Commit it, and keep secrets out of it.

```elixir
[
  staging: [provider: :fly],
  production: [provider: :fly]
]
```

Create the signing key and records directory once per environment.

```sh
just deploy-init production
```

It prints the command that gives the app its public key,
`GOODBASE_DEPLOY_PUBLIC_KEY`, and its environment name,
`GOODBASE_COORDINATED_ENVIRONMENT`. Running it again keeps the existing key. Keep
private keys out of release configuration.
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

Name the environment in every command. There is no default.

```sh
just deploy staging
just deploy production
just deploy-status production
just deploy-verify production
```

Every environment except `development` requires a clean Git checkout, because the
build uploads the working tree. The coordinator does not check the branch or ask
for approval, so limit who holds the signing key and provider credentials.

Each app and environment has a fixed place on the machine:

* `~/.config/goodbase/deploy/<app>/<environment>.key` is the private signing key.
* `~/.local/state/goodbase/deploy/<app>/<environment>/` holds the pinned images,
  receipts, and deployment counter needed to resume and roll back.

Back up both. The lock covers one machine only, so never deploy the same
environment from two machines or two directories. To move to another machine, copy
both and stop using the old one. If you used the earlier GitHub workflow, copy the
objects under the bucket's environment prefix into the records directory and keep
using its signing key, so the counter and public key still match. The database
rejects a lower counter.

Configure the provider:

* **Fly.** `production` uses `app/fly.toml`. Any other environment uses
  `app/fly.<environment>.toml`, such as `app/fly.staging.toml`. Copy `app/fly.toml`
  and give it a different app and host. Two environments cannot share an app.
  `development` falls back to `app/fly.toml` when `production` is not listed. Set
  `FLY_API_TOKEN` to a token with access to the app, and authenticate Docker with
  `fly auth docker`. For multiple process groups, add
  `groups: %{"app" => {:web, ["iad"]}, "worker" => {:worker, ["iad"]}}`. Configure
  health checks for each group, keep at least one healthy web Machine for
  execution, and follow the [Fly contract](deploy-fly.md).
* **SSH.** Set `provider: :ssh` with `app:`, `host:`, `repository:`, and
  `known_hosts:`, and optionally `port:`, which defaults to `22`. A relative
  `known_hosts` path starts at the repository root. Install the
  [host controller and traffic commands](deploy-ssh.md). Verify overlapping slot
  capacity, Docker logins on both hosts, pinned host keys, and worker drain before
  rollout.

### First superadmin

A new installation has no users. After the first deployment, run this inside a
running app container, through `fly ssh console -C` on Fly or `docker exec` with
Docker.

```sh
/app/bin/create-superadmin you@example.com "Account name"
```

It creates a confirmed superadmin and an account they own, then prints a one-time
sign-in link, so it needs no email provider. The account name is optional and
defaults to the product name. The link lasts 15 minutes. When only password login
is enabled, it opens a page to set a password and lasts 60. Run the command again
with the same email for a new one. Anyone who has the link can sign in as the
superadmin, so do not run the command where its output is logged.

If you already confirmed that email, the command promotes your existing user.
It refuses unconfirmed sign-ups because someone else may still have access.
Use a new address or an existing confirmed user instead. Once a
superadmin exists, the command refuses any other email. Grant further access at
`/admin/users`.

### Overrides for CI

Environment variables override these settings, so CI needs no files under the home
directory. The command still names the environment.

| Variable | Overrides |
| --- | --- |
| `GOODBASE_DEPLOY_SIGNING_KEY` | The key file, as standard Base64 |
| `GOODBASE_DEPLOY_STATE` | The records directory, as an absolute path |
| `GOODBASE_DEPLOY_PROVIDER` | `provider:` (`fly` or `ssh`) |
| `GOODBASE_FLY_GROUPS` | `groups:`, such as `{"app":["web","iad"]}` |
| `GOODBASE_SSH_APP`, `_HOST`, `_PORT`, `_REPOSITORY`, `_KNOWN_HOSTS` | The matching SSH setting |

Each command prints the variables that changed its target. If
`GOODBASE_DEPLOY_ENVIRONMENT` or `GOODBASE_FLY_APP` is set and disagrees with the
command, the deployment stops. CI must keep the records directory between runs and
run one deployment per environment at a time.

## Recovery

Fly runs `/app/bin/migrate` as its release command, and SSH runs it explicitly
before rollout. Both providers deploy the pinned image, verify fleet replacement
and old worker drain, run signed `bin/postdeploy`, and verify durable receipts. A
plain provider deploy leaves synchronization unverified. The `/health/ready`
probe checks database connectivity, applied schema migrations, and required local
plugin runtimes, and does not attest to postdeploy activation.

Run `just deploy-status ENVIRONMENT` to inspect the current deployment ID. Check `bin/data-migrations status` on the target and inspect fleet
health. A `bin/postdeploy` exit code of 75 signals retryable contention or pending
work. Exit code 1 or a blocked result requires investigation. Check deployment
identity, pending effects, settings, and plugin admission. After you resolve the
blocker, run `just deploy-resume ENVIRONMENT ID`. If transport failed, recover the receipt first. A confirmed
unstarted step may require another resume. If evidence remains ambiguous, stop and
reconcile provider and ledger state before advancing. Never force success by
editing coordinator or ledger records. Verify that the generation and image digest
match. Track asynchronous work [separately](data-migrations.md).

Before rolling back, verify the old code against the expanded schema, pending
work, plugin history, and financial state. For Fly, set
`GOODBASE_COMPATIBLE_DIGEST` after review. For SSH, the host checks compatibility through its traffic
controller. Run `just deploy-rollback ENVIRONMENT PRIOR_ID`. Rollback issues a newer generation for the prior pinned
image and retains the schema, journal, and completed effects. Prefer a forward fix
for incompatible changes.

## Test results

Each release carries the test results of the commit it was built from, so the
admin units page shows whether that commit is tested. `mix test`, run from
`app/` on a committed checkout, writes a full run to
`app/_build/test/unit_results/<sha>.json`. `just deploy` and `just deploy-resume`
copy that one file to `unit_results/<sha>.json` in the release root, and the app
finds its commit in `GOODBASE_DEPLOY_REVISION`, which Fly and SSH deploys both
set. A rollback reuses an image that already carries its own.

The deploy ships nothing when `app/` has uncommitted changes, when the commit has
only a partial run, or when the file is not that commit's full run. It still
succeeds, prints the reason, and reports `unit_results` with `included: false`.

If CI runs the tests, get its file onto the deploying machine and name its folder
in `GOODBASE_TEST_RESULTS`. The tests workflow that the `gb-setup` skill installs
keeps each commit's full run as the artifact `unit-results-<sha>`:

```sh
gh run download --name "unit-results-$(git rev-parse HEAD)" --dir /tmp/unit_results
GOODBASE_TEST_RESULTS=/tmp/unit_results just deploy production
```

In another CI, run `mix test` with `GOODBASE_TEST_RESULTS=<dir>` and
`GOODBASE_TEST_COMMIT=<full sha>`, and keep `<dir>/<sha>.json`.

## Setup check

After postdeploy succeeds and the fleet verifies, the coordinator runs
`bin/setup-check --json` on the target, the same checklist superadmins see at
`/admin/setup` (see [Setup checks](setup-checks.md)). It prints one line such as
`Setup: 1 required step pending: payments/prices. See /admin/setup.` and stores the
report on the deployment record, where `just deploy-status ENVIRONMENT` shows it under `setup`.
Pending steps only warn. A setup check that cannot run, such as on an image built
before `bin/setup-check` existed or an SSH host controller without the
`setup_check` phase, also only warns and leaves the deploy result unchanged.

To make pending required steps fail the deploy, set `GOODBASE_SETUP_STRICT=1` on
the target: in the Fly app's environment, or in `release.env` for SSH. A strict
failure ends with `setup`, never `blocked`. The release is live and postdeploy
succeeded, so skip the recovery steps above. Finish the steps at `/admin/setup` or
with `mix goodbase.setup`, then resume the same deployment ID. Resume finds every
phase done, so it only re-verifies the fleet and reruns the setup check.

## Report deployments to GoodFlows

The coordinator can record each deployment in GoodFlows. Turn it on per
environment in `app/user_deploy.exs`.

```elixir
production: [provider: :fly, goodflows: [project: "my-app", url: "https://app.example.com"]]
```

`project` is the GoodFlows project slug. The optional `url` is the deployed app's
URL, which GoodFlows shows on the deployment. On the deploying machine, set
`GOODFLOWS_URL` to the GoodFlows origin, such as `https://app.goodflows.dev`, and
`GOODFLOWS_API_KEY` to an `sk_` key of the project's account. Setting
`GOODFLOWS_PROJECT` does not turn reporting on. Without the URL or key, the deploy
warns and proceeds unreported. The coordinator removes the key from the
environment before provider commands run. It never stores the key in the records
directory or prints it.

The release version is the Git revision, so each deployed commit is one GoodFlows
release, shared across environments. The external ID is
`<deployment ID>:<generation>`, so a resume updates the same GoodFlows deployment.
The GoodFlows status reflects the coordinator's verified rollout, unlike a CI
run's outcome. A deployment succeeds only after the fleet verifies and postdeploy
succeeds.

| Goodbase run | GoodFlows deployment |
| --- | --- |
| Deploy succeeds | New deployment, then `succeeded` |
| Run stops with `busy`, `blocked`, `unverified`, `failed`, or another error | Stays `in_progress` |
| Resume succeeds | Same deployment, then `succeeded` |
| Strict setup failure (`setup`) | `succeeded`, because the release is live |
| Run stops with `superseded` | `failed` |
| Rollback | New deployment of the prior revision, then `succeeded` |
| Next deploy while an older one is `in_progress` | Older Goodbase deployments in that environment become `failed` |

Nothing is reported when a run fails before it pins a release, and
`just deploy-status` and `just deploy-verify` never report. Reporting never
changes the exit code. Each report retries network errors, 429, and 5xx responses
for up to 30 seconds in total, then warns. Reporting needs a GoodFlows version
that accepts external IDs, v44 or later. Older versions reject the start with 422,
and the deploy only warns.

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
standalone commands cannot replace the coordinator.
