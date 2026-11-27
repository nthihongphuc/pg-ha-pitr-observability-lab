"""Static verification suite for pg-ha-pitr-observability-lab.

Validates Docker Compose topology, PostgreSQL/pgBackRest invariants,
Prometheus alert rules & PromQL syntax, Alertmanager routing, Grafana
dashboard provisioning, pure LF line endings, and zero RFC1918 IP/secret leaks.
"""

from __future__ import annotations

import configparser
import ipaddress
import json
import re
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent

LF_EXTENSIONS = {
    ".sh",
    ".sql",
    ".yml",
    ".yaml",
    ".conf",
    ".ini",
    ".py",
    ".md",
    ".json",
    ".toml",
    ".txt",
}

RFC1918_NETWORKS = (
    ipaddress.IPv4Network((0x0A000000, 8)),
    ipaddress.IPv4Network((0xAC100000, 12)),
    ipaddress.IPv4Network((0xC0A80000, 16)),
)
IPV4_RE = re.compile(r"(?<![A-Za-z0-9.])(\d{1,3}(?:\.\d{1,3}){3})(?![A-Za-z0-9.])")
DURATION_RE = re.compile(r"^\d+[smhd]$")
CUSTOM_METRIC_RE = re.compile(r"\b(pg_custom_[a-z0-9_]+)\b")
ALL_PG_METRIC_RE = re.compile(r"\b(pg_[a-z0-9_]+)\b")

# Verified built-in metrics emitted by prometheuscommunity/postgres-exporter:v0.15.0
STANDARD_EXPORTER_METRICS = {
    "pg_up",
    "pg_stat_database_xact_commit",
    "pg_stat_database_xact_rollback",
    "pg_stat_database_blks_hit",
    "pg_stat_database_blks_read",
    "pg_stat_database_deadlocks",
    "pg_stat_database_conflicts",
    "pg_stat_database_temp_bytes",
    "pg_stat_database_numbackends",
    "pg_database_size_bytes",
    "pg_locks_count",
    "pg_replication_is_replica",
    "pg_replication_lag_seconds",
    "pg_stat_replication_pg_wal_lsn_diff",
    "pg_stat_user_tables_n_dead_tup",
    "pg_stat_user_tables_n_live_tup",
}


def _load_yaml(rel_path: str) -> dict:
    path = REPO_ROOT / rel_path
    assert path.is_file(), f"Missing required YAML file: {rel_path}"
    data = yaml.safe_load(path.read_text(encoding="utf-8"))
    assert isinstance(data, dict), f"Expected YAML mapping in {rel_path}"
    return data


def _custom_exporter_metrics() -> set[str]:
    queries = _load_yaml("monitoring/exporter/queries.yaml")
    exported: set[str] = set()
    for block_name, block in queries.items():
        for metric_entry in block.get("metrics", []):
            for col_name, meta in metric_entry.items():
                if meta.get("usage") in {"GAUGE", "COUNTER"}:
                    exported.add(f"{block_name}_{col_name}")
    return exported


def _check_balanced_delimiters(expr: str) -> bool:
    pairs = {")": "(", "]": "[", "}": "{"}
    stack: list[str] = []
    in_quotes: str | None = None
    escaped = False
    for ch in expr:
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if in_quotes:
            if ch == in_quotes:
                in_quotes = None
            continue
        if ch in {'"', "'"}:
            in_quotes = ch
            continue
        if ch in "([{":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack[-1] != pairs[ch]:
                return False
            stack.pop()
    return not stack and in_quotes is None


