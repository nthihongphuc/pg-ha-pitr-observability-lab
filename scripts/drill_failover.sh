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

echo "=== [DRILL 4] Controlled Failover & Standby Promotion (Project: ${PROJECT}) ==="

echo "--- Step 1: Verify streaming replication sync before primary outage ---"
PRE_TOKEN="pre-failover-sync-$(date -u +%Y%m%dT%H%M%SZ)"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-primary', '${PRE_TOKEN}');"

SYNCED=""
for _ in $(seq 1 20); do
    SYNCED=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc \
        "SELECT payload FROM retail_demo.replication_probe WHERE payload = '${PRE_TOKEN}' LIMIT 1;")
    if [ "$SYNCED" = "$PRE_TOKEN" ]; then
        break
    fi
    sleep 0.5
done

if [ "$SYNCED" != "$PRE_TOKEN" ]; then
    echo "FAIL: Pre-failover marker did not replicate to pg-standby." >&2
    exit 1
fi

TL_BEFORE=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc "SELECT timeline_id FROM pg_control_checkpoint();")
echo "Standby pre-failover timeline  : ${TL_BEFORE}"
echo "Standby pre-failover sync row  : ${SYNCED}"

echo "--- Step 2: Stop pg-primary to simulate primary node failure ---"
"${COMPOSE[@]}" stop pg-primary

FAILOVER_START=$(date +%s.%N)

echo "--- Step 3: Promote pg-standby via pg_ctl promote ---"
"${COMPOSE[@]}" exec -T -u postgres pg-standby \
    pg_ctl -D /var/lib/postgresql/data promote

echo "--- Step 4: Wait for pg_is_in_recovery() = false on promoted node ---"
RECOVERY_STATE="t"
for _ in $(seq 1 30); do
    RECOVERY_STATE=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "t")
    if [ "$RECOVERY_STATE" = "f" ]; then
        break
    fi
    sleep 0.2
done

FAILOVER_END=$(date +%s.%N)
FAILOVER_RTO=$(awk -v s="$FAILOVER_START" -v e="$FAILOVER_END" 'BEGIN { printf "%.2f", (e - s) }')

if [ "$RECOVERY_STATE" != "f" ]; then
    echo "FAIL: pg-standby did not exit recovery mode." >&2
    exit 1
fi

TL_AFTER=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()), 8))::bit(32)::int;")

echo "--- Step 5: Execute live write (INSERT) on newly promoted pg-standby as '${APP_USER}' ---"
POST_TOKEN="post-failover-write-$(date -u +%Y%m%dT%H%M%SZ)"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-standby \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-standby-promoted', '${POST_TOKEN}');"

VERIFY_BOTH=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc \
    "SELECT COUNT(*) FROM retail_demo.replication_probe WHERE payload IN ('${PRE_TOKEN}', '${POST_TOKEN}');")

echo ""
echo "================ FAILOVER DRILL RESULTS ================"
echo "Promoted Node pg_is_in_recovery() : ${RECOVERY_STATE} (expected: f)"
echo "Timeline Transition               : ${TL_BEFORE} -> ${TL_AFTER}"
echo "Pre + Post Failover Rows Verified : ${VERIFY_BOTH} / 2"
echo "Measured Promotion RTO            : ${FAILOVER_RTO} seconds"
echo "========================================================"

if [ "$TL_AFTER" -le "$TL_BEFORE" ]; then
    echo "FAIL: Expected timeline increment (${TL_BEFORE} -> >${TL_BEFORE}), got ${TL_AFTER}." >&2
    exit 1
fi

if [ "$VERIFY_BOTH" != "2" ]; then
    echo "FAIL: Expected both pre-failover and post-failover rows on promoted node." >&2
    exit 1
fi

echo "=== PASS: Zero-error standby promotion and write acceptance verified ==="
