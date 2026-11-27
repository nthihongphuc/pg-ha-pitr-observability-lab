#!/usr/bin/env bash
set -euo pipefail

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
PRIMARY_HOST="${PRIMARY_HOST:-pg-primary}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
REPLICATOR_USER="${REPLICATOR_USER:-replicator}"
REPLICATION_SLOT="${REPLICATION_SLOT:-standby_slot}"

mkdir -p "$PGDATA" /var/run/postgresql
chown -R postgres:postgres "$PGDATA" /var/run/postgresql
chmod 700 "$PGDATA"

if [ -z "$(ls -A "$PGDATA" 2>/dev/null)" ]; then
    echo "[standby-entrypoint] PGDATA is empty; waiting for ${PRIMARY_HOST}:${PRIMARY_PORT}..."
    until pg_isready -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U "$REPLICATOR_USER" >/dev/null 2>&1; do
        sleep 2
    done

    echo "[standby-entrypoint] Running pg_basebackup from ${PRIMARY_HOST}:${PRIMARY_PORT} with slot '${REPLICATION_SLOT}'..."
    export PGPASSWORD="${REPLICATOR_PASSWORD}"
    if ! gosu postgres pg_basebackup \
        -h "$PRIMARY_HOST" \
        -p "$PRIMARY_PORT" \
        -U "$REPLICATOR_USER" \
        -D "$PGDATA" \
        -Fp -Xs -P -R \
        -S "$REPLICATION_SLOT" \
        --create-slot; then
        echo "[standby-entrypoint] Slot '${REPLICATION_SLOT}' may already exist; retrying without --create-slot..."
        rm -rf "${PGDATA:?}"/*
        gosu postgres pg_basebackup \
            -h "$PRIMARY_HOST" \
            -p "$PRIMARY_PORT" \
            -U "$REPLICATOR_USER" \
            -D "$PGDATA" \
            -Fp -Xs -P -R \
            -S "$REPLICATION_SLOT"
    fi
    unset PGPASSWORD

    chown -R postgres:postgres "$PGDATA"
    chmod 700 "$PGDATA"
    echo "[standby-entrypoint] Base backup completed; standby.signal is ready."
else
    echo "[standby-entrypoint] Existing PGDATA detected; skipping pg_basebackup."
fi

echo "[standby-entrypoint] Starting PostgreSQL hot standby..."
exec gosu postgres postgres \
    -c config_file=/etc/postgresql/postgresql.conf \
    -c hba_file=/etc/postgresql/pg_hba.conf