def test_docker_compose_services_and_invariants() -> None:
    compose = _load_yaml("docker-compose.yml")
    assert compose.get("name") == "pgha"

    services = compose.get("services", {})
    expected_services = {
        "pg-primary",
        "pg-standby",
        "pgbouncer",
        "postgres-exporter-primary",
        "postgres-exporter-standby",
        "prometheus",
        "alertmanager",
        "grafana",
    }
    assert expected_services.issubset(services.keys())

    # All host ports must bind to loopback 127.0.0.1 and use env interpolation
    for svc_name, svc in services.items():
        for port_mapping in svc.get("ports", []):
            assert str(port_mapping).startswith("127.0.0.1:"), (
                f"Service '{svc_name}' port mapping must bind to 127.0.0.1: {port_mapping}"
            )

    # All 8 services must define a healthcheck, and postgres nodes must run pg_isready as postgres
    for svc_name in expected_services:
        assert "healthcheck" in services[svc_name], f"Service '{svc_name}' must define a healthcheck"

    for pg_svc in ("pg-primary", "pg-standby"):
        hc_test = " ".join(str(x) for x in services[pg_svc]["healthcheck"]["test"])
        assert "gosu postgres pg_isready" in hc_test, (
            f"Service '{pg_svc}' healthcheck must run pg_isready via 'gosu postgres' to satisfy peer auth"
        )

    pgb_env = services["pgbouncer"]["environment"]
    assert pgb_env["POOL_MODE"] == "transaction"
    assert pgb_env["AUTH_TYPE"] == "scram-sha-256"
    assert int(pgb_env["MAX_CLIENT_CONN"]) == 200
    assert int(pgb_env["DEFAULT_POOL_SIZE"]) == 20
    assert "STATS_USERS" in pgb_env, "pgbouncer should grant app_user read-only STATS_USERS, not ADMIN_USERS"
    assert "ADMIN_USERS" not in pgb_env, "pgbouncer must not elevate app_user via ADMIN_USERS"

    # Shared pgBackRest repository volume must exist
    assert "pgbackrest_repo" in compose.get("volumes", {})
    assert any("pgbackrest_repo:/var/lib/pgbackrest" in v for v in services["pg-primary"]["volumes"])


def test_exporter_queries_yaml_coverage() -> None:
    queries = _load_yaml("monitoring/exporter/queries.yaml")
    expected_blocks = {
        "pg_custom_standby",
        "pg_custom_replication",
        "pg_custom_xid_wraparound",
        "pg_custom_table_bloat",
        "pg_custom_stat_statements",
        "pg_custom_tx_health",
    }
    assert expected_blocks.issubset(queries.keys())

    valid_usages = {"GAUGE", "COUNTER", "LABEL"}
    for name, block in queries.items():
        assert block.get("query", "").strip(), f"Empty SQL query in {name}"
        metrics = block.get("metrics", [])
        assert metrics, f"No metrics declared in {name}"
        for entry in metrics:
            for col_name, spec in entry.items():
                assert spec.get("usage") in valid_usages, f"Invalid usage in {name}.{col_name}"
                assert spec.get("description"), f"Missing description in {name}.{col_name}"

    # Regression guard: multi-row views with non-unique label columns must aggregate via GROUP BY
    # to avoid Prometheus exporter HTTP 500 "collected metric ... was collected before" crashes.
    assert "GROUP BY queryid" in queries["pg_custom_stat_statements"]["query"], (
        "pg_custom_stat_statements must GROUP BY queryid across userid/dbid to prevent duplicate labels"
    )
    assert "GROUP BY" in queries["pg_custom_replication"]["query"], (
        "pg_custom_replication must GROUP BY (application_name, state) to prevent duplicate labels"
    )


