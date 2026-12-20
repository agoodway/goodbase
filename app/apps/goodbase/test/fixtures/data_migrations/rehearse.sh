#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "Usage: $0 OLD_RELEASE NEW_RELEASE SYNTHETIC_DUMP" >&2
  exit 2
fi
if [[ ! ${REHEARSAL_CLEAN:-} ]]; then
  exec env -i PATH="$PATH" REHEARSAL_CLEAN=1 bash "$0" "$@"
fi
fixture=$(realpath "$(dirname "$0")")
old=$(realpath "$1")
new=$(realpath "$2")
dump=$(realpath "$3")
root=$(mktemp -d /var/tmp/gb-rotation.XXXXXXXX)
cd "$root"
export LANG=C.UTF-8 HOME=$root ERL_FLAGS='+S 4:4' RELEASE_DISTRIBUTION=none MAILER_ADAPTER=disabled
export PGHOST=127.0.0.1 PGPORT=49120 PGUSER=postgres PGDATABASE=postgres
export PGPASSWORD=$(openssl rand -hex 24)
export DATABASE_URL="postgres://postgres:$PGPASSWORD@$PGHOST:$PGPORT/postgres"
export SECRET_KEY_BASE=$(openssl rand -hex 64)
export TANGO_ENCRYPTION_KEY=$(openssl rand -base64 32)
export FIXTURE=$fixture RELEASE_TMP=$root/tmp
mkdir "$RELEASE_TMP"
cleanup() {
  set +e
  for pid in $(jobs -pr); do kill "$pid"; done
  wait
  if [[ -f db/postmaster.pid ]]; then pg_ctl -D db -m immediate -w stop || exit 1; fi
  cd /
  rm -rf "$root" || exit 1
  [[ ! -e $root ]] || exit 1
}
trap cleanup EXIT
trap 'echo "Rehearsal failed at line $LINENO" >&2' ERR
initdb -N -D db -U postgres -A scram-sha-256 --pwfile=<(echo "$PGPASSWORD") --locale=C -E UTF8 >/dev/null
pg_ctl -D db -o "-k $root -h $PGHOST -p $PGPORT -c timezone=Etc/UTC" -l "$root/pg.log" -w start
pg_restore --no-owner --no-acl -e -d postgres "$dump"
sql() { psql -XAtq -v ON_ERROR_STOP=1 -c "$1"; }
web() {
  GOODBASE_WORKLOADS=goodbase_web PORT=$2 "$1/bin/goodbase" eval 'Code.require_file("web.exs", System.fetch_env!("FIXTURE"))' >"$2.log" 2>&1 &
  web_pid=$!
}
request() { curl -sS --max-time 4 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/$2"; }
ready() {
  for _ in {1..100}; do
    if [[ $(request "$1" api/v1/openapi 2>/dev/null) == 200 ]]; then return; fi
    kill -0 "$web_pid" || break
    sleep .1
  done
  echo "Web release failed to become ready on port $1" >&2
  exit 1
}
web "$old" 49121
old_pid=$web_pid
ready 49121
traffic() {
  while [[ ! -f stop ]]; do
    port=$(cat active)
    [[ $(request "$port" api/v1/openapi) == 200 ]] || exit 1
    echo "$port" >>hits
    sleep .15
  done
}
echo 49121 >active
traffic &
client=$!
worker() {
  echo "Running $1" >&3
  STEP=$1 "$new/bin/goodbase" eval 'Code.require_file("worker.exs", System.fetch_env!("FIXTURE"))'
}
exec 3>&1
openssl rand 32 >seed
sql "CREATE TABLE sample AS SELECT account_id, item, 0 AS copies FROM generate_series(1,2) account_id CROSS JOIN generate_series(1,3) item"
if worker unsigned >unsigned.log 2>&1; then exit 1; fi
[[ $(sql "select to_regclass('data_migration_runs')") == "" ]]
grep -q MatchError unsigned.log
grep -q GoodBase.Release.migrate unsigned.log
worker migrate >migrate.log 2>&1
sql "INSERT INTO accounts (id,name,slug,inserted_at,updated_at)
     VALUES (gen_random_uuid(),'Rotation','rotation',now(),now())"
web "$new" 49122
ready 49122
[[ $(request 49122 health/ready) == 200 ]]
assert_feature_gated_before_migration() {
  sql 'UPDATE sample SET copies=1 WHERE account_id=1'
  [[ $(request 49122 feature) == 404 ]]
  sql 'UPDATE sample SET copies=0 WHERE account_id=1'
}
assert_feature_gated_before_migration
echo 49122 >next
mv next active
until grep -q 49122 hits; do kill -0 "$client"; sleep .1; done
kill "$old_pid"
wait "$old_pid" || [[ $? == 143 ]]
assert_sql() {
  local actual
  actual=$(sql "$1")
  [[ $actual == "$2" ]] || { echo "Expected $2, got $actual" >&2; exit 1; }
}
effects() {
  assert_sql "SELECT string_agg(copies::text,'' ORDER BY account_id,item) FROM sample" "$1"
}
run_state() {
  assert_sql "SELECT concat_ws('/',r.status,r.progress,r.token,r.cursor->>'value')
    FROM data_migration_runs r JOIN data_migration_definitions d ON d.id=r.definition_id
    WHERE d.owner='$1'" "$2"
}
hidden() { [[ $(request 49122 feature) == 404 ]]; }
worker unverified >unverified.log 2>&1
hidden
assert_sql "SELECT count(*) FROM data_migration_runs" 0
assert_sql "SELECT count(*) FROM plugin_installations" 0
effects 000000
worker fail >fail.log 2>&1
hidden
run_state goodbase.plugin_sync completed/1/1
run_state rehearsal failed/0/1
effects 000000
status=0
worker crash >crash.log 2>&1 || status=$?
[[ $status == 77 ]]
hidden
run_state rehearsal running/1/3/1
effects 100000
sql "UPDATE data_migration_runs SET lease_expires_at=now()-interval '1 second' WHERE status='running'"
worker retry >retry.log 2>&1
verify() {
  run_state goodbase.plugin_sync completed/1/1
  run_state rehearsal completed/3/5/2
  effects 111000
  assert_sql "SELECT count(*) FROM data_migration_receipts WHERE phase='postdeploy'" 1
  [[ $(curl -fsS --max-time 4 http://127.0.0.1:49122/feature) == '[[1],[2],[3]]' ]]
}
verify
worker retry >replay.log 2>&1
verify
worker stale >stale.log 2>&1 &
stale=$!
for _ in {1..100}; do
  [[ ! -f suspended ]] || break
  sleep .1
done
[[ -f suspended ]]
worker supersede >supersede.log 2>&1
touch resume
wait "$stale"
[[ -f fenced ]]
verify
assert_sql "SELECT count(*) FROM data_migration_receipts WHERE phase='postdeploy_started'" 1
binding="FROM plugin_bindings b JOIN accounts a ON a.id=b.account_id
  WHERE a.slug='rotation' AND b.plugin_id='demo.rotation' AND b.enabled"
assert_sql "SELECT count(*) $binding" 1
generation=$(sql "SELECT source_generation $binding")
sql "DELETE FROM plugin_bindings WHERE plugin_id='demo.rotation'
     AND account_id=(SELECT id FROM accounts WHERE slug='rotation')"
assert_sql "SELECT count(*) $binding" 0
worker repair >repair.log 2>&1
assert_sql "SELECT source_generation $binding" "$generation"
assert_sql "SELECT count(DISTINCT plan_digest) FROM data_migration_deployments" 1
assert_sql "SELECT count(*) FROM data_migration_receipts WHERE phase='postdeploy'" 2
effects 111000
touch stop
wait "$client"
grep -q 49121 hits
sql "SELECT row_to_json(e) FROM data_migration_events e" >events.log
if grep -Fq -e private-payload-49120 -e "$PGPASSWORD" -e "$SECRET_KEY_BASE" ./*.log; then
  echo "Sensitive data in rehearsal output" >&2
  exit 1
fi
sort hits | uniq -c
echo "Verified rollback, recovery, replay, stale rejection and redaction"
