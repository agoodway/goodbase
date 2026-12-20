# Source in a dedicated shell before baseline, build, consume and compare.
set -euo pipefail
umask 077
[[ -z ${GB_PACKAGE_CLUSTER:-} ]]
GB_PACKAGE_CLUSTER=$(mktemp -d "${TMPDIR:-/tmp}"/gb-pg.XXXXXXXX)
export GB_PACKAGE_CLUSTER
pg=$GB_PACKAGE_CLUSTER
cleanup_cluster() {
  if [[ -f $pg/data/postmaster.pid ]]; then
    pg_ctl -D "$pg/data" -m immediate -w stop || return 1
  fi
  rm -rf "$pg"
}
trap cleanup_cluster EXIT
trap 'exit 1' INT TERM
unset PGSERVICE PGHOSTADDR PGOPTIONS PGDATABASE PGDATA DATABASE_URL SEARCH_REAL_PROVIDER_TEST CRM_PARITY_CAPTURE CRM_PARITY_VERIFY
export PGHOST=localhost PGUSER=postgres PGSSLMODE=verify-full
export PGPORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export PGPASSWORD=$(openssl rand -hex 24)
export PGSSLROOTCERT=$pg/ca.crt
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=fixture-ca \
  -keyout "$pg/ca.key" -out "$pg/ca.crt" 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost \
  -keyout "$pg/server.key" -out "$pg/server.csr" 2>/dev/null
openssl x509 -req -in "$pg/server.csr" -CA "$pg/ca.crt" -CAkey "$pg/ca.key" \
  -days 1 -extfile <(echo subjectAltName=DNS:localhost) -out "$pg/server.crt"
initdb -D "$pg/data" -U postgres --auth=scram-sha-256 --pwfile=<(echo "$PGPASSWORD") --locale=C -E UTF8 >/dev/null
cat >"$pg/data/pg_hba.conf" <<HBA
hostssl all all 127.0.0.1/32 scram-sha-256
HBA
cat >>"$pg/data/postgresql.conf" <<CONF
port=$PGPORT
listen_addresses='127.0.0.1'
unix_socket_directories='$pg'
timezone='UTC'
ssl=on
ssl_cert_file='$pg/server.crt'
ssl_key_file='$pg/server.key'
CONF
pg_ctl -D "$pg/data" -l "$pg/log" -w start
export GB_VECTOR=$(psql -XAt postgres -c "SELECT count(*) FROM pg_available_extensions WHERE name='vector'")
if [[ $GB_VECTOR == 1 ]]; then
  export SEARCH_VECTOR_TEST=1
else
  unset SEARCH_VECTOR_TEST
  echo "BLOCKED search: vector extension unavailable" >&2
fi
