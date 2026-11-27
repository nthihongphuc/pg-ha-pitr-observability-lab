-- Initialize observability extension and demo transactional schema
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

CREATE SCHEMA IF NOT EXISTS retail_demo AUTHORIZATION app_user;

GRANT USAGE ON SCHEMA public TO monitor_user, app_user;
GRANT USAGE ON SCHEMA retail_demo TO monitor_user, app_user;

CREATE TABLE IF NOT EXISTS retail_demo.customers (
    customer_id BIGSERIAL PRIMARY KEY,
    external_code VARCHAR(32) NOT NULL UNIQUE,
    full_name VARCHAR(120) NOT NULL,
    tier VARCHAR(20) NOT NULL DEFAULT 'standard',
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS retail_demo.orders (
    order_id BIGSERIAL PRIMARY KEY,
    customer_id BIGINT NOT NULL REFERENCES retail_demo.customers(customer_id),
    status VARCHAR(24) NOT NULL DEFAULT 'confirmed',
    total_cents BIGINT NOT NULL CHECK (total_cents >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS retail_demo.critical_ledger (
    entry_id BIGSERIAL PRIMARY KEY,
    account_ref VARCHAR(40) NOT NULL,
    delta_cents BIGINT NOT NULL,
    memo TEXT NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS retail_demo.replication_probe (
    probe_id BIGSERIAL PRIMARY KEY,
    source_node VARCHAR(40) NOT NULL,
    payload TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_orders_customer_created
    ON retail_demo.orders (customer_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_critical_ledger_account
    ON retail_demo.critical_ledger (account_ref, recorded_at DESC);

-- Seed deterministic baseline records
INSERT INTO retail_demo.customers (external_code, full_name, tier)
SELECT
    'CUST-' || lpad(gs::text, 4, '0'),
    'Demo Customer ' || gs,
    CASE WHEN gs % 5 = 0 THEN 'enterprise' WHEN gs % 2 = 0 THEN 'growth' ELSE 'standard' END
FROM generate_series(1, 20) AS gs
ON CONFLICT (external_code) DO NOTHING;

INSERT INTO retail_demo.orders (customer_id, status, total_cents)
SELECT
    ((gs - 1) % 20) + 1,
    CASE WHEN gs % 7 = 0 THEN 'pending' ELSE 'confirmed' END,
    (gs * 1375) % 50000 + 500
FROM generate_series(1, 50) AS gs;

INSERT INTO retail_demo.critical_ledger (account_ref, delta_cents, memo)
SELECT
    'ACCT-' || lpad(((gs - 1) % 5 + 1)::text, 3, '0'),
    CASE WHEN gs % 3 = 0 THEN -2500 ELSE 10000 END,
    'Baseline settlement entry #' || gs
FROM generate_series(1, 15) AS gs;

-- Enforce least-privilege ownership and CRUD grants for app_user
ALTER TABLE retail_demo.customers OWNER TO app_user;
ALTER TABLE retail_demo.orders OWNER TO app_user;
ALTER TABLE retail_demo.critical_ledger OWNER TO app_user;
ALTER TABLE retail_demo.replication_probe OWNER TO app_user;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA retail_demo TO app_user;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA retail_demo TO app_user;
GRANT SELECT ON ALL TABLES IN SCHEMA retail_demo TO monitor_user;

ALTER DEFAULT PRIVILEGES IN SCHEMA retail_demo
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA retail_demo
    GRANT USAGE, SELECT ON SEQUENCES TO app_user;
