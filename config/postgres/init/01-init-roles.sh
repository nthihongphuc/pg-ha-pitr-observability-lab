#!/usr/bin/env bash
set -euo pipefail

echo "[init-roles] Provisioning least-privilege PostgreSQL roles..."

psql -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" \
  --dbname "$POSTGRES_DB" \
  -v repl_user="${REPLICATOR_USER:-replicator}" \
  -v repl_pass="${REPLICATOR_PASSWORD}" \
  -v mon_user="${PG_MONITOR_USER:-monitor_user}" \
  -v mon_pass="${PG_MONITOR_PASSWORD}" \
  -v app_user="${APP_USER:-app_user}" \
  -v app_pass="${APP_USER_PASSWORD}" <<'EOSQL'
SELECT format(
  'CREATE ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE REPLICATION PASSWORD %L',
  :'repl_user', :'repl_pass'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'repl_user')
\gexec

SELECT format(
  'CREATE ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L',
  :'mon_user', :'mon_pass'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'mon_user')
\gexec

SELECT format('GRANT pg_monitor TO %I', :'mon_user')
\gexec

SELECT format(
  'CREATE ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD %L',
  :'app_user', :'app_pass'
)
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user')
\gexec

SELECT format('ALTER ROLE %I SET search_path TO retail_demo, public', :'app_user')
\gexec
EOSQL

# Grant least-privilege pg_rewind catalog functions to replicator in both 'postgres'
# and application databases (PostgreSQL 16 official non-superuser pg_rewind grants).
for target_db in postgres "$POSTGRES_DB"; do
  psql -v ON_ERROR_STOP=1 \
    --username "$POSTGRES_USER" \
    --dbname "$target_db" \
    -v repl_user="${REPLICATOR_USER:-replicator}" <<'EOSQL'
SELECT format('GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_dir(text, boolean, boolean) TO %I', :'repl_user')
\gexec
SELECT format('GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_file(text, boolean) TO %I', :'repl_user')
\gexec
SELECT format('GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text) TO %I', :'repl_user')
\gexec
SELECT format('GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text, bigint, bigint, boolean) TO %I', :'repl_user')
\gexec
EOSQL
done

echo "[init-roles] Roles provisioned successfully."
