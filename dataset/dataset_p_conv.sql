DECLARE country_ids ARRAY<INT64> DEFAULT [3, 7, 18, 15];
DECLARE d_start TIMESTAMP DEFAULT TIMESTAMP("2025-06-01 00:00:00 UTC");

-- 1. Canvases seleccionados
CREATE OR REPLACE TEMP TABLE selected_canvas
CLUSTER BY canvas_id AS
(
  SELECT
    canvas_id,
    CASE
      WHEN UPPER(objective) = 'FREQ-FOOD' THEN 1 
      WHEN UPPER(objective) IN ('FREQ-GRO', 'FREQ-DM') THEN 2 
      ELSE 3 
    END AS push_type
  FROM `peya-datamarts-pro.dm_growth.dim_canvases`
  WHERE UPPER(type) = 'CRM'
    AND UPPER(automation) IN ('AUTOMATICO', 'AUT-DC')
);

-- 2. Base de eventos (Limpieza y Occasion)
CREATE OR REPLACE TEMP TABLE push_events_base
CLUSTER BY user_id AS
WITH base AS (
  SELECT
    c.user_id,
    du.country_id,
    dc.timezone,
    sc.push_type,
    c.event_timestamp,
    CAST(DATETIME(c.event_timestamp, dc.timezone) AS TIMESTAMP) AS event_local_timestamp,
    TIME(DATETIME(c.event_timestamp, dc.timezone)) AS event_local_time,
    DATE(DATETIME(c.event_timestamp, dc.timezone)) AS event_local_date,
    DATE_TRUNC(DATE(DATETIME(c.event_timestamp, dc.timezone)), WEEK(MONDAY)) AS week_start_local,
    EXTRACT(DAYOFWEEK FROM DATE(DATETIME(c.event_timestamp, dc.timezone))) AS day_of_week_num
  FROM `peya-datamarts-pro.dm_growth.canvas_curated` c
  INNER JOIN selected_canvas sc ON c.canvas_id = sc.canvas_id
  INNER JOIN `peya-bi-tools-pro.il_growth.agg_user_lifecycle` aul ON c.user_id = aul.user_id AND aul.user_type_new = 'Active'
  LEFT JOIN `peya-bi-tools-pro.il_core.dim_user` du ON c.user_id = du.user_id
  LEFT JOIN `peya-bi-tools-pro.il_core.dim_country` dc ON du.country_id = dc.country_id
  WHERE sc.push_type != 3
    AND du.country_id IN UNNEST(country_ids)
    AND c.event_timestamp >= TIMESTAMP_SUB(d_start, INTERVAL 7 DAY) 
    AND dc.timezone IS NOT NULL
    AND c.event IN ('experiment_step_split_entry', 'push_notify_send')
    AND c.push_notify_open > 0
)
SELECT b.*, occ.occasion
FROM base b
LEFT JOIN `peya-bi-tools-pro.il_core.dim_occasion` occ ON (
    (occ.from_time <= occ.to_time AND b.event_local_time BETWEEN occ.from_time AND occ.to_time)
    OR
    (occ.from_time > occ.to_time AND (b.event_local_time >= occ.from_time OR b.event_local_time <= occ.to_time))
)
WHERE LOWER(occ.occasion) IN ('breakfast', 'lunch', 'snack', 'dinner')
QUALIFY ROW_NUMBER() OVER(PARTITION BY b.user_id, b.event_timestamp ORDER BY occ.from_time) = 1;

-- 3. Órdenes Consolidadas
CREATE OR REPLACE TEMP TABLE base_orders
PARTITION BY DATE(order_local_ts)
CLUSTER BY user_id AS
SELECT 
    fo.user.id AS user_id,
    fo.order_id,
    fo.country_id,
    fo.registered_at AS order_local_ts,
    CASE WHEN fo.business_type.business_type_id = 1 THEN 1 ELSE 2 END AS order_type
FROM `peya-bi-tools-pro.il_core.fact_orders` fo
WHERE fo.is_test = FALSE
    AND fo.order_status = "CONFIRMED"
    AND fo.country_id IN UNNEST(country_ids)
    AND fo.business_type.business_type_id IN (1, 2, 6, 4, 12)
    AND fo.registered_date >= DATE_SUB(DATE(d_start), INTERVAL 7 DAY);

-- 4. Unión Final y Atribución
CREATE OR REPLACE TEMP TABLE push_events_full 
CLUSTER BY user_id AS 
SELECT 
    b.*,
    MAX(CASE WHEN o.order_id IS NOT NULL THEN 1 ELSE 0 END) OVER(PARTITION BY b.user_id, b.event_timestamp) as has_order
FROM push_events_base b
LEFT JOIN base_orders o ON b.user_id = o.user_id 
    AND b.country_id = o.country_id
    AND b.push_type = o.order_type 
    AND o.order_local_ts > b.event_local_timestamp
    AND o.order_local_ts BETWEEN b.event_local_timestamp AND TIMESTAMP_ADD(b.event_local_timestamp, INTERVAL 24 HOUR);

