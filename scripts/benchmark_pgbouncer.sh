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
PGBOUNCER_HOST_PORT="${PGBOUNCER_PORT:-16432}"
SCALE="${PGBENCH_SCALE:-10}"
CLIENTS="${PGBENCH_CLIENTS:-64}"
BURST_CLIENTS="${PGBENCH_BURST_CLIENTS:-120}"
THREADS="${PGBENCH_THREADS:-4}"
DURATION="${PGBENCH_DURATION:-10}"
COMPOSE=(docker compose -p "$PROJECT" -f "${ROOT_DIR}/docker-compose.yml")

echo "=== [DRILL 2] PgBouncer vs Direct PostgreSQL Benchmark (Project: ${PROJECT}) ==="
echo "Parameters: scale=${SCALE}, clients=${CLIENTS} (burst=${BURST_CLIENTS} > max_connections=100), threads=${THREADS}, duration=${DURATION}s"
echo "PgBouncer host mapping: 127.0.0.1:${PGBOUNCER_HOST_PORT} -> pgbouncer:6432 (POOL_MODE=transaction, DEFAULT_POOL_SIZE=20)"

echo "--- Initializing pgbench tables (scale=${SCALE}) as '${APP_USER}' ---"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    pgbench -i -s "$SCALE" -q -h pg-primary -p 5432 -U "$APP_USER" "$PG_DB"

echo ""
echo "--- Test A: High-concurrency OLTP (-c ${CLIENTS} -j ${THREADS} -T ${DURATION} -M simple) DIRECT to pg-primary:5432 ---"
DIRECT_OUT=$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    pgbench -h pg-primary -p 5432 -U "$APP_USER" \
    -c "$CLIENTS" -j "$THREADS" -T "$DURATION" -M simple "$PG_DB" 2>&1)
echo "$DIRECT_OUT"

echo ""
echo "--- Test B: High-concurrency OLTP (-c ${CLIENTS} -j ${THREADS} -T ${DURATION} -M simple) VIA pgbouncer:6432 ---"
POOLED_OUT=$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    pgbench -h pgbouncer -p 6432 -U "$APP_USER" \
    -c "$CLIENTS" -j "$THREADS" -T "$DURATION" -M simple "$PG_DB" 2>&1)
echo "$POOLED_OUT"

echo ""
echo "--- Test C: Over-subscription burst (-c ${BURST_CLIENTS} > max_connections=100) VIA pgbouncer:6432 ---"
BURST_OUT=$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    pgbench -h pgbouncer -p 6432 -U "$APP_USER" \
    -c "$BURST_CLIENTS" -j "$THREADS" -T "$DURATION" -M simple "$PG_DB" 2>&1)
echo "$BURST_OUT"

echo ""
echo "--- PgBouncer Live Pool Statistics (SHOW POOLS) ---"
POOLS_OUT=$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    psql -h pgbouncer -p 6432 -U "$APP_USER" -d pgbouncer -c "SHOW POOLS;")
echo "$POOLS_OUT"

DIRECT_TPS=$(echo "$DIRECT_OUT" | awk -F'=' '/^tps =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
DIRECT_LAT=$(echo "$DIRECT_OUT" | awk -F'=' '/^latency average =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
DIRECT_FAIL=$(echo "$DIRECT_OUT" | awk -F':' '/^number of failed transactions:/{sub(/^[ \t]+/, "", $2); sub(/[^0-9].*$/, "", $2); print $2; exit}')
POOLED_TPS=$(echo "$POOLED_OUT" | awk -F'=' '/^tps =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
POOLED_LAT=$(echo "$POOLED_OUT" | awk -F'=' '/^latency average =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
POOLED_FAIL=$(echo "$POOLED_OUT" | awk -F':' '/^number of failed transactions:/{sub(/^[ \t]+/, "", $2); sub(/[^0-9].*$/, "", $2); print $2; exit}')
BURST_TPS=$(echo "$BURST_OUT" | awk -F'=' '/^tps =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
BURST_LAT=$(echo "$BURST_OUT" | awk -F'=' '/^latency average =/{gsub(/[^0-9.]/, "", $2); print $2; exit}')
BURST_FAIL=$(echo "$BURST_OUT" | awk -F':' '/^number of failed transactions:/{sub(/^[ \t]+/, "", $2); sub(/[^0-9].*$/, "", $2); print $2; exit}')

echo ""
echo "==================== BENCHMARK SUMMARY ===================="
printf "%-38s | %12s | %14s | %8s\n" "Target / Workload" "TPS" "Avg Latency" "Failed"
printf "%-38s-+-%12s-+-%14s-+-%8s\n" "--------------------------------------" "------------" "--------------" "--------"
printf "%-38s | %12s | %11s ms | %8s\n" "Direct pg-primary (${CLIENTS} clients)" "${DIRECT_TPS}" "${DIRECT_LAT}" "${DIRECT_FAIL:-?}"
printf "%-38s | %12s | %11s ms | %8s\n" "PgBouncer pooled (${CLIENTS} -> 20 sv)" "${POOLED_TPS}" "${POOLED_LAT}" "${POOLED_FAIL:-?}"
printf "%-38s | %12s | %11s ms | %8s\n" "PgBouncer burst (${BURST_CLIENTS} > max_conn 100)" "${BURST_TPS}" "${BURST_LAT}" "${BURST_FAIL:-?}"
echo "==========================================================="

if [ -z "$DIRECT_TPS" ] || [ -z "$POOLED_TPS" ] || [ -z "$BURST_TPS" ]; then
    echo "FAIL: Missing TPS measurement from pgbench output." >&2
    exit 1
fi

if [ "${DIRECT_FAIL:-1}" != "0" ] || [ "${POOLED_FAIL:-1}" != "0" ] || [ "${BURST_FAIL:-1}" != "0" ]; then
    echo "FAIL: Expected 0 failed transactions across all workloads (direct=${DIRECT_FAIL}, pooled=${POOLED_FAIL}, burst=${BURST_FAIL})." >&2
    exit 1
fi

echo "=== PASS: PgBouncer transaction pooling benchmark completed (0 failed transactions) ==="
