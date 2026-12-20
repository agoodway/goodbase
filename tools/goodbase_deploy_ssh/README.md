# Docker over SSH

The [deployment CLI](../../docs/deployment.md) selects
`GoodBase.Deploy.SSH.Adapter` for `:ssh`. Run the coordinator from the
repository root with a trusted checkout at the requested revision. Include
these settings in the runner target.

```elixir
%{host: "release@deploy.example.org", port: 22,
  known_hosts: "/etc/deploy/known_hosts", repository: "registry.example.org/demo"}
```

Pin the host key out of band. The runner ignores SSH config and global keys.
Use a dedicated agent and registry credentials already configured on both
machines. Never expose the test executor option to CLI input. Buildx pushes
the app context with GOODBASE_BUILD_ID, then the host pulls the resulting
manifest by digest and verifies its local RepoDigests. Retain these images
for resume. Rollback pulls the recorded digest and requires positive approval
from the host compatibility check.

## Host contract

Dedicate one Linux Docker host and deployment account to one app/environment.
Install priv/host.py as executable goodbase-ssh on its noninteractive PATH
in a private writable directory with Python 3.10+, a durable local filesystem
and these adjacent files. Restrict access to the coordinator. The host lock
and monotonic intent fence supplement the coordinator lock. Preserve intent.json.

* target.json contains e.g. `{"app":"demo","environment":"development","repository":"registry.example.org/demo"}`.
* Docker env files release.env, web.env and worker.env stay on the host.
  Common settings go in release.env. Use role files for role-specific settings.
  Set `GOODBASE_COORDINATED_ENVIRONMENT` and `GOODBASE_DEPLOY_PUBLIC_KEY` in
  `release.env`, leave all other `GOODBASE_DEPLOY_*` variables to the adapter,
  and leave `PHX_SERVER` unset for the worker.
  Web runs bin/server and worker runs bin/goodbase start. Account for any
  background jobs running on both. Precreate the goodbase Docker network.
* Provide an executable ./traffic implementing the operations below. Exit 0
  and emit only the indicated word. Fail closed on any uncertainty. Reserve
  gb-{blue,green}-{web,worker} names and goodbase.slot labels exclusively.
  The controller must be the sole traffic writer and cover both roles.

| Arguments | Required evidence |
| --- | --- |
| active | blue, green or none from the live router |
| capacity SLOT | available only with verified resources for overlapping slots and safe concurrent workers |
| ready SLOT | ready after GET /health/ready and worker health pass, starting while warming up (120s budget), failed otherwise |
| switch OLD NEW | atomically compare and switch routing, return switched after confirmation |
| drain SLOT | drained after requests and work finish and new claims stop, including on failed candidates |
| compatible IMAGE | yes only after verifying rollback safety against current schema and work |

Single-slot hosts, additional replicas, external workers and ambiguous routing
are unsupported. A confirmed switch failure leaves the serving slot intact.
Fix the controller and resume the current ID. A committed switch with failed
drain resumes at drain. Transport loss requires affirmative durable evidence
before the coordinator advances. Inspect the router, containers and ledger if still unknown.
Do not manually replay a release or delete its fence.

## Release contract and verification

bin/data-migrations plan must work with no network or runtime secrets and
emit the packaged plan fields. Status must read the durable record and return the five
intent fields, build_id, migration_plan_digest and migrate/postdeploy receipts
("ok" only on durable success) as flat final-line JSON. The host independently
checks the pinned image, deployment and revision labels. Both commands exit
zero on valid reads. Migration receives the signed migration environment and postdeploy also
receives the identity flags and `--proof`. Match the [runner contract](../goodbase_deploy/README.md).

Run from this package on Linux with Elixir 1.18+, GNU timeout, Python 3,
flock and OpenSSH client/server installed.

```sh
export HEX_OFFLINE=1
mix test
mix compile --warnings-as-errors
mix format --check-formatted
PORT=49106 test/rehearse.sh
```

The rehearsal runs a temporary loopback sshd and isolated agent with fresh
keys. It exercises the actual host script, a synthetic Docker CLI, synthetic
traffic switch and shared runner fixtures. It does not verify a live Docker daemon,
registry, production routing, worker shutdown or packaged release.
