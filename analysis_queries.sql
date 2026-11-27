-- ==============================================================================
-- QwikTable: Dining Queue & Food-Court Analytics Data Model & Queries
-- Author: Anushka Paliwal
-- Domain: F&B Operations, Queue Intelligence & Food-Court Turnaround Optimization
-- Target Database: PostgreSQL / MySQL 8.0+
-- ==============================================================================

-- ------------------------------------------------------------------------------
-- 1. SCHEMA DEFINITION: Core Transaction & Event Logging Tables
-- ------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS dining_venues (
    venue_id INT PRIMARY KEY,
    venue_name VARCHAR(100) NOT NULL,
    city VARCHAR(50) NOT NULL,
    total_tables INT NOT NULL,
    avg_turnaround_target_mins INT DEFAULT 45
);

CREATE TABLE IF NOT EXISTS queue_sessions (
    session_id VARCHAR(36) PRIMARY KEY,
    venue_id INT REFERENCES dining_venues(venue_id),
    customer_id VARCHAR(36) NOT NULL,
    party_size INT NOT NULL,
    joined_queue_at TIMESTAMP NOT NULL,
    notified_at TIMESTAMP,
    seated_at TIMESTAMP,
    billed_at TIMESTAMP,
    walkout_at TIMESTAMP,
    status VARCHAR(20) CHECK (status IN ('COMPLETED', 'WALKOUT', 'CANCELLED', 'ACTIVE'))
);

CREATE TABLE IF NOT EXISTS pre_orders (
    pre_order_id VARCHAR(36) PRIMARY KEY,
    session_id VARCHAR(36) REFERENCES queue_sessions(session_id),
    item_category VARCHAR(30) CHECK (item_category IN ('BEVERAGE', 'STARTER', 'MAIN_COURSE')),
    item_amount DECIMAL(10,2) NOT NULL,
    kitchen_prep_started_at TIMESTAMP,
    delivered_at TIMESTAMP
);

-- ------------------------------------------------------------------------------
-- 2. PRODUCT ANALYTICS QUERIES (KPI Formulation & Bottleneck Identification)
-- ------------------------------------------------------------------------------

-- Query 1: Peak Rush Silent Walkout (Churn) Rate by 30-Minute Hour Buckets
-- Purpose: Pinpoints exact times when door delays exceed diner patience threshold.
WITH queue_buckets AS (
    SELECT 
        venue_id,
        DATE_TRUNC('hour', joined_queue_at) + 
        INTERVAL '30 min' * FLOOR(EXTRACT(MINUTE FROM joined_queue_at) / 30) AS rush_window,
        COUNT(session_id) AS total_joined,
        COUNT(CASE WHEN status = 'WALKOUT' THEN 1 END) AS silent_walkouts,
        AVG(EXTRACT(EPOCH FROM (COALESCE(walkout_at, seated_at) - joined_queue_at)) / 60) AS avg_patience_mins
    FROM queue_sessions
    GROUP BY 1, 2
)
SELECT 
    v.venue_name,
    qb.rush_window,
    qb.total_joined,
    qb.silent_walkouts,
    ROUND(CAST((qb.silent_walkouts * 100.0 / NULLIF(qb.total_joined, 0)) AS NUMERIC), 2) AS walkout_churn_pct,
    ROUND(CAST(qb.avg_patience_mins AS NUMERIC), 1) AS avg_wait_before_churn
FROM queue_buckets qb
JOIN dining_venues v ON qb.venue_id = v.venue_id
WHERE qb.total_joined >= 10
ORDER BY walkout_churn_pct DESC;


-- Query 2: Impact of Pre-Ordering on Kitchen Prep SLA & Total Table Turnaround Time (TAT)
-- Purpose: Compares tables with pre-orders vs walk-in ordering to validate the 25% efficiency hypothesis.
WITH session_tat AS (
    SELECT 
        s.session_id,
        s.venue_id,
        CASE WHEN COUNT(p.pre_order_id) > 0 THEN 'PRE_ORDER_ACTIVE' ELSE 'STANDARD_ORDER' END AS ordering_mode,
        EXTRACT(EPOCH FROM (s.billed_at - s.seated_at)) / 60 AS table_occupancy_mins,
        SUM(p.item_amount) AS total_preorder_spend
    FROM queue_sessions s
    LEFT JOIN pre_orders p ON s.session_id = p.session_id
    WHERE s.status = 'COMPLETED'
      AND s.billed_at IS NOT NULL
    GROUP BY s.session_id, s.venue_id, s.seated_at, s.billed_at
)
SELECT 
    ordering_mode,
    COUNT(session_id) AS total_tables_seated,
    ROUND(CAST(AVG(table_occupancy_mins) AS NUMERIC), 1) AS avg_table_tat_mins,
    ROUND(CAST(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY table_occupancy_mins) AS NUMERIC), 1) AS median_tat_mins,
    ROUND(CAST(AVG(total_preorder_spend) AS NUMERIC), 2) AS avg_basket_size
FROM session_tat
GROUP BY ordering_mode;


-- Query 3: Window Function Analysis - Queue Velocity & Wait Time Prediction Accuracy
-- Purpose: Measures discrepancies between Estimated Wait Time and Actual Wait Time to fix Host Trust Loop.
SELECT 
    session_id,
    venue_id,
    joined_queue_at,
    party_size,
    -- Rank in line at the exact moment of joining
    ROW_NUMBER() OVER (
        PARTITION BY venue_id, DATE(joined_queue_at) 
        ORDER BY joined_queue_at
    ) AS daily_queue_position,
    -- Trailing 3-session rolling average wait time for the same party size
    ROUND(CAST(AVG(EXTRACT(EPOCH FROM (seated_at - joined_queue_at))/60) OVER (
        PARTITION BY venue_id, party_size 
        ORDER BY joined_queue_at 
        ROWS BETWEEN 3 PRECEDING AND 1 PRECEDING
    ) AS NUMERIC), 1) AS dynamic_predicted_wait_mins,
    ROUND(CAST(EXTRACT(EPOCH FROM (seated_at - joined_queue_at))/60 AS NUMERIC), 1) AS actual_wait_mins
FROM queue_sessions
WHERE status = 'COMPLETED'
ORDER BY joined_queue_at DESC
LIMIT 50;
