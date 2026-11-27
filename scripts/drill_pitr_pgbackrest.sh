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
RECOVERY_DIR="/var/lib/postgresql/pitr_recovery"
RECOVERY_PORT="5439"
RECOVERY_LOG="/tmp/pitr_recovery.log"
COMPOSE=(docker compose -p "$PROJECT" -f "${ROOT_DIR}/docker-compose.yml")

cleanup_recovery() {
    "${COMPOSE[@]}" exec -T -u postgres pg-primary bash -c "
        export PATH=\"/usr/lib/postgresql/16/bin:\$PATH\"
        if [ -f '${RECOVERY_DIR}/postmaster.pid' ]; then
            pg_ctl -D '${RECOVERY_DIR}' -m immediate stop >/dev/null 2>&1 || true
        fi
        rm -rf '${RECOVERY_DIR:?}'/* '${RECOVERY_LOG}' >/dev/null 2>&1 || true
    " >/dev/null 2>&1 || true
}
trap cleanup_recovery EXIT

echo "=== [DRILL 3] pgBackRest Full + Incremental Backup & PITR Restore (Project: ${PROJECT}) ==="

echo "--- Step 1: Ensure retail_demo.critical_ledger exists with baseline rows ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -v ON_ERROR_STOP=1 -c "
    CREATE TABLE IF NOT EXISTS retail_demo.critical_ledger (
        entry_id BIGSERIAL PRIMARY KEY,
        account_ref VARCHAR(40) NOT NULL,
        delta_cents BIGINT NOT NULL,
        memo TEXT NOT NULL,
        recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    ALTER TABLE retail_demo.critical_ledger OWNER TO app_user;
    GRANT SELECT ON retail_demo.critical_ledger TO monitor_user;
    INSERT INTO retail_demo.critical_ledger (account_ref, delta_cents, memo)
    SELECT
        'ACCT-' || lpad(((gs - 1) % 5 + 1)::text, 3, '0'),
        CASE WHEN gs % 3 = 0 THEN -2500 ELSE 10000 END,
        'Baseline settlement entry #' || gs
    FROM generate_series(1, 15) AS gs
    WHERE NOT EXISTS (SELECT 1 FROM retail_demo.critical_ledger LIMIT 1);
"

echo "--- Step 2: Initialize and validate pgBackRest stanza 'main' ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary pgbackrest --stanza=main stanza-create
"${COMPOSE[@]}" exec -T -u postgres pg-primary pgbackrest --stanza=main check

echo "--- Step 3: Execute FULL backup via pgBackRest ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary pgbackrest --stanza=main --type=full backup

echo "--- Step 4: Insert pre-incremental canary ledger rows ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -v ON_ERROR_STOP=1 -c "
    INSERT INTO retail_demo.critical_ledger (account_ref, delta_cents, memo) VALUES
      ('ACCT-901', 50000, 'PITR-CANARY-1-PRE-INCR'),
      ('ACCT-902', 75000, 'PITR-CANARY-2-PRE-INCR'),
      ('ACCT-903', 25000, 'PITR-CANARY-3-PRE-INCR');
"

echo "--- Step 5: Execute INCREMENTAL backup via pgBackRest ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary pgbackrest --stanza=main --type=incr backup

echo "--- Step 6: Insert post-incremental WAL-only canary row & capture T_BEFORE_DROP ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -v ON_ERROR_STOP=1 -c "
    INSERT INTO retail_demo.critical_ledger (account_ref, delta_cents, memo)
    VALUES ('ACCT-999', 123456, 'PITR-CANARY-4-WAL-REPLAY');
"

EXPECTED_ROWS=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT COUNT(*) FROM retail_demo.critical_ledger;")
EXPECTED_SUM=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT COALESCE(SUM(delta_cents), 0) FROM retail_demo.critical_ledger;")
LAST_TX_TS=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT EXTRACT(EPOCH FROM MAX(recorded_at)) FROM retail_demo.critical_ledger;")

sleep 1
T_BEFORE_DROP=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US+00');")
TARGET_EPOCH=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT EXTRACT(EPOCH FROM TIMESTAMPTZ '${T_BEFORE_DROP}');")

echo "Pre-drop critical_ledger rows     : ${EXPECTED_ROWS}"
echo "Pre-drop critical_ledger checksum : ${EXPECTED_SUM} cents"
echo "Recorded UTC recovery target      : ${T_BEFORE_DROP}"

sleep 2

echo "--- Step 7: Simulate accidental DROP TABLE & post-drop corruption ---"
CORRUPTION_TOKEN="POST-DROP-CORRUPTION-$(date -u +%Y%m%dT%H%M%SZ)"
"${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "DROP TABLE retail_demo.critical_ledger;"
"${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-primary', '${CORRUPTION_TOKEN}');"
# Run pg_switch_wal() in a separate transaction AFTER the disaster commits so the
# post-target commit record is sealed inside the archived WAL segment.
SWITCHED_WAL=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT pg_walfile_name(pg_switch_wal());")
echo "Switched & archiving WAL segment  : ${SWITCHED_WAL}"
ARCHIVED_OK="0"
for _ in $(seq 1 20); do
    LAST_ARCHIVED=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
        "SELECT COALESCE(last_archived_wal, '') FROM pg_stat_archiver;")
    if [ "$LAST_ARCHIVED" = "$SWITCHED_WAL" ] || [[ "$LAST_ARCHIVED" > "$SWITCHED_WAL" ]]; then
        echo "Confirmed archived in pgBackRest  : ${LAST_ARCHIVED}"
        ARCHIVED_OK="1"
        break
    fi
    sleep 0.5
done

if [ "$ARCHIVED_OK" != "1" ]; then
    echo "FAIL: Timed out waiting for WAL segment ${SWITCHED_WAL} to archive into pgBackRest." >&2
    exit 1
fi

LIVE_EXISTS=$("${COMPOSE[@]}" exec -T -u postgres pg-primary psql -d "$PG_DB" -tAc \
    "SELECT COALESCE(to_regclass('retail_demo.critical_ledger')::text, 'MISSING');")
echo "Live pg-primary table state after disaster: ${LIVE_EXISTS}"
if [ "$LIVE_EXISTS" != "MISSING" ]; then
    echo "FAIL: Expected critical_ledger to be dropped on live primary." >&2
    exit 1
fi

echo "--- Step 8: Execute real pgBackRest PITR restore into isolated directory ---"
RTO_START=$(date +%s.%N)

"${COMPOSE[@]}" exec -T -u postgres pg-primary bash -c "
    set -euo pipefail
    export PATH=\"/usr/lib/postgresql/16/bin:\$PATH\"
    if [ -f '${RECOVERY_DIR}/postmaster.pid' ]; then
        pg_ctl -D '${RECOVERY_DIR}' -m immediate stop >/dev/null 2>&1 || true
    fi
    rm -rf '${RECOVERY_DIR:?}'/*
    mkdir -p '${RECOVERY_DIR}'
    chmod 700 '${RECOVERY_DIR}'
    pgbackrest --stanza=main \
        --pg1-path='${RECOVERY_DIR}' \
        --type=time \
        --target='${T_BEFORE_DROP}' \
        --target-action=promote \
        restore
"

echo "--- Step 9: Boot isolated PITR-recovered PostgreSQL instance on port ${RECOVERY_PORT} ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary bash -c "
    set -euo pipefail
    export PATH=\"/usr/lib/postgresql/16/bin:\$PATH\"
    cat <<'EOF' >> '${RECOVERY_DIR}/postgresql.auto.conf'

# Isolated PITR recovery overrides (prevent conflict with live primary & WAL repo)
port = ${RECOVERY_PORT}
unix_socket_directories = '/tmp'
listen_addresses = ''
archive_mode = off
shared_preload_libraries = ''
EOF
    if ! pg_ctl -D '${RECOVERY_DIR}' -l '${RECOVERY_LOG}' start; then
        echo '--- PITR recovery log ---' >&2
        cat '${RECOVERY_LOG}' >&2 || true
        exit 1
    fi
"

RECOVERED_STATE="t"
for _ in $(seq 1 60); do
    RECOVERED_STATE=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
        psql -h /tmp -p "${RECOVERY_PORT}" -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "starting")
    if [ "$RECOVERED_STATE" = "f" ]; then
        break
    fi
    sleep 0.5
done

RTO_END=$(date +%s.%N)

if [ "$RECOVERED_STATE" != "f" ]; then
    echo "FAIL: Recovered PostgreSQL instance did not promote within timeout." >&2
    "${COMPOSE[@]}" exec -T -u postgres pg-primary cat "${RECOVERY_LOG}" >&2 || true
    exit 1
fi

RTO_SECONDS=$(awk -v s="$RTO_START" -v e="$RTO_END" 'BEGIN { printf "%.2f", (e - s) }')
RPO_SECONDS=$(awk -v tx="$LAST_TX_TS" -v tgt="$TARGET_EPOCH" 'BEGIN { d = tgt - tx; if (d < 0) d = 0; printf "%.3f", d }')

echo "--- Step 10: Verify restored data integrity & absence of post-drop corruption ---"
RECOVERED_ROWS=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -h /tmp -p "${RECOVERY_PORT}" -d "$PG_DB" -tAc "SELECT COUNT(*) FROM retail_demo.critical_ledger;")
RECOVERED_SUM=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -h /tmp -p "${RECOVERY_PORT}" -d "$PG_DB" -tAc "SELECT COALESCE(SUM(delta_cents), 0) FROM retail_demo.critical_ledger;")
WAL_CANARY_FOUND=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -h /tmp -p "${RECOVERY_PORT}" -d "$PG_DB" -tAc "SELECT COUNT(*) FROM retail_demo.critical_ledger WHERE memo = 'PITR-CANARY-4-WAL-REPLAY';")
CORRUPTION_FOUND=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -h /tmp -p "${RECOVERY_PORT}" -d "$PG_DB" -tAc "SELECT COUNT(*) FROM retail_demo.replication_probe WHERE payload = '${CORRUPTION_TOKEN}';")

echo ""
echo "--- pgBackRest Repository Summary ---"
"${COMPOSE[@]}" exec -T -u postgres pg-primary pgbackrest --stanza=main info

echo ""
echo "================ PITR DRILL RESULTS ================"
echo "Recovery Target (UTC)          : ${T_BEFORE_DROP}"
echo "Recovered Rows / Expected      : ${RECOVERED_ROWS} / ${EXPECTED_ROWS}"
echo "Recovered Checksum / Expected  : ${RECOVERED_SUM} / ${EXPECTED_SUM} cents"
echo "Post-Incr WAL Canary Restored  : ${WAL_CANARY_FOUND} (expected: 1)"
echo "Post-Drop Corruption Present   : ${CORRUPTION_FOUND} (expected: 0)"
echo "Measured RTO                   : ${RTO_SECONDS} seconds"
echo "Measured RPO (WAL Precision)   : 0 transactions lost (target delta ${RPO_SECONDS}s)"
echo "===================================================="

if [ "$RECOVERED_ROWS" != "$EXPECTED_ROWS" ] \
    || [ "$RECOVERED_SUM" != "$EXPECTED_SUM" ] \
    || [ "$WAL_CANARY_FOUND" != "1" ] \
    || [ "$CORRUPTION_FOUND" != "0" ]; then
    echo "FAIL: PITR data integrity verification failed!" >&2
    exit 1
fi

echo "=== PASS: pgBackRest PITR restored dropped table with 100% row & checksum fidelity ==="