def test_prometheus_config_and_alert_rules() -> None:
    prom = _load_yaml("monitoring/prometheus/prometheus.yml")
    job_names = {job["job_name"] for job in prom.get("scrape_configs", [])}
    assert {"prometheus", "postgres-primary", "postgres-standby"}.issubset(job_names)
    assert "/etc/prometheus/alerts.yml" in prom.get("rule_files", [])

    am_targets = [
        t
        for am in prom.get("alerting", {}).get("alertmanagers", [])
        for sc in am.get("static_configs", [])
        for t in sc.get("targets", [])
    ]
    assert "alertmanager:9093" in am_targets

    alerts_doc = _load_yaml("monitoring/prometheus/alerts.yml")
    groups = alerts_doc.get("groups", [])
    assert groups, "Expected at least one Prometheus alert group"

    rules_by_name = {
        rule["alert"]: rule
        for grp in groups
        for rule in grp.get("rules", [])
        if "alert" in rule
    }
    required_alerts = {
        "PostgreSQLDown",
        "PostgreSQLReplicationLagHigh",
        "PostgreSQLConnectionSaturation",
        "PostgreSQLXidWraparoundRisk",
        "PostgreSQLLongRunningTransaction",
        "PostgreSQLDeadTupleBloat",
        "PostgreSQLCacheHitRatioLow",
    }
    assert required_alerts.issubset(rules_by_name.keys())

    exported_custom = _custom_exporter_metrics()
    allowed_metrics = exported_custom | STANDARD_EXPORTER_METRICS
    for alert_name, rule in rules_by_name.items():
        expr = str(rule.get("expr", "")).strip()
        assert expr, f"Empty expr in alert {alert_name}"
        assert _check_balanced_delimiters(expr), f"Unbalanced PromQL delimiters in {alert_name}: {expr}"
        assert DURATION_RE.match(str(rule.get("for", ""))), f"Invalid 'for' duration in {alert_name}"
        assert rule.get("labels", {}).get("severity") in {"critical", "warning"}
        assert rule.get("annotations", {}).get("summary")
        assert rule.get("annotations", {}).get("description")

        for metric in ALL_PG_METRIC_RE.findall(expr):
            assert metric in allowed_metrics, (
                f"Alert {alert_name} references unverified/undefined exporter metric '{metric}'"
            )


def test_alertmanager_configuration() -> None:
    am = _load_yaml("monitoring/alertmanager/alertmanager.yml")
    route = am.get("route", {})
    assert route.get("receiver")
    assert "alertname" in route.get("group_by", [])
    assert DURATION_RE.match(str(route.get("repeat_interval", "")))

    child_routes = route.get("routes", [])
    assert len(child_routes) >= 2, "Expected severity-based child routes"

    receivers = {r["name"]: r for r in am.get("receivers", [])}
    assert route["receiver"] in receivers
    for child in child_routes:
        assert child["receiver"] in receivers

    assert am.get("inhibit_rules"), "Expected inhibit_rules for critical->warning suppression"


def test_grafana_provisioning_and_dashboard_json() -> None:
    ds = _load_yaml("monitoring/grafana/provisioning/datasources/prometheus.yml")
    datasources = ds.get("datasources", [])
    assert any(
        d.get("type") == "prometheus" and d.get("url") == "http://prometheus:9090" and d.get("uid") == "prometheus"
        for d in datasources
    )

    provider = _load_yaml("monitoring/grafana/provisioning/dashboards/dashboards.yml")
    assert provider.get("providers"), "Expected Grafana dashboard provider entry"

    dashboard_path = REPO_ROOT / "monitoring/grafana/dashboards/pg_ha_sre.json"
    dashboard = json.loads(dashboard_path.read_text(encoding="utf-8"))
    assert dashboard.get("uid") == "pg-ha-sre-overview"
    assert dashboard.get("title")
    assert int(dashboard.get("schemaVersion", 0)) >= 36

    panels = dashboard.get("panels", [])
    assert len(panels) >= 8, "Expected comprehensive SRE dashboard with >= 8 panels"

    exported_custom = _custom_exporter_metrics()
    allowed_metrics = exported_custom | STANDARD_EXPORTER_METRICS
    panel_ids: set[int] = set()
    for panel in panels:
        pid = panel["id"]
        assert pid not in panel_ids, f"Duplicate Grafana panel ID: {pid}"
        panel_ids.add(pid)
        assert panel.get("datasource", {}).get("uid") == "prometheus"
        targets = panel.get("targets", [])
        assert targets, f"Panel '{panel.get('title')}' has no Prometheus targets"
        for target in targets:
            expr = target.get("expr", "").strip()
            assert expr, f"Empty expr in panel '{panel.get('title')}'"
            assert _check_balanced_delimiters(expr), f"Unbalanced PromQL in panel '{panel.get('title')}'"
            for metric in ALL_PG_METRIC_RE.findall(expr):
                assert metric in allowed_metrics, (
                    f"Panel '{panel.get('title')}' references unverified/undefined exporter metric '{metric}'"
                )


