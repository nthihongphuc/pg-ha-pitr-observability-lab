#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$ROOT_DIR"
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
REPL_USER="${REPLICATOR_USER:-replicator}"
REPL_PASS="${REPLICATOR_PASSWORD:-CHANGE_ME_LOCAL_REPL_PWD}"
REJOIN_SLOT="rejoined_primary_slot"
COMPOSE=(docker compose -p "$PROJECT" -f docker-compose.yml)

echo "=== [DRILL 5] Post-Failover Primary Rejoin via pg_rewind (Project: ${PROJECT}) ==="

echo "--- Step 1: Verify wal_log_hints=on and active Timeline 1 streaming replication ---"
WAL_LOG_HINTS=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SHOW wal_log_hints;")
PRIMARY_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();")
STANDBY_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();")
TL_BEFORE=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SELECT timeline_id FROM pg_control_checkpoint();")
REPL_STATE=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SELECT state FROM pg_stat_replication WHERE state = 'streaming' LIMIT 1;")

echo "pg-primary wal_log_hints         : ${WAL_LOG_HINTS}"
echo "pg-primary pg_is_in_recovery()   : ${PRIMARY_RECOVERY} (timeline ${TL_BEFORE})"
echo "pg-standby pg_is_in_recovery()   : ${STANDBY_RECOVERY}"
echo "pg-primary replication state     : ${REPL_STATE:-NONE}"

if [ "$WAL_LOG_HINTS" != "on" ]; then
    echo "FAIL: wal_log_hints must be 'on' for pg_rewind without initdb data_checksums." >&2
    exit 1
fi

if [ "$PRIMARY_RECOVERY" != "f" ] || [ "$STANDBY_RECOVERY" != "t" ] || [ "$REPL_STATE" != "streaming" ]; then
    echo "FAIL: Expected active primary (f) streaming to hot standby (t) before rewind drill." >&2
    exit 1
fi

echo "--- Step 2: Insert pre-failover marker row on pg-primary and confirm standby sync ---"
PRE_TOKEN="pre-rewind-sync-$(date -u +%Y%m%dT%H%M%SZ)-$$"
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
echo "Confirmed pre-failover row on pg-standby : ${SYNCED}"

echo "--- Step 3: Simulate async-lag WAL divergence on TL ${TL_BEFORE} and cleanly stop pg-primary ---"
# Sever standby walreceiver cleanly so an un-replicated Timeline 1 write on pg-primary creates
# genuine WAL divergence past the failover switchpoint (forcing a real block-level pg_rewind).
"${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET primary_conninfo = '';" \
    -c "SELECT pg_reload_conf();" >/dev/null

WALRCV_COUNT="1"
for _ in $(seq 1 20); do
    WALRCV_COUNT=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc "SELECT COUNT(*) FROM pg_stat_wal_receiver;")
    if [ "$WALRCV_COUNT" = "0" ]; then
        break
    fi
    sleep 0.2
done

if [ "$WALRCV_COUNT" != "0" ]; then
    echo "FAIL: Expected pg-standby walreceiver to disconnect before simulating divergence." >&2
    exit 1
fi

DIVERGENT_TOKEN="divergent-tl1-unreplicated-$(date -u +%Y%m%dT%H%M%SZ)-$$"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-primary \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-primary-diverged', '${DIVERGENT_TOKEN}');"
echo "Inserted un-replicated TL ${TL_BEFORE} divergent row on pg-primary : ${DIVERGENT_TOKEN}"

# Clean SIGINT fast shutdown ensures pg_control is in DB_SHUTDOWNED state for pg_rewind
"${COMPOSE[@]}" stop pg-primary

echo "--- Step 4: Promote pg-standby to NEW Primary (Timeline ${TL_BEFORE} -> $((TL_BEFORE + 1))), write post-failover row, and CHECKPOINT ---"
"${COMPOSE[@]}" exec -T -u postgres pg-standby \
    pg_ctl -D /var/lib/postgresql/data promote

NEW_PRIMARY_RECOVERY="t"
for _ in $(seq 1 30); do
    NEW_PRIMARY_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "t")
    if [ "$NEW_PRIMARY_RECOVERY" = "f" ]; then
        break
    fi
    sleep 0.2