CREATE OR REPLACE TEMP TABLE push_events_full_final
CLUSTER BY user_id AS
SELECT
  user_id, country_id, timezone, push_type, week_start_local,
  CASE day_of_week_num
    WHEN 2 THEN 'MON' WHEN 3 THEN 'TUE' WHEN 4 THEN 'WED' WHEN 5 THEN 'THU' 
    WHEN 6 THEN 'FRI' WHEN 7 THEN 'SAT' WHEN 1 THEN 'SUN'
  END AS day_of_week,
  UPPER(occasion) AS occasion,
  CONCAT(
    CASE day_of_week_num WHEN 2 THEN 'MON' WHEN 3 THEN 'TUE' WHEN 4 THEN 'WED' WHEN 5 THEN 'THU' WHEN 6 THEN 'FRI' WHEN 7 THEN 'SAT' WHEN 1 THEN 'SUN' END,
    '_', UPPER(occasion)
  ) AS slot,
  MAX(CASE WHEN COALESCE(has_order, 0) > 0 THEN 1 ELSE 0 END) AS target_conv
FROM push_events_full 
GROUP BY 1,2,3,4,5,6,7,8;

-- =================================================================================
-- Armado de Features
-- =================================================================================

-- Vertical preference & Activity
CREATE OR REPLACE TEMP TABLE user_order_affinity_features AS
WITH reference_weeks AS (
  SELECT DISTINCT user_id, week_start_local FROM push_events_full_final
),
user_orders_local AS (
  SELECT 
    fo.user.id AS user_id,
    fo.registered_date AS order_local_datetime,
    CASE 
      WHEN fo.business_type.business_type_id = 1 THEN 1 
      WHEN fo.business_type.business_type_id IN (2, 6, 4, 12) THEN 2
      ELSE 3 
    END AS vertical
  FROM `peya-bi-tools-pro.il_core.fact_orders` fo
  WHERE fo.is_test = FALSE
    AND fo.order_status = "CONFIRMED"
    AND fo.country_id IN UNNEST(country_ids)
    AND fo.registered_date >= DATE_SUB(DATE(d_start), INTERVAL 180 DAY)
),
order_metrics AS (
  SELECT
    r.user_id,
    r.week_start_local,
    COUNTIF(h.vertical = 1) AS food_orders_180d,
    COUNTIF(h.vertical != 3) AS total_orders_180d
  FROM reference_weeks r
  INNER JOIN user_orders_local h ON r.user_id = h.user_id
    AND h.order_local_datetime < DATETIME(r.week_start_local)
    AND DATETIME_DIFF(DATETIME(r.week_start_local), h.order_local_datetime, DAY) <= 180
  GROUP BY 1, 2
)
SELECT
  user_id, week_start_local, total_orders_180d,
  SAFE_DIVIDE(food_orders_180d, total_orders_180d) AS food_order_ratio
FROM order_metrics;

-- AOV
CREATE OR REPLACE TEMP TABLE user_order_recency_aov AS
WITH reference_weeks AS (
  SELECT DISTINCT user_id, week_start_local FROM push_events_full_final
),
order_history AS (
  SELECT 
    fo.user.id AS user_id,
    DATETIME(CAST(fo.registered_date AS TIMESTAMP), dc.timezone) AS order_local_datetime,
    coalesce(fo.total_amount / cast(dce.rate_eu as float64), 0) AS total_amount_eur
  FROM `peya-bi-tools-pro.il_core.fact_orders` fo
  LEFT JOIN `peya-bi-tools-pro.il_core.dim_country` dc ON fo.country_id = dc.country_id
  LEFT JOIN `peya-bi-tools-pro.il_core.dim_currency_exchange` dce ON dc.currency_id = dce.currency_id 
    AND DATE_TRUNC(fo.registered_date, MONTH) = DATE_TRUNC(dce.currency_exchange_date, MONTH)
  WHERE fo.is_test = FALSE
    AND fo.order_status = "CONFIRMED"
    AND fo.country_id IN UNNEST(country_ids)
    AND fo.registered_date >= DATE_SUB(DATE(d_start), INTERVAL 30 DAY)
)
SELECT
  r.user_id,
  r.week_start_local,
  ROUND(SAFE_DIVIDE(SUM(h.total_amount_eur), NULLIF(COUNT(h.user_id), 0)), 4) AS avg_ticket_eur_30d
FROM reference_weeks r
LEFT JOIN order_history h ON r.user_id = h.user_id AND h.order_local_datetime < DATETIME(r.week_start_local)
GROUP BY 1, 2;


-- =================================================================================
-- TABLA FINAL
-- =================================================================================

CREATE OR REPLACE TABLE `peya-growth-and-onboarding.ml_cross.p_conv_sharp_gemini` 
PARTITION BY date_week_start_local
CLUSTER BY user_id
AS
SELECT 
    base.*,
    DATE(base.week_start_local) AS date_week_start_local,
    uoa.total_orders_180d,
    uoa.food_order_ratio,
    uora.avg_ticket_eur_30d
FROM push_events_full_final base
LEFT JOIN user_order_affinity_features uoa ON base.user_id = uoa.user_id AND base.week_start_local = uoa.week_start_local
LEFT JOIN user_order_recency_aov uora ON base.user_id = uora.user_id AND base.week_start_local = uora.week_start_local
