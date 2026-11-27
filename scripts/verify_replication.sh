#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [ -f "${ROOT_DIR}/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/.env"
    set +a
fi

PROJECT="${COMPOSE_PROJECT_NAME:-pgha}"
PG_DB="${POSTGRES_DB:-retail_ops}"
APP_USER="${APP_USER:-app_user}"
APP_PASS="${APP_USER_PASSWORD:-CHANGE_ME_LOCAL_APP_PWD}"
COMPOSE=(docker compose -p "$PROJECT" -f "${ROOT_DIR}/docker-compose.yml")

echo "=== [DRILL 1] Verifying PostgreSQL Streaming Replication (Project: ${PROJECT}) ==="

PRIMARY_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();")
STANDBY_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();")

echo "Primary pg_is_in_recovery(): ${PRIMARY_RECOVERY}"
echo "Standby pg_is_in_recovery(): ${STANDBY_RECOVERY}"

if [ "$PRIMARY_RECOVERY" != "f" ] || [ "$STANDBY_RECOVERY" != "t" ]; then
    echo "FAIL: Expected primary=f and standby=t." >&2
    exit 1
fi

echo "--- pg_stat_replication on pg-primary ---"
REPL_INFO=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -At -F '|' -c "
        SELECT application_name, state, sync_state, sent_lsn, replay_lsn,
               COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0) AS lag_bytes
        FROM pg_stat_replication;
    ")
echo "$REPL_INFO"

if ! echo "$REPL_INFO" | grep -q "|streaming|"; then
    echo "FAIL: No replication client in state='streaming'." >&2
    exit 1
fi

PROBE_TOKEN="repl-probe-$(date -u +%Y%m%dT%H%M%SZ)-$$"
echo "--- Inserting write probe '${PROBE_TOKEN}' on pg-primary as '${APP_USER}' ---"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-primary', '${PROBE_TOKEN}');"

echo "--- Waiting for probe to replicate to pg-standby ---"
FOUND=""
for _ in $(seq 1 20); do
    FOUND=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc \
        "SELECT payload FROM retail_demo.replication_probe WHERE payload = '${PROBE_TOKEN}' LIMIT 1;")
    if [ "$FOUND" = "$PROBE_TOKEN" ]; then
        break
    fi
    sleep 0.5
done

if [ "$FOUND" != "$PROBE_TOKEN" ]; then
    echo "FAIL: Probe row did not replicate to pg-standby within timeout." >&2
    exit 1
fi

# Allow standby status reply to update pg_stat_replication replay_lsn
LAG_BYTES="999"
for _ in $(seq 1 10); do
    LAG_BYTES=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
        psql -d "$PG_DB" -tAc \
        "SELECT COALESCE(MAX(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), -1) FROM pg_stat_replication;")
    if [ "$LAG_BYTES" = "0" ]; then
        break
    fi
    sleep 0.5
done

echo "Verified probe on pg-standby : ${FOUND}"
echo "Measured replay lag (bytes)  : ${LAG_BYTES}"

if [ "$LAG_BYTES" != "0" ]; then
    echo "FAIL: Expected replay lag_bytes = 0, got ${LAG_BYTES}." >&2
    exit 1
fi

echo "=== PASS: Streaming replication is active (state=streaming, replay_lag_bytes=0) ==="