done

if [ "$NEW_PRIMARY_RECOVERY" != "f" ]; then
    echo "FAIL: pg-standby did not exit recovery mode after promotion." >&2
    exit 1
fi

# Confirm divergent row is NOT present on promoted pg-standby (true timeline divergence)
DIVERGENT_ON_NEW_PRIMARY=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc \
    "SELECT COUNT(*) FROM retail_demo.replication_probe WHERE payload = '${DIVERGENT_TOKEN}';")
if [ "$DIVERGENT_ON_NEW_PRIMARY" != "0" ]; then
    echo "FAIL: Expected divergent row to be absent on promoted pg-standby." >&2
    exit 1
fi

POST_TOKEN="post-failover-tl2-$(date -u +%Y%m%dT%H%M%SZ)-$$"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-standby \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-standby-new-primary', '${POST_TOKEN}');"

# Clear stale standby auto.conf settings on the promoted primary, flush CHECKPOINT for pg_rewind,
# and provision a dedicated physical replication slot for the rejoining former primary.
"${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM RESET primary_conninfo;" \
    -c "ALTER SYSTEM RESET primary_slot_name;" \
    -c "SELECT pg_reload_conf();" \
    -c "CHECKPOINT;" \
    -c "SELECT pg_create_physical_replication_slot('${REJOIN_SLOT}') WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = '${REJOIN_SLOT}');"

TL_NEW_PRIMARY=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
    psql -d "$PG_DB" -tAc "SELECT timeline_id FROM pg_control_checkpoint();")
echo "Promoted pg-standby pg_is_in_recovery() : ${NEW_PRIMARY_RECOVERY}"
echo "Promoted pg-standby timeline_id         : ${TL_NEW_PRIMARY}"
echo "Post-failover row inserted on Timeline  : ${POST_TOKEN}"

if [ "$TL_NEW_PRIMARY" -le "$TL_BEFORE" ]; then
    echo "FAIL: Expected promoted pg-standby timeline > ${TL_BEFORE}, got ${TL_NEW_PRIMARY}." >&2
    exit 1
fi

echo "--- Step 5: Execute real pg_rewind on offline pg-primary PGDATA targeting pg-standby ---"
REJOIN_START=$(date +%s.%N)
REWIND_START=$(date +%s.%N)

REWIND_OUTPUT=$("${COMPOSE[@]}" run --rm --no-deps -T -u postgres \
    -e PGPASSWORD="$REPL_PASS" \
    -e REPL_USER="$REPL_USER" \
    -e REJOIN_SLOT="$REJOIN_SLOT" \
    --entrypoint bash pg-primary -c '
        set -euo pipefail
        PGDATA="/var/lib/postgresql/data"

        echo "[pg_rewind] Inspecting offline target pg_control state:"
        pg_controldata "$PGDATA" | grep -E "Database cluster state|Latest checkpoint'\''s TimeLineID"

        echo "[pg_rewind] Running pg_rewind against source-server pg-standby as least-privilege user '\''${REPL_USER}'\''..."
        pg_rewind \
            --target-pgdata="$PGDATA" \
            --source-server="host=pg-standby port=5432 user=${REPL_USER} dbname=postgres sslmode=prefer" \
            --progress

        echo "[pg_rewind] Configuring standby.signal, 0600 .pgpass, and reverse primary_conninfo..."
        umask 077
        printf "pg-standby:5432:*:%s:%s\n" "$REPL_USER" "$PGPASSWORD" > "${PGDATA}/.pgpass"
        chmod 600 "${PGDATA}/.pgpass"

        touch "${PGDATA}/standby.signal"

        if [ -f "${PGDATA}/postgresql.auto.conf" ]; then
            grep -vE "^(primary_conninfo|primary_slot_name|recovery_target_timeline)[[:space:]]*=" \
                "${PGDATA}/postgresql.auto.conf" > "${PGDATA}/postgresql.auto.conf.tmp" || true
            mv "${PGDATA}/postgresql.auto.conf.tmp" "${PGDATA}/postgresql.auto.conf"
        fi

        cat >> "${PGDATA}/postgresql.auto.conf" <<EOF
primary_conninfo = '\''host=pg-standby port=5432 user=${REPL_USER} passfile=${PGDATA}/.pgpass sslmode=prefer application_name=pg-primary-rejoined'\''
primary_slot_name = '\''${REJOIN_SLOT}'\''
recovery_target_timeline = '\''latest'\''
EOF
        chmod 600 "${PGDATA}/postgresql.auto.conf"
        echo "[pg_rewind] Target PGDATA is ready to boot as Hot Standby on Timeline 2."
    ' 2>&1)

echo "$REWIND_OUTPUT"

REWIND_END=$(date +%s.%N)
REWIND_SECONDS=$(awk -v s="$REWIND_START" -v e="$REWIND_END" 'BEGIN { printf "%.2f", (e - s) }')
echo "Measured pg_rewind + standby config time : ${REWIND_SECONDS} seconds"

if ! echo "$REWIND_OUTPUT" | grep -q "rewinding from last common checkpoint"; then
    echo "FAIL: Expected genuine block-level pg_rewind ('rewinding from last common checkpoint')." >&2
    exit 1
fi

echo "--- Step 6: Start pg-primary back up and verify Timeline ${TL_NEW_PRIMARY} reverse Hot Standby streaming ---"
"${COMPOSE[@]}" start pg-primary

REJOINED_RECOVERY=""
for _ in $(seq 1 40); do
    REJOINED_RECOVERY=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
        psql -d "$PG_DB" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "")
    if [ "$REJOINED_RECOVERY" = "t" ]; then
        break
    fi
    sleep 0.5
