# Docker over SSH

The [deployment CLI](deployment.md) selects `GoodBase.Deploy.SSH.Adapter` when
the environment in `app/user_deploy.exs` has `provider: :ssh`. Run the coordinator from the repository root
with a trusted checkout at the requested revision. Include these settings in the
runner target.

```elixir
%{host: "release@deploy.example.org", port: 22,
  known_hosts: "/etc/deploy/known_hosts", repository: "registry.example.org/demo"}
```

Pin the host key out of band. The runner ignores local SSH config and global
known-hosts files. Use a dedicated SSH agent and preconfigured registry
credentials on both machines. Never expose the test executor option to CLI input.
Docker Buildx pushes the `app` context with `GOODBASE_BUILD_ID`, and the host
then pulls the resulting manifest by digest and verifies its local `RepoDigests`.
Retain deployed images for resume. A rollback pulls the recorded digest and
requires positive approval from the host compatibility check.

## Host contract

Dedicate one Linux Docker host and deployment account to one app and environment.
Install `tools/goodbase_deploy_ssh/priv/host.py` as an executable named
`goodbase-ssh` on the account's noninteractive `PATH`, inside a private writable
directory with Python 3.10+, a durable local filesystem, and the adjacent files
listed below. Restrict access to the coordinator. The host lock and monotonic
intent fence supplement the coordinator lock. Preserve `intent.json`.

* `target.json` declares the host scope, for example
  `{"app":"demo","environment":"development","repository":"registry.example.org/demo"}`.
* `release.env`, `web.env`, and `worker.env` stay on the host. Put shared
  settings in `release.env` and role-specific settings in `web.env` or
  `worker.env`. Set `GOODBASE_COORDINATED_ENVIRONMENT` and
  `GOODBASE_DEPLOY_PUBLIC_KEY` in `release.env`, leave all other
  `GOODBASE_DEPLOY_*` variables to the adapter, and leave `PHX_SERVER` unset for
  the worker. Web containers run `/app/bin/server` and worker containers run
  `/app/bin/goodbase start`. Account for any background jobs running on both
  roles. Precreate the `goodbase` Docker network.
* `./traffic` is an executable implementing the operations below. Each operation
  must exit 0 and print only the expected word, failing closed on any
  uncertainty. Reserve the container names `gb-{blue,green}-{web,worker}` and
  `goodbase.slot` labels exclusively for the host controller. The controller must
  be the sole traffic writer and must cover both roles.

| Arguments | Required evidence |
| --- | --- |
| `active` | `blue`, `green`, or `none` from the live router |
| `capacity SLOT` | `available` only with verified resources for overlapping slots and safe concurrent workers |
| `ready SLOT` | `ready` after `GET /health/ready` and worker health pass, `starting` while warming up within the 120-second budget, or any other output to fail |
| `switch OLD NEW` | Atomically compare and switch routing, then return `switched` after confirmation |
| `drain SLOT` | `drained` after requests and work finish and new claims stop, including on failed candidates |
| `compatible IMAGE` | `yes` only after verifying rollback safety against the current schema and work |

Single-slot hosts, additional replicas, external workers, and ambiguous routing
are unsupported. A confirmed switch failure leaves the serving slot intact; fix
the controller and resume the current deployment ID. A committed switch with a
failed drain resumes at drain. Transport loss requires affirmative durable
evidence before the coordinator advances. Inspect the router, containers, and
ledger if state remains unknown. Do not manually replay a release or delete
`intent.json`.

## Release contract and verification

`/app/bin/data-migrations plan` must run with no network or runtime secrets and
print the packaged plan fields as final-line JSON. Preflight also invokes
`/app/bin/data-migrations shutdown` via `docker exec` on running containers and
offline on the candidate image with `release.env` and each role's env file.
`/app/bin/data-migrations status` must read the durable ledger and print flat
final-line JSON containing the five intent fields, `build_id`,
`migration_plan_digest`, `migrate` and `postdeploy` receipts with `"ok"` only on
durable success, and boolean `postdeploy_started`. The host independently checks
the pinned image, deployment label, and revision label. Both commands exit 0 on
valid reads. Migration receives the signed migration environment, and postdeploy
also receives the identity flags and `--proof`. After postdeploy, the
`setup_check` phase runs `/app/bin/setup-check --json` in the pinned image with
`release.env` and returns its exit code and last line. Older controllers answer
unsupported, which only warns. Match the [runner contract](deploy-runner.md).

Every container also gets `GOODBASE_DEPLOY_REVISION`. The app reads its commit's test results from `unit_results/<revision>.json`,
which `just deploy` stages in the build context ([test results](deployment.md#test-results)).

From `tools/goodbase_deploy_ssh/` on Linux with Elixir 1.18+, GNU `timeout`,
Python 3.10+ and `flock` installed, run:

```sh
export HEX_OFFLINE=1
mix test
mix compile --warnings-as-errors
mix format --check-formatted
```

The tests run the actual host script against a synthetic Docker CLI and traffic
switch. They do not verify SSH transport, a live Docker daemon, registry,
production routing, worker shutdown, or packaged release.
