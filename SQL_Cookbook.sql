/*=============================================================================
  QUERY NAME      :  sql_engineers_cookbook_postgres.sql
  PURPOSE         :  PostgreSQL version of "SQL Engineer's Cookbook" (demo + template)
  AUTHOR          :  Your Name
  LAST UPDATED    :  2025-11-08
  ENVIRONMENT     :  PostgreSQL (tested for ANSI compatibility with Postgres functions)
  DEPENDENCIES    :  none (creates demo schema, tables and sample data)
=============================================================================*/

-- ========================================================================
-- SECTION 0: OPTIONAL - Create a database for the demo (requires superuser)
-- ========================================================================
-- Uncomment & run only if you have permission and want a dedicated DB.
-- CREATE DATABASE sql_cookbook_demo;
-- \c sql_cookbook_demo;

-- ========================================================================
-- SECTION 1: Create schema (idempotent) and set search_path
-- ========================================================================
DROP SCHEMA IF EXISTS demo CASCADE;
CREATE SCHEMA demo;
SET search_path = demo;

-- ========================================================================
-- SECTION 2: Create demo tables (dimension + fact)
-- ========================================================================

-- dim_customers
CREATE TABLE demo.dim_customers (
    customer_id    TEXT PRIMARY KEY,
    customer_name  TEXT NOT NULL,
    customer_segment TEXT,
    signup_date    DATE,
    updated_at     TIMESTAMP WITH TIME ZONE DEFAULT now()
);

-- fact_orders
CREATE TABLE demo.fact_orders (
    order_id       TEXT PRIMARY KEY,
    customer_id    TEXT NOT NULL,
    order_date     DATE NOT NULL,
    order_amount   NUMERIC(12,2) DEFAULT 0,
    order_status   TEXT DEFAULT 'completed'
);

-- Optional: smaller indexes to speed demo queries (production should use appropriate indexes)
CREATE INDEX IF NOT EXISTS idx_fact_orders_order_date ON demo.fact_orders (order_date);
CREATE INDEX IF NOT EXISTS idx_fact_orders_customer_id ON demo.fact_orders (customer_id);

-- ========================================================================
-- SECTION 3: Insert sample/demo data
-- ========================================================================

TRUNCATE demo.dim_customers, demo.fact_orders;

INSERT INTO demo.dim_customers (customer_id, customer_name, customer_segment, signup_date) VALUES
  ('CUST_001', 'Acme Corp', 'enterprise', DATE '2025-01-03'),
  ('CUST_002', 'Beta LLC', 'small_business', DATE '2025-02-10'),
  ('CUST_003', 'Gamma Co', 'enterprise', DATE '2025-03-18'),
  ('CUST_004', 'Delta Inc', 'consumer', DATE '2025-06-06'),
  ('CUST_005', 'Echo Ltd', 'small_business', DATE '2025-07-01');

INSERT INTO demo.fact_orders (order_id, customer_id, order_date, order_amount, order_status) VALUES
  ('ORD_0001','CUST_001', DATE '2025-01-07', 1200.00, 'completed'),
  ('ORD_0002','CUST_001', DATE '2025-01-14', 500.00, 'completed'),
  ('ORD_0003','CUST_002', DATE '2025-02-15', 75.50, 'completed'),
  ('ORD_0004','CUST_001', DATE '2025-03-01', 300.00, 'refunded'),
  ('ORD_0005','CUST_003', DATE '2025-03-22', 999.99, 'completed'),
  ('ORD_0006','CUST_004', DATE '2025-06-09', 29.99, 'completed'),
  ('ORD_0007','CUST_002', DATE '2025-03-01', 120.00, 'completed'),
  ('ORD_0008','CUST_003', DATE '2025-04-05', 150.00, 'completed'),
  ('ORD_0009','CUST_005', DATE '2025-07-02', 250.00, 'completed'),
  ('ORD_0010','CUST_005', DATE '2025-07-09', 100.00, 'completed');

-- ========================================================================
-- SECTION 4: The PostgreSQL Cookbook Query (CTE-based, production-ready)
--  - Header, config, base extraction, joins, transforms, derived metrics,
--    final output and quality checks.
-- ========================================================================

/*=============================================================================
  QUERY NAME      :  customer_cohort_performance_postgres.sql
  PURPOSE         :  Calculate weekly retention cohorts for active customers
  ENVIRONMENT     :  PostgreSQL
=============================================================================*/

WITH
-- =========================================
-- 🔧 CONFIGURATION VARIABLES
-- =========================================
config AS (
    SELECT
        DATE '2025-01-01'        AS start_date,
        DATE '2025-10-15'        AS end_date,
        INTERVAL '7 days'        AS cohort_interval,
        'week'                   AS cohort_trunc -- used as argument for DATE_TRUNC
),

-- =========================================
-- 📦 BASE EXTRACTION
-- Restrict as early as possible; minimal columns
-- =========================================
base_orders AS (
    SELECT
        o.order_id,
        o.customer_id,
        o.order_date,
        o.order_amount,
        o.order_status
    FROM demo.fact_orders o
    WHERE o.order_date BETWEEN (SELECT start_date FROM config) AND (SELECT end_date FROM config)
      AND o.order_status = 'completed'  -- business rule: consider only completed orders
),

-- =========================================
-- 🔗 DIMENSIONAL JOIN (LEFT JOIN pattern)
-- =========================================
enriched_orders AS (
    SELECT
        o.order_id,
        o.customer_id,
        o.order_date,
        o.order_amount,
        c.customer_name,
        c.customer_segment,
        c.signup_date
    FROM base_orders o
    LEFT JOIN demo.dim_customers c
      ON o.customer_id = c.customer_id
      -- If desired: AND c.signup_date <= o.order_date
),