done

if [ "$REJOINED_RECOVERY" != "t" ]; then
    echo "FAIL: Rejoined pg-primary did not start in Hot Standby mode (pg_is_in_recovery=${REJOINED_RECOVERY:-EMPTY})." >&2
    exit 1
fi

REVERSE_REPL_INFO=""
for _ in $(seq 1 30); do
    REVERSE_REPL_INFO=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -At -F '|' -c "
            SELECT application_name, state, sync_state, sent_lsn, replay_lsn,
                   COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0) AS lag_bytes
            FROM pg_stat_replication
            WHERE application_name = 'pg-primary-rejoined' AND state = 'streaming';
        " 2>/dev/null || echo "")
    if echo "$REVERSE_REPL_INFO" | grep -q "|streaming|"; then
        break
    fi
    sleep 0.5
done

if ! echo "$REVERSE_REPL_INFO" | grep -q "|streaming|"; then
    echo "FAIL: pg-standby does not show pg-primary-rejoined in state='streaming'." >&2
    exit 1
fi

REJOIN_END=$(date +%s.%N)
REJOIN_RTO=$(awk -v s="$REJOIN_START" -v e="$REJOIN_END" 'BEGIN { printf "%.2f", (e - s) }')

REJOINED_TLI=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "SELECT received_tli FROM pg_stat_wal_receiver LIMIT 1;")

echo "Reverse pg_stat_replication on pg-standby: ${REVERSE_REPL_INFO}"
echo "Rejoined pg-primary pg_is_in_recovery()  : ${REJOINED_RECOVERY}"
echo "Rejoined pg-primary received_tli         : ${REJOINED_TLI}"

if [ "$REJOINED_TLI" != "$TL_NEW_PRIMARY" ]; then
    echo "FAIL: Expected rejoined pg-primary on Timeline ${TL_NEW_PRIMARY}, got ${REJOINED_TLI:-EMPTY}." >&2
    exit 1
fi

# Verify post-failover row from Step 4 is ALREADY replicated onto rejoined pg-primary
POST_FOUND=""
for _ in $(seq 1 20); do
    POST_FOUND=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
        psql -d "$PG_DB" -tAc \
        "SELECT payload FROM retail_demo.replication_probe WHERE payload = '${POST_TOKEN}' LIMIT 1;")
    if [ "$POST_FOUND" = "$POST_TOKEN" ]; then
        break
    fi
    sleep 0.5
done

