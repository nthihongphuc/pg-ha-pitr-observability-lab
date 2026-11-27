# PostgreSQL 16 HA, PgBouncer Pooling, pgBackRest PITR & SRE Observability Lab

[![CI](https://github.com/nthihongphuc/pg-ha-pitr-observability-lab/actions/workflows/ci.yml/badge.svg)](https://github.com/nthihongphuc/pg-ha-pitr-observability-lab/actions/workflows/ci.yml)
![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16-4169E1?style=flat-square&logo=postgresql&logoColor=white)
![PgBouncer](https://img.shields.io/badge/PgBouncer-1.23-336791?style=flat-square)
![pgBackRest](https://img.shields.io/badge/pgBackRest-PITR-0F766E?style=flat-square)
![Prometheus](https://img.shields.io/badge/Prometheus-Alertmanager-E6522C?style=flat-square&logo=prometheus&logoColor=white)
![Grafana](https://img.shields.io/badge/Grafana-11.2-F46800?style=flat-square&logo=grafana&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?style=flat-square&logo=docker&logoColor=white)
[![License: MIT](https://img.shields.io/badge/License-MIT-2EA44F?style=flat-square)](./LICENSE)

[Architecture](#architecture) • [Quickstart](#quickstart) • [Verification](#live-verified-drill-results) • [Static Tests](#static-validation--security-tests) • [License](#license)

A self-contained, reproducible **Database Reliability Engineering (DBRE)** lab running a production-patterned **PostgreSQL 16 High Availability** topology in Docker Compose:

- **Primary / Hot Standby Physical Streaming Replication & `pg_rewind` Rejoin** with automated `pg_basebackup` bootstrap, `wal_log_hints = on`, physical replication slots (`standby_slot` / `rejoined_primary_slot`), `scram-sha-256` authentication, and least-privilege role separation (`replicator` with minimal `pg_rewind` catalog grants, `monitor_user` with `pg_monitor`, `app_user` scoped to `retail_demo`).
- **PgBouncer Transaction Pooling** (`POOL_MODE=transaction`, `DEFAULT_POOL_SIZE=20`, `MAX_CLIENT_CONN=200`, `AUTH_TYPE=scram-sha-256`) shielding PostgreSQL from connection storms above `max_connections=100`.
- **pgBackRest Continuous WAL Archiving & Point-in-Time Recovery (PITR)** executing real Full + Incremental backups and restoring an accidentally dropped financial ledger table to an exact UTC recovery target with verified **RTO** and **RPO**.
- **Full SRE Observability Stack** (`postgres_exporter` with custom SQL collectors, **Prometheus** with 7 production SRE alert rules, **Alertmanager** severity routing & inhibition, and **Grafana** with auto-provisioned datasource and prebuilt **PostgreSQL HA & SRE Observability** dashboard).

---

## Architecture

```mermaid
flowchart LR
    Client["App / pgbench Clients"] -->|":16432 (scram-sha-256)"| PgB["PgBouncer (transaction pool: 200->20)"]
    PgB -->|":5432"| Primary["pg-primary (PostgreSQL 16 + pgBackRest)"]
    Primary -->|"Streaming WAL (standby_slot)"| Standby["pg-standby (Hot Standby)"]
    Primary -->|"archive-push (WAL + Full/Incr)"| Repo[("pgbackrest_repo Volume")]
    Repo -->|"PITR restore (--type=time)"| Recovery["Isolated PITR Recovery Instance (:5439)"]

    ExpP["postgres-exporter-primary (:19187)"] -->|"pg_monitor + queries.yaml"| Primary
    ExpS["postgres-exporter-standby (:19188)"] -->|"pg_monitor + queries.yaml"| Standby
    Prom["Prometheus (:19090 + alerts.yml)"] -->|scrape 15s| ExpP
    Prom -->|scrape 15s| ExpS
    Prom -->|alert rules| AM["Alertmanager (:19093)"]
    Graf["Grafana (:13000)"] -->|PromQL| Prom
```

---

## Services & Local Port Mapping

All ports bind exclusively to `127.0.0.1` on isolated high ports (configurable via `.env`):

| Service | Image / Build | Host Endpoint | Purpose |
|---|---|---|---|
| `pg-primary` | Custom `postgres:16` + `pgbackrest` | `127.0.0.1:15432` | Primary OLTP node (`wal_level=replica`, `wal_log_hints=on`, `archive_mode=on`, `pg_stat_statements`) |
| `pg-standby` | Custom `postgres:16` + `pgbackrest` | `127.0.0.1:15433` | Automated `pg_basebackup` hot standby streaming from `standby_slot` |
| `pgbouncer` | `edoburu/pgbouncer:v1.23.1-p0` | `127.0.0.1:16432` | Transaction-mode connection pooler (`200` client -> `20` server slots) |
| `postgres-exporter-primary` | `prometheuscommunity/postgres-exporter:v0.15.0` | `127.0.0.1:19187` | Primary built-in + custom lag/XID/bloat/`pg_stat_statements` metrics |
| `postgres-exporter-standby` | `prometheuscommunity/postgres-exporter:v0.15.0` | `127.0.0.1:19188` | Standby built-in + custom recovery/lag metrics |
| `prometheus` | `prom/prometheus:v2.54.1` | `127.0.0.1:19090` | Metric scraping + 7 DBRE alert rules (`monitoring/prometheus/alerts.yml`) |
| `alertmanager` | `prom/alertmanager:v0.27.0` | `127.0.0.1:19093` | Severity routing (`critical` / `warning`), grouping, and inhibition |
| `grafana` | `grafana/grafana:11.2.0` | `127.0.0.1:13000` | Auto-provisioned Prometheus datasource + **PostgreSQL HA & SRE** dashboard |

---

## Quickstart

```bash
# 1. Create a local runtime .env file (never commit .env)
cp .env.example .env

# 2. Build the postgres+pgbackrest image and start all 8 services
docker compose -p pgha up -d --build

# 3. Verify all containers are healthy
docker compose -p pgha ps

# 4. Run the five automated DBRE verification drills
bash scripts/verify_replication.sh
bash scripts/benchmark_pgbouncer.sh
bash scripts/drill_pitr_pgbackrest.sh
bash scripts/drill_failover.sh

# (Reset to pristine Timeline 1 before running the standalone pg_rewind rejoin drill)
docker compose -p pgha down -v && docker compose -p pgha up -d
bash scripts/drill_pg_rewind.sh

# 5. Clean teardown (removes only the 'pgha' project containers, network, and volumes)
docker compose -p pgha down -v
```

---

## Live Verified Drill Results

Every drill below was executed live against the Docker Compose stack (`PostgreSQL 16.14`, `pgBackRest 2.60.1`, `PgBouncer 1.23.1`, `Prometheus v2.54.1`, `Alertmanager v0.27.0`, `Grafana 11.2.0`).

### 1. Streaming Replication Verification (`scripts/verify_replication.sh`)
- Confirmed primary `pg_is_in_recovery() = f`, standby `pg_is_in_recovery() = t`.
- `pg_stat_replication`: `walreceiver|streaming|async|0/5000000|0/5000000|0`.
- Least-privilege write probe inserted by `app_user` (`scram-sha-256`) replicated immediately to `pg-standby` with **0 bytes** replay lag (idempotent across back-to-back runs).

### 2. PgBouncer Transaction Pooling Benchmark (`scripts/benchmark_pgbouncer.sh`)
`pgbench` TPC-B read-write workload (`scale=10`, 1,000,000 account rows, `duration=10s`, `-M simple`) comparing direct `pg-primary:5432` (`max_connections=100`) vs `pgbouncer:6432` (`DEFAULT_POOL_SIZE=20`, `MAX_CLIENT_CONN=200`, read-only `STATS_USERS` for `SHOW POOLS`):

| Target / Workload | Concurrent Clients | Backend Connections Used | Measured TPS | Avg Latency | Failed Txns |
|---|---:|---:|---:|---:|---:|
| Direct `pg-primary:5432` | 64 | 64 | **2,028.86** | 31.545 ms | 0 (0.000%) |
| `pgbouncer:6432` (pooled) | 64 | **20** (-68.8% backends) | **1,645.33** | 38.898 ms | 0 (0.000%) |
| `pgbouncer:6432` (burst > `max_connections`) | **120** | **20** (capped safely) | **1,666.48** | 72.008 ms | **0 (0.000%)** |

> At 120 concurrent clients, direct connections exhaust PostgreSQL `max_connections=100` (`FATAL: sorry, too many clients already`), whereas PgBouncer sustains **1,666.48 TPS** with zero failed transactions while capping server connections at `sv_idle=20`.

### 3. pgBackRest Full + Incremental Backup & PITR Disaster Drill (`scripts/drill_pitr_pgbackrest.sh`)
- **Full backup (`20261127-104347F`)**: `186.8 MB` database compressed to `14.4 MB` in `7.10s` (`1,298` files).
- **Incremental backup (`20261127-104347F_20261127-104356I`)**: `72.3 KB` delta compressed to `1.5 KB` in `1.60s`.
- **Disaster simulation**: Inserted post-incremental WAL-only canary row (`PITR-CANARY-4-WAL-REPLAY`), recorded UTC target `T_BEFORE_DROP`, then executed `DROP TABLE retail_demo.critical_ledger;` + post-drop corruption marker and archived the WAL segment via `pg_switch_wal()`.
- **Isolated PITR restore (`--type=time --target="$T_BEFORE_DROP" --target-action=promote`)**:
  - Restored `186.8 MB` (1,298 files) in `4.16s` and promoted isolated PostgreSQL instance automatically.
  - **Restored Rows**: `19 / 19` (100% including WAL-only post-incremental canary).
  - **Financial Checksum (`SUM(delta_cents)`)**: `360,956 / 360,956 cents` (exact match).
  - **Post-Drop Corruption Present**: `0` (stopped strictly before `DROP TABLE`).
  - **Measured RTO**: **`6.82 seconds`** (restore + WAL replay + promotion + SQL readiness).
  - **Measured RPO**: **`0 transactions lost`** (microsecond WAL commit timestamp precision).
  - **Cleanup**: `trap cleanup_recovery EXIT` stops the isolated port-5439 recovery instance and purges `/var/lib/postgresql/pitr_recovery` and `/tmp/pitr_recovery.log`.

### 4. Controlled Failover & Standby Promotion Drill (`scripts/drill_failover.sh`)
- Replicated pre-failover sync row to `pg-standby`, stopped `pg-primary`, and promoted `pg-standby` via `pg_ctl promote`.
- **Promoted `pg_is_in_recovery()`**: `f`
- **Timeline Transition**: **`1 -> 2`** (asserted strictly increasing)
- **Pre-Failover + Post-Failover Write Verification**: `2 / 2` rows verified with `app_user` (`0` errors)
- **Measured Promotion RTO**: **`1.47 seconds`**
- **Live Prometheus Detection**: Within one 15s scrape cycle, `pg_up{node="pg-primary"}` dropped to `0`, `pg_custom_standby_is_in_recovery{node="pg-standby"}` flipped `1 -> 0`, and `PostgreSQLDown` (`severity=critical`) fired and routed to Alertmanager `sre-critical-webhook`.

### 5. Post-Failover Primary Rejoin via `pg_rewind` (`scripts/drill_pg_rewind.sh`)
- Verified `wal_log_hints = on` and active Timeline `1` streaming replication, then simulated a genuine async-lag Timeline `1` write divergence on `pg-primary` prior to clean `SIGINT` shutdown (`Database cluster state: shut down`), followed by `pg-standby` promotion (`Timeline 1 -> 2`), post-failover write, `CHECKPOINT`, and reverse slot provisioning (`rejoined_primary_slot`).
- Executed offline block-level **`pg_rewind`** against `pg-primary`'s `$PGDATA` targeting `--source-server="host=pg-standby port=5432 user=replicator dbname=postgres sslmode=prefer"` using the least-privilege non-superuser `replicator` role (`scram-sha-256`, zero `trust`):
  - **Divergence / Rewind Window**: diverged at `0/5000148` (TL `1`), rewound from last common checkpoint `0/3000060` (TL `1`), copying **`69 MB`** (`70,864 kB` / `94 MB` source) with `pg_rewind: Done!`.
  - **Measured `pg_rewind` + Standby Config Time**: **`3.11 seconds`** (`standby.signal`, `0600` `.pgpass`, `primary_conninfo` with `sslmode=prefer`, `recovery_target_timeline = 'latest'`).
  - **Rejoined `pg-primary` Mode & Timeline**: **`pg_is_in_recovery() = t`**, **`received_tli = 2`** (Timeline `1 -> 2` proof).
  - **Reverse Streaming State on `pg-standby`**: `pg-primary-rejoined|streaming|async|0/500A2F8|0/500A2F8|0` (**`0 bytes`** replay lag).
  - **Diverged Timeline 1 Row Rewound/Discarded**: **`0`** (verified erased by `pg_rewind`).
  - **Pre-Failover + Post-Failover + Live Reverse Write Verification**: **`3 / 3`** authoritative rows verified on rejoined `pg-primary`.
  - **Measured `pg_rewind` Rejoin RTO**: **`6.45 seconds`** (offline `pg_rewind` -> container boot -> reverse Timeline `2` streaming).
  - **Live Prometheus Verification**: `pg_custom_standby_is_in_recovery` flipped live to `pg-primary=1` (Hot Standby) and `pg-standby=0` (New Primary) with all **8 / 8** containers `(healthy)`.

### 6. Observability & Config Verification
- All **8 / 8** Docker Compose services reach `(healthy)` with zero `FATAL` peer-authentication loops in PostgreSQL logs.
- `promtool check config` & `promtool check rules`: **PASS** (`7 rules found`).
- `amtool check-config`: **PASS** (`1 inhibit rules`, `2 receivers`).
- Live Prometheus `/api/v1/targets`: `postgres-primary`, `postgres-standby`, and `prometheus` all **`up`**; `pg_up == 1` for both nodes; `pg_custom_stat_statements` aggregates `GROUP BY queryid` to guarantee zero duplicate-label HTTP 500 scrape failures across multi-user workloads.
- Live Grafana `/api/health` (`database: ok`, v11.2.0), `/api/datasources` (`prometheus` default), `/api/dashboards/uid/pg-ha-sre-overview` (`PostgreSQL HA & SRE Observability` in folder `Database SRE`), and all **10 / 10** panels verified returning live data via `/api/ds/query`.

---

## Repository Layout

```text
pg-ha-pitr-observability-lab/
├── docker-compose.yml                          # Full 8-service HA + PITR + SRE observability stack
├── .env.example                                # Safe placeholder environment template
├── docker/postgres-pgbackrest/Dockerfile       # PostgreSQL 16 + pgBackRest image
├── config/
│   ├── pgbackrest/pgbackrest.conf              # Stanza 'main', gz compression, retention policy
│   └── postgres/
│       ├── postgresql.conf                     # Streaming replication, wal_log_hints=on, archive_command, pg_stat_statements
│       ├── pg_hba.conf                         # Strict scram-sha-256 authentication (zero trust rules)
│       ├── standby-entrypoint.sh               # Automated pg_basebackup + replication slot bootstrap
│       └── init/                               # Least-privilege roles (+ pg_rewind grants), retail_demo schema, stanza init
├── monitoring/
│   ├── exporter/queries.yaml                   # Custom SQL collectors (lag, XID age, bloat, slow SQL, tx health)
│   ├── prometheus/{prometheus.yml,alerts.yml}  # Scrape config & 7 SRE alert rules
│   ├── alertmanager/alertmanager.yml           # Severity routing, grouping & inhibit rules
│   └── grafana/                                # Provisioned Prometheus datasource & pg_ha_sre.json dashboard
├── scripts/
│   ├── verify_replication.sh                   # Drill 1: Streaming replication & zero-lag write probe
│   ├── benchmark_pgbouncer.sh                  # Drill 2: Direct vs PgBouncer + over-subscription burst benchmark
│   ├── drill_pitr_pgbackrest.sh                # Drill 3: Full/Incr backup, DROP TABLE disaster & PITR RTO/RPO
│   ├── drill_failover.sh                       # Drill 4: Primary outage, pg_ctl promote, timeline 1->2 & write test
│   └── drill_pg_rewind.sh                      # Drill 5: Offline pg_rewind primary rejoin & reverse TL 2 streaming
├── docs/FAILOVER_AND_PITR_RUNBOOK.md           # Production SOPs for PITR, Failover, pg_rewind Rejoin & Alert Triage
└── tests/test_lab_configs.py                   # Automated pytest validation suite
```

---

## Static Validation & Security Tests

```bash
pip install -r requirements.txt
python -m pytest -v
```

Validates Docker Compose topology & healthchecks, PostgreSQL/pgBackRest/PgBouncer least-privilege invariants (`STATS_USERS`, `NOSUPERUSER`, zero `trust`), exporter `GROUP BY` cardinality guards, PromQL delimiter balance and full metric cross-references, Alertmanager routing, Grafana dashboard JSON, Git Bash `MSYS_NO_PATHCONV` & `trap EXIT` script safety, pure LF line endings, and zero RFC 1918 private IPs or hardcoded credentials.

For detailed operational procedures, see [`docs/FAILOVER_AND_PITR_RUNBOOK.md`](docs/FAILOVER_AND_PITR_RUNBOOK.md).

---

## License

Licensed under the [MIT License](./LICENSE).

