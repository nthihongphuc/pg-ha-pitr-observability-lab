# PostgreSQL 16 HA Failover & pgBackRest PITR Operations Runbook

This runbook documents production-grade Standard Operating Procedures (SOPs) verified in the `pg-ha-pitr-observability-lab` environment.

---

## 1. Pre-Incident Health Verification

Before performing planned maintenance or chaos drills, confirm baseline cluster health:

```bash
# Confirm all services are healthy
docker compose -p pgha ps

# Verify streaming replication and zero replay lag
bash scripts/verify_replication.sh

# Validate pgBackRest stanza and WAL archiving pipeline
docker compose -p pgha exec -T -u postgres pg-primary pgbackrest --stanza=main check
docker compose -p pgha exec -T -u postgres pg-primary pgbackrest --stanza=main info
```

Expected baseline invariants:
- `pg-primary`: `pg_is_in_recovery() = f`, `pg_stat_replication.state = 'streaming'`, `replay_lag_bytes = 0`.
- `pg-standby`: `pg_is_in_recovery() = t`, actively streaming from physical replication slot `standby_slot`.
- Prometheus: `pg_up == 1` for both `postgres-primary` and `postgres-standby` jobs.

---

## 2. Point-in-Time Recovery (PITR) SOP — Accidental DDL/DML Disaster

### Trigger Criteria
- Accidental `DROP TABLE`, `TRUNCATE`, or unguarded `UPDATE`/`DELETE` committed on primary.
- Logical corruption where streaming replication has already replicated the destructive WAL to hot standbys.

### Recovery Procedure

1. **Identify exact UTC recovery timestamp (`T_BEFORE_DROP`)**:
   - Inspect PostgreSQL logs (`log_line_prefix`, `log_min_duration_statement`) or audit tables to locate the timestamp immediately prior to the destructive transaction.
2. **Force current WAL segment archival** (if primary is online and WAL spanning the incident is still active):
   ```sql
   SELECT pg_switch_wal();
   ```
3. **Restore to an isolated recovery directory (never overwrite live `$PGDATA` blindly)**:
   ```bash
   pgbackrest --stanza=main \
     --pg1-path=/var/lib/postgresql/pitr_recovery \
     --type=time \
     --target="<YYYY-MM-DD HH:MM:SS.US+00>" \
     --target-action=promote \
     restore
   ```
4. **Boot the isolated PostgreSQL instance with archiving disabled (`archive_mode=off`)**:
   - Prevents the temporary recovery instance from pushing divergent timeline WAL into the production pgBackRest repository.
   ```bash
   pg_ctl -D /var/lib/postgresql/pitr_recovery \
     -l /tmp/pitr_recovery.log \
     -o "-p 5439 -k /tmp -c listen_addresses='' -c archive_mode=off -c shared_preload_libraries=''" \
     start
   ```
5. **Validate recovered data integrity**:
   - Wait for `SELECT pg_is_in_recovery();` to return `f`.
   - Verify affected tables exist, row counts and financial checksums match pre-incident expectations, and post-incident mutations are absent.
6. **Choose extraction vs full cutover**:
   - **Targeted table recovery**: `pg_dump -h /tmp -p 5439 -t retail_demo.critical_ledger` and restore cleanly into primary.
   - **Full cluster cutover**: quiesce application writes, swap restored `$PGDATA`, re-enable `archive_mode=on`, run `pgbackrest --stanza=main stanza-upgrade` if needed, and rebuild standbys via `pg_basebackup`.

Automated verification script:
```bash
bash scripts/drill_pitr_pgbackrest.sh
```

---

## 3. Controlled Failover & Standby Promotion SOP

### Trigger Criteria
- Unrecoverable `pg-primary` host failure, storage corruption, or planned primary replacement.

### Promotion Procedure

1. **Fence the failed primary** (prevent split-brain writes):
   ```bash
   docker compose -p pgha stop pg-primary
   ```
2. **Check standby replay completion** (confirm WAL receiver finished replaying buffered WAL):
   ```sql
   SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn();
   ```
3. **Promote `pg-standby` to Primary**:
   ```bash
   docker compose -p pgha exec -T -u postgres pg-standby \
     pg_ctl -D /var/lib/postgresql/data promote
   ```