-- =========================================
-- 📈 TRANSFORMATIONS: Aggregate orders to weekly grain
-- =========================================
order_summary AS (
    SELECT
        customer_id,
        DATE_TRUNC('week', order_date)::date AS week_start, -- canonical week boundary (Mon = ISO week? Postgres default week starts on Monday)
        COUNT(DISTINCT order_id) AS total_orders,
        SUM(order_amount)          AS total_revenue
    FROM enriched_orders
    GROUP BY 1,2
),

-- =========================================
-- 🧭 Optional: Build a date-spine for weeks in the analysis window
-- This ensures cohorts that had zero activity in some weeks are visible when needed.
-- =========================================
week_spine AS (
    SELECT generate_series(
              (SELECT DATE_TRUNC('week', start_date)::date FROM config),
              (SELECT DATE_TRUNC('week', end_date)::date FROM config),
              '7 days'::interval
           )::date AS week_start
),

-- =========================================
-- 🧮 Derived metrics: compute retention per customer
-- =========================================
customer_retention AS (
    SELECT
        customer_id,
        MIN(week_start) AS cohort_week,
        COUNT(DISTINCT week_start) AS active_weeks,
        -- retention span in weeks: floor(days_between / 7)
        FLOOR((DATE_PART('day', (MAX(week_start) - MIN(week_start)))::numeric) / 7)::int AS retention_span_weeks
    FROM order_summary
    GROUP BY 1
),

-- =========================================
-- 🧾 Enrich retention with customer details for final report
-- =========================================
retention_with_customer AS (
    SELECT
        r.customer_id,
        r.cohort_week,
        r.active_weeks,
        r.retention_span_weeks,
        c.customer_name,
        c.customer_segment,
        c.signup_date
    FROM customer_retention r
    LEFT JOIN demo.dim_customers c
      ON r.customer_id = c.customer_id
)

-- =========================================
-- 🏁 FINAL OUTPUT: presentation-ready (ordered)
-- =========================================
SELECT
    customer_id,
    customer_name,
    customer_segment,
    cohort_week,
    active_weeks,
    retention_span_weeks
FROM retention_with_customer
ORDER BY cohort_week, active_weeks DESC;


-- ========================================================================
-- SECTION 5: QUALITY CHECKS (run separately or below)
-- - Run these to validate intermediate counts and assumptions
-- ========================================================================

-- Row counts at each step
-- Uncomment and run as needed:
-- SELECT 'base_orders' AS step, COUNT(*) FROM base_orders;
-- SELECT 'enriched_orders' AS step, COUNT(*) FROM enriched_orders;
-- SELECT 'order_summary' AS step, COUNT(*) FROM order_summary;
-- SELECT 'customer_retention' AS step, COUNT(*) FROM customer_retention;
-- SELECT 'retention_with_customer' AS step, COUNT(*) FROM retention_with_customer;

-- Sanity checks
-- Uncomment when running checks:
-- SELECT
--   COUNT(*) FILTER (WHERE retention_span_weeks IS NULL) AS null_retention_span,
--   MIN(active_weeks) AS min_active_weeks,
--   MAX(active_weeks) AS max_active_weeks
-- FROM retention_with_customer;

-- Distribution of cohorts
-- SELECT cohort_week, COUNT(*) AS customers_in_cohort FROM retention_with_customer GROUP BY cohort_week ORDER BY cohort_week;


-- ========================================================================
-- SECTION 6: COOKBOOK HINTS (copy/paste into other queries)
-- ========================================================================
/*
-- Anti-Join (rows in A not in B)
SELECT a.* FROM a LEFT JOIN b ON a.id = b.id WHERE b.id IS NULL;

-- Semi-Join (exists)
SELECT a.* FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.id = a.id);

-- Median (Postgres)
SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY value) FROM table;

-- Deduplicate
SELECT * FROM (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY natural_key ORDER BY updated_at DESC) AS rn
  FROM source_table
) t WHERE rn = 1;

-- Date spine (weeks)
SELECT generate_series(DATE_TRUNC('week', '2025-01-01'::date), DATE_TRUNC('week', '2025-12-31'::date), '7 days')::date AS week_start;

-- Conditional aggregation
SUM(CASE WHEN flag='Y' THEN 1 ELSE 0 END) AS flagged_count
*/

-- ========================================================================
-- SECTION 7: PERFORMANCE NOTES & Ops
-- ========================================================================
/*
-- Index recommendations (adapt to your workload):
CREATE INDEX IF NOT EXISTS idx_orders_order_date ON demo.fact_orders(order_date);
CREATE INDEX IF NOT EXISTS idx_orders_customer ON demo.fact_orders(customer_id);

-- Consider materializing heavy intermediate CTEs into temp tables for repeated use:
CREATE TEMP TABLE tmp_order_summary AS
SELECT * FROM order_summary;

-- Statistics & maintenance
ANALYZE demo.fact_orders;
VACUUM demo.fact_orders; -- run in maintenance windows for large tables

-- Logging QA outputs:
-- You can create a qa table to store results of checks for audits:
CREATE TABLE IF NOT EXISTS demo.__qa_checks (
  check_ts TIMESTAMP WITH TIME ZONE DEFAULT now(),
  check_name TEXT,
  check_detail JSONB
);
-- Then INSERT check results as JSONB for auditability.
*/

-- ========================================================================
-- END OF SCRIPT
-- ========================================================================