def test_postgresql_and_pgbackrest_config_invariants() -> None:
    pg_conf = (REPO_ROOT / "config/postgres/postgresql.conf").read_text(encoding="utf-8")
    required_pg_settings = [
        "wal_level = replica",
        "wal_log_hints = on",
        "archive_mode = on",
        "archive_command = 'pgbackrest --stanza=main archive-push %p'",
        "max_wal_senders = 10",
        "max_replication_slots = 10",
        "hot_standby = on",
        "shared_preload_libraries = 'pg_stat_statements'",
        "log_min_duration_statement = 250",
        "password_encryption = 'scram-sha-256'",
    ]
    for setting in required_pg_settings:
        assert setting in pg_conf, f"Missing required postgresql.conf setting: {setting}"

    pg_hba = (REPO_ROOT / "config/postgres/pg_hba.conf").read_text(encoding="utf-8")
    active_hba_lines = [
        line.strip()
        for line in pg_hba.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    assert any("replication" in line and "scram-sha-256" in line for line in active_hba_lines)
    for line in active_hba_lines:
        auth_method = line.split()[-1].lower()
        assert auth_method != "trust", f"pg_hba.conf must not allow 'trust': {line}"
        assert auth_method in {"scram-sha-256", "peer"}, f"Unexpected pg_hba.conf auth method: {line}"

    init_roles = (REPO_ROOT / "config/postgres/init/01-init-roles.sh").read_text(encoding="utf-8")
    assert "GRANT pg_monitor TO" in init_roles, "monitor_user must be granted least-privilege pg_monitor"
    assert init_roles.count("NOSUPERUSER NOCREATEDB NOCREATEROLE") >= 3, (
        "All non-admin roles in 01-init-roles.sh must explicitly enforce NOSUPERUSER NOCREATEDB NOCREATEROLE"
    )
    for fn_sig in (
        "pg_catalog.pg_ls_dir(text, boolean, boolean)",
        "pg_catalog.pg_stat_file(text, boolean)",
        "pg_catalog.pg_read_binary_file(text)",
        "pg_catalog.pg_read_binary_file(text, bigint, bigint, boolean)",
    ):
        assert fn_sig in init_roles, f"01-init-roles.sh must grant least-privilege pg_rewind function: {fn_sig}"

    parser = configparser.ConfigParser()
    parser.read(REPO_ROOT / "config/pgbackrest/pgbackrest.conf", encoding="utf-8")
    assert "global" in parser and "main" in parser
    assert parser["global"]["repo1-path"] == "/var/lib/pgbackrest"
    assert parser["main"]["pg1-path"] == "/var/lib/postgresql/data"


def test_drill_scripts_present_and_strict_bash() -> None:
    drill_scripts = [
        "scripts/verify_replication.sh",
        "scripts/benchmark_pgbouncer.sh",
        "scripts/drill_pitr_pgbackrest.sh",
        "scripts/drill_failover.sh",
        "scripts/drill_pg_rewind.sh",
    ]
    required_scripts = [
        *drill_scripts,
        "config/postgres/standby-entrypoint.sh",
        "config/postgres/init/01-init-roles.sh",
        "config/postgres/init/03-init-pgbackrest.sh",
    ]
    for rel in required_scripts:
        path = REPO_ROOT / rel
        assert path.is_file(), f"Missing script: {rel}"
        content = path.read_text(encoding="utf-8")
        assert content.startswith("#!/usr/bin/env bash\n"), f"{rel} must use #!/usr/bin/env bash"
        assert "set -euo pipefail" in content, f"{rel} must enforce set -euo pipefail"

    # All host-executed drill scripts must disable MSYS path conversion for Windows Git Bash compatibility
    for rel in drill_scripts:
        content = (REPO_ROOT / rel).read_text(encoding="utf-8")
        assert "export MSYS_NO_PATHCONV=1" in content, f"{rel} must set export MSYS_NO_PATHCONV=1"

    pitr_script = (REPO_ROOT / "scripts/drill_pitr_pgbackrest.sh").read_text(encoding="utf-8")
    assert re.search(r"trap\s+\w+\s+EXIT", pitr_script), (
        "drill_pitr_pgbackrest.sh must register a trap ... EXIT cleanup handler"
    )

    failover_script = (REPO_ROOT / "scripts/drill_failover.sh").read_text(encoding="utf-8")
    assert "TL_AFTER" in failover_script and "-le" in failover_script, (
        "drill_failover.sh must assert timeline increment on promotion"
    )

    rewind_script = (REPO_ROOT / "scripts/drill_pg_rewind.sh").read_text(encoding="utf-8")
    assert "SHOW wal_log_hints;" in rewind_script, (
        "drill_pg_rewind.sh must verify wal_log_hints is enabled before rewinding"
    )
    assert "pg_rewind" in rewind_script and "--source-server=" in rewind_script, (
        "drill_pg_rewind.sh must execute pg_rewind with --source-server targeting promoted pg-standby"
    )
    assert "standby.signal" in rewind_script and "primary_conninfo" in rewind_script, (
        "drill_pg_rewind.sh must configure standby.signal and primary_conninfo for reverse streaming"
    )
    assert "sslmode=prefer" in rewind_script, (
        "drill_pg_rewind.sh must configure sslmode=prefer on rewind/standby connections"
    )
    assert "pg_stat_replication" in rewind_script and "received_tli" in rewind_script, (
        "drill_pg_rewind.sh must verify reverse streaming state and Timeline 2 received_tli on rejoined standby"
    )

    bench_script = (REPO_ROOT / "scripts/benchmark_pgbouncer.sh").read_text(encoding="utf-8")
    assert "number of failed transactions" in bench_script, (
        "benchmark_pgbouncer.sh must assert 0 failed transactions across workloads"
    )


def test_pure_lf_line_endings_across_repository() -> None:
    crlf_files: list[str] = []
    for path in sorted(REPO_ROOT.rglob("*")):
        if not path.is_file():
            continue
        if any(part in {".git", "__pycache__", ".pytest_cache"} for part in path.parts):
            continue
        if path.suffix.lower() in LF_EXTENSIONS or path.name in {"Dockerfile", ".env.example", ".gitignore"}:
            if b"\r" in path.read_bytes():
                crlf_files.append(path.relative_to(REPO_ROOT).as_posix())
    assert not crlf_files, f"Files with CRLF detected (must be pure LF): {crlf_files}"


def test_no_rfc1918_ips_or_committed_env_or_hardcoded_secrets() -> None:
    assert not (REPO_ROOT / ".env").exists(), "Runtime .env file must not remain in repository"
    env_example = (REPO_ROOT / ".env.example").read_text(encoding="utf-8")
    for line in env_example.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            continue
        key, val = stripped.split("=", 1)
        if key.endswith("_PASSWORD"):
            assert "CHANGE_ME_" in val, f".env.example placeholder missing for {key}"

    rfc1918_hits: list[str] = []
    for path in sorted(REPO_ROOT.rglob("*")):
        if not path.is_file():
            continue
        if any(part in {".git", "__pycache__", ".pytest_cache"} for part in path.parts):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for line_no, line in enumerate(text.splitlines(), start=1):
            for match in IPV4_RE.finditer(line):
                try:
                    ip = ipaddress.IPv4Address(match.group(1))
                except ipaddress.AddressValueError:
                    continue
                if any(ip in net for net in RFC1918_NETWORKS):
                    rfc1918_hits.append(f"{path.relative_to(REPO_ROOT).as_posix()}:{line_no} -> {ip}")

    assert not rfc1918_hits, f"Private RFC1918 IPv4 addresses detected: {rfc1918_hits}"