4. **Verify promotion and timeline transition**:
   ```sql
   SELECT pg_is_in_recovery();                        -- expected: f
   SELECT timeline_id FROM pg_control_checkpoint();   -- expected: incremented (e.g., 1 -> 2)
   ```
5. **Redirect PgBouncer / application traffic** to the promoted primary and execute a canary write (`INSERT`) to validate end-to-end read/write availability.
6. **Post-Failover Re-synchronization of Former Primary**:
   - Rejoin the former primary as a Timeline 2 hot standby without a full `pg_basebackup` using the `pg_rewind` procedure in [Section 4](#4-post-failover-primary-rejoin-sop-pg_rewind) (`bash scripts/drill_pg_rewind.sh`), or re-seed cleanly via `pg_basebackup -R` if required WAL segments have been recycled.
   - To reset this local Docker lab back to its initial Timeline 1 topology, run `docker compose -p pgha down -v && docker compose -p pgha up -d`.

Automated verification script:
```bash
bash scripts/drill_failover.sh
```

---

## 4. Post-Failover Primary Rejoin SOP (`pg_rewind`)

After an unplanned or controlled failover where `pg-standby` promotes from Timeline 1 to Timeline 2, `pg_rewind` re-synchronizes the former primary (`pg-primary`) at the block delta level instead of transferring an entire multi-terabyte `pg_basebackup`.

### Prerequisites (PostgreSQL 16)
1. **Hint-bit WAL logging or data checksums**: `wal_log_hints = on` MUST be enabled in `config/postgres/postgresql.conf` (or the cluster must be initialized with `initdb --data-checksums`), alongside `full_page_writes = on`. Without one of these, `pg_rewind` refuses to rewind diverged pages.
2. **Clean-Shutdown Rule**: The offline target data directory (`pg-primary` `$PGDATA`) MUST be cleanly shut down (`pg_controldata` reports `Database cluster state: shut down`). Stop the former primary with `SIGINT` (`docker compose -p pgha stop pg-primary` or `pg_ctl -m fast stop`). If the former primary suffered an unclean crash (`in production`), PostgreSQL 13+ `pg_rewind` invokes single-user crash recovery automatically (unless `--no-ensure-shutdown` is specified) before rewinding.
3. **WAL Availability**: WAL segments back to the last common checkpoint before timeline divergence must still exist in the target's `pg_wal/` (protected by `wal_keep_size = '256MB'`) or be retrievable via `restore_command`.
4. **Source Server Post-Promotion Checkpoint**: The newly promoted primary (`pg-standby`) must complete at least one `CHECKPOINT` on Timeline 2 so `pg_control` and modified relation pages reflect the new timeline.
5. **Least-Privilege `pg_rewind` Grants (`scram-sha-256`, zero `trust`)**: Rather than exposing superuser credentials over TCP, `01-init-roles.sh` grants the four official PostgreSQL 16 catalog functions to `replicator` (`NOSUPERUSER NOCREATEDB NOCREATEROLE REPLICATION`) in both `postgres` and `retail_ops`:
   ```sql
   GRANT EXECUTE ON FUNCTION pg_catalog.pg_ls_dir(text, boolean, boolean) TO replicator;
   GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_file(text, boolean) TO replicator;
   GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text) TO replicator;
   GRANT EXECUTE ON FUNCTION pg_catalog.pg_read_binary_file(text, bigint, bigint, boolean) TO replicator;
   ```

### Step-by-Step Rejoin Procedure

1. **Confirm `wal_log_hints = on` and fence/stop the former primary cleanly**:
   ```bash
   docker compose -p pgha stop pg-primary
   ```
2. **Promote `pg-standby`, flush `CHECKPOINT`, clear stale standby auto-config, and create a reverse replication slot**:
   ```bash
   docker compose -p pgha exec -T -u postgres pg-standby pg_ctl -D /var/lib/postgresql/data promote
   docker compose -p pgha exec -T -u postgres pg-standby psql -d retail_ops \
     -c "ALTER SYSTEM RESET primary_conninfo;" \
     -c "ALTER SYSTEM RESET primary_slot_name;" \
     -c "SELECT pg_reload_conf();" \
     -c "CHECKPOINT;" \
     -c "SELECT pg_create_physical_replication_slot('rejoined_primary_slot');"
   ```
3. **Execute `pg_rewind` against the offline former primary `$PGDATA`** (using an ephemeral container so `pg-primary` stays stopped while its volume is rewound):
   ```bash
   docker compose -p pgha run --rm --no-deps -T -u postgres \
     -e PGPASSWORD="$REPLICATOR_PASSWORD" \
     --entrypoint bash pg-primary -c '
       PGDATA="/var/lib/postgresql/data"
       pg_controldata "$PGDATA" | grep -E "Database cluster state|Latest checkpoint'\''s TimeLineID"
       pg_rewind \
         --target-pgdata="$PGDATA" \
         --source-server="host=pg-standby port=5432 user=replicator dbname=postgres sslmode=prefer" \
         --progress
     '
   ```
4. **Configure `pg-primary` as a Timeline 2 Hot Standby of `pg-standby`**:
   - Create a `chmod 0600` `${PGDATA}/.pgpass` entry for `pg-standby:5432:*:replicator:<password>` (keeping credentials out of `postgresql.auto.conf`).
   - Create `${PGDATA}/standby.signal`.
   - Strip any copied `primary_conninfo` / `primary_slot_name` from `pg-standby` and write reverse standby parameters to `${PGDATA}/postgresql.auto.conf`:
     ```ini
     primary_conninfo = 'host=pg-standby port=5432 user=replicator passfile=/var/lib/postgresql/data/.pgpass sslmode=prefer application_name=pg-primary-rejoined'
     primary_slot_name = 'rejoined_primary_slot'
     recovery_target_timeline = 'latest'
     ```
5. **Start `pg-primary` back up**:
   ```bash
   docker compose -p pgha start pg-primary
   ```

### Post-Rejoin Verification SQL

Run on **rejoined `pg-primary`** (now Hot Standby on Timeline 2):
```sql
SELECT pg_is_in_recovery();                          -- expected: t
SELECT status, received_tli FROM pg_stat_wal_receiver; -- expected: streaming, 2
```

Run on **promoted `pg-standby`** (now Primary on Timeline 2):
```sql
SELECT pg_is_in_recovery();                          -- expected: f
SELECT timeline_id FROM pg_control_checkpoint();     -- expected: 2
SELECT application_name, state, sync_state,
       COALESCE(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0) AS lag_bytes
FROM pg_stat_replication;                            -- expected: pg-primary-rejoined | streaming | async | 0
```

Automated end-to-end verification script (simulates genuine Timeline 1 async divergence, executes real block-level `pg_rewind`, verifies diverged writes are discarded, and validates live reverse Timeline 2 streaming):
```bash
bash scripts/drill_pg_rewind.sh
```

---

## 5. SRE Alert Response Matrix

| Alert Name | Severity | Threshold | Immediate DBRE Triage |
|---|---|---|---|
| `PostgreSQLDown` | `critical` | `pg_up == 0` for `30s` | Check container/node health, inspect PostgreSQL logs, execute failover SOP if primary is dead. |
| `PostgreSQLReplicationLagHigh` | `critical` | `> 30s` or `> 100 MiB` for `1m` | Inspect `pg_stat_replication`, replication slot retention, standby disk I/O, and hot standby lock conflicts. |
| `PostgreSQLConnectionSaturation` | `warning` | `> 80%` of `max_connections` for `2m` | Inspect `SHOW POOLS;` on PgBouncer, detect direct unpooled clients bypassing PgBouncer, check idle-in-tx leaks. |
| `PostgreSQLXidWraparoundRisk` | `critical` | `> 50%` of `2^31` XID limit for `5m` | Identify oldest `relfrozenxid` tables, terminate blocking prepared/idle transactions, run manual `VACUUM FREEZE`. |
| `PostgreSQLLongRunningTransaction` | `warning` | `> 300s` for `1m` | Query `pg_stat_activity` + `pg_locks`; inspect blockers and terminate stale `idle in transaction` sessions. |
| `PostgreSQLDeadTupleBloat` | `warning` | `> 25%` dead tuples & `> 10k` dead rows for `10m` | Tune table-level `autovacuum_vacuum_scale_factor`, check long-running snapshots blocking dead tuple cleanup. |
| `PostgreSQLCacheHitRatioLow` | `warning` | `< 90%` over `5m` under active reads | Inspect `pg_stat_statements` top I/O queries, verify missing indexes causing sequential scans, evaluate `shared_buffers`. |
