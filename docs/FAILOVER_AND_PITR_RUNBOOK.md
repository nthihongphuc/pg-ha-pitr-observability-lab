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
   - In production: run `pg_rewind` (if `wal_log_hints=on` or data checksums are enabled) or re-seed the former primary cleanly with `pg_basebackup -R` targeting the new primary, then re-attach it as a streaming standby.
   - In this local Docker lab: reset cleanly to initial topology with `docker compose -p pgha down -v && docker compose -p pgha up -d`.

Automated verification script:
```bash
bash scripts/drill_failover.sh
```

---

## 4. SRE Alert Response Matrix

| Alert Name | Severity | Threshold | Immediate DBRE Triage |
|---|---|---|---|
| `PostgreSQLDown` | `critical` | `pg_up == 0` for `30s` | Check container/node health, inspect PostgreSQL logs, execute failover SOP if primary is dead. |
| `PostgreSQLReplicationLagHigh` | `critical` | `> 30s` or `> 100 MiB` for `1m` | Inspect `pg_stat_replication`, replication slot retention, standby disk I/O, and hot standby lock conflicts. |
| `PostgreSQLConnectionSaturation` | `warning` | `> 80%` of `max_connections` for `2m` | Inspect `SHOW POOLS;` on PgBouncer, detect direct unpooled clients bypassing PgBouncer, check idle-in-tx leaks. |
| `PostgreSQLXidWraparoundRisk` | `critical` | `> 50%` of `2^31` XID limit for `5m` | Identify oldest `relfrozenxid` tables, terminate blocking prepared/idle transactions, run manual `VACUUM FREEZE`. |
| `PostgreSQLLongRunningTransaction` | `warning` | `> 300s` for `1m` | Query `pg_stat_activity` + `pg_locks`; inspect blockers and terminate stale `idle in transaction` sessions. |
| `PostgreSQLDeadTupleBloat` | `warning` | `> 25%` dead tuples & `> 10k` dead rows for `10m` | Tune table-level `autovacuum_vacuum_scale_factor`, check long-running snapshots blocking dead tuple cleanup. |
| `PostgreSQLCacheHitRatioLow` | `warning` | `< 90%` over `5m` under active reads | Inspect `pg_stat_statements` top I/O queries, verify missing indexes causing sequential scans, evaluate `shared_buffers`. |