if [ "$POST_FOUND" != "$POST_TOKEN" ]; then
    echo "FAIL: Post-failover row '${POST_TOKEN}' not found on rejoined pg-primary." >&2
    exit 1
fi

# Verify diverged Timeline 1 row was ACTUALLY rewound/discarded on rejoined pg-primary
DIVERGENT_AFTER_REWIND=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc \
    "SELECT COUNT(*) FROM retail_demo.replication_probe WHERE payload = '${DIVERGENT_TOKEN}';")

# Insert a brand-new live write on pg-standby (new Primary) and verify reverse streaming to pg-primary
REVERSE_TOKEN="reverse-stream-tl2-$(date -u +%Y%m%dT%H%M%SZ)-$$"
"${COMPOSE[@]}" exec -T -e PGPASSWORD="$APP_PASS" pg-standby \
    psql -h 127.0.0.1 -U "$APP_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -c \
    "INSERT INTO retail_demo.replication_probe (source_node, payload) VALUES ('pg-standby-new-primary', '${REVERSE_TOKEN}');"

REVERSE_FOUND=""
for _ in $(seq 1 20); do
    REVERSE_FOUND=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
        psql -d "$PG_DB" -tAc \
        "SELECT payload FROM retail_demo.replication_probe WHERE payload = '${REVERSE_TOKEN}' LIMIT 1;")
    if [ "$REVERSE_FOUND" = "$REVERSE_TOKEN" ]; then
        break
    fi
    sleep 0.5
done

if [ "$REVERSE_FOUND" != "$REVERSE_TOKEN" ]; then
    echo "FAIL: Reverse live write '${REVERSE_TOKEN}' did not stream from pg-standby to pg-primary." >&2
    exit 1
fi

REVERSE_LAG="999"
for _ in $(seq 1 10); do
    REVERSE_LAG=$("${COMPOSE[@]}" exec -T -u postgres pg-standby \
        psql -d "$PG_DB" -tAc "
            SELECT COALESCE(MAX(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), -1)
            FROM pg_stat_replication
            WHERE application_name = 'pg-primary-rejoined';
        ")
    if [ "$REVERSE_LAG" = "0" ]; then
        break
    fi
    sleep 0.5
done

VERIFY_ALL_THREE=$("${COMPOSE[@]}" exec -T -u postgres pg-primary \
    psql -d "$PG_DB" -tAc "
        SELECT COUNT(*) FROM retail_demo.replication_probe
        WHERE payload IN ('${PRE_TOKEN}', '${POST_TOKEN}', '${REVERSE_TOKEN}');
    ")

echo ""
echo "================ PG_REWIND REJOIN DRILL RESULTS ================"
echo "wal_log_hints Verified                : ${WAL_LOG_HINTS}"
echo "Timeline Proof                        : TL ${TL_BEFORE} -> TL ${TL_NEW_PRIMARY} (rejoined received_tli=${REJOINED_TLI})"
echo "New Primary (pg-standby) Recovery     : ${NEW_PRIMARY_RECOVERY} (expected: f)"
echo "Rejoined Standby (pg-primary) Recovery: ${REJOINED_RECOVERY} (expected: t)"
echo "Reverse Streaming State               : streaming (lag_bytes=${REVERSE_LAG})"
echo "Diverged TL 1 Row Rewound/Discarded   : ${DIVERGENT_AFTER_REWIND} (expected: 0)"
echo "Pre + Post + Reverse Rows on Standby  : ${VERIFY_ALL_THREE} / 3"
echo "Measured pg_rewind Execution Time     : ${REWIND_SECONDS} seconds"
echo "Measured pg_rewind Rejoin RTO         : ${REJOIN_RTO} seconds"
echo "================================================================"

if [ "$VERIFY_ALL_THREE" != "3" ] || [ "$DIVERGENT_AFTER_REWIND" != "0" ] || [ "$REVERSE_LAG" != "0" ]; then
    echo "FAIL: Expected 3/3 probe rows, 0 diverged rows, and lag_bytes=0 on rejoined pg-primary." >&2
    exit 1
fi

echo "=== PASS: Former primary rewound via pg_rewind and streaming in reverse on Timeline ${TL_NEW_PRIMARY} ==="
