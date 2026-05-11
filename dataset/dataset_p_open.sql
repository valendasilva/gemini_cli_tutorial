-- =================================================================================
-- SCRIPT: P_OPEN_SHARP_WITH_FEATURES
-- DESCRIPCIÓN: Ingeniería de variables para modelo de Propensión de Apertura (Push)
-- =================================================================================

DECLARE country_ids ARRAY<INT64> DEFAULT [3, 7, 18, 15];
--DECLARE d_start TIMESTAMP DEFAULT TIMESTAMP("2026-04-10 00:00:00 UTC");
DECLARE d_start TIMESTAMP DEFAULT TIMESTAMP("2026-03-09 00:00:00 UTC");

-- 1. Canvases seleccionados (Food & Groceries)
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

-- 2. Base de eventos relevantes (Conversión a LOCAL y filtrado inicial)
CREATE OR REPLACE TEMP TABLE push_events_base
CLUSTER BY user_id AS
WITH base AS (
  SELECT
    c.user_id,
    du.country_id,
    dc.timezone,
    sc.push_type,
    c.event,
    c.event_timestamp,
    c.push_notify_send,
    c.push_notify_open,
    c.push_notify_open_user,
    DATETIME(c.event_timestamp, dc.timezone) AS event_local_datetime,
    DATE(DATETIME(c.event_timestamp, dc.timezone)) AS event_local_date,
    TIME(DATETIME(c.event_timestamp, dc.timezone)) AS event_local_time,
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
)
SELECT b.*, occ.occasion
FROM base b
LEFT JOIN `peya-bi-tools-pro.il_core.dim_occasion` occ ON (
    (occ.from_time <= occ.to_time AND b.event_local_time BETWEEN occ.from_time AND occ.to_time)
    OR
    (occ.from_time > occ.to_time AND (b.event_local_time >= occ.from_time OR b.event_local_time <= occ.to_time))
)
WHERE LOWER(occ.occasion) IN ('breakfast', 'lunch', 'snack', 'dinner');

-- 3. Tabla base de Entrenamiento (Agregación por Slot)
CREATE OR REPLACE TEMP TABLE p_open_sharp_base_aux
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
  COUNTIF(event = 'push_notify_send') AS n_send_rows_in_slot,
  MAX(CASE WHEN COALESCE(push_notify_open, 0) > 0 THEN 1 ELSE 0 END) AS target_open
FROM push_events_base
GROUP BY 1,2,3,4,5,6,7,8
HAVING n_send_rows_in_slot > 0;

-- =================================================================================
-- NUEVO PASO: MUESTREO ESTRATIFICADO (EJEMPLO AL 10%)
-- =================================================================================
CREATE OR REPLACE TEMP TABLE sampled_users AS
SELECT user_id
FROM (
  SELECT 
    user_id,
    country_id,
    -- Generamos un hash determinista para que el sample sea consistente
    ABS(MOD(FARM_FINGERPRINT(CAST(user_id AS STRING)), 100)) as bucket
  FROM p_open_sharp_base_aux
  GROUP BY 1, 2
)
-- Aquí cambias el 10 por el porcentaje que quieras (10 = 10%, 20 = 20%, etc.)
WHERE bucket < 10;

-- Sobreescribimos la base para que solo tenga los usuarios elegidos
-- De aquí en adelante, todos los JOINs pesados de la query procesarán 90% menos datos.
CREATE OR REPLACE TEMP TABLE p_open_sharp_base AS
SELECT b.* FROM p_open_sharp_base_aux b
INNER JOIN sampled_users s ON b.user_id = s.user_id;

-- 4. Historia Local de CRM (Pre-procesado para Features)
CREATE OR REPLACE TEMP TABLE historical_events_local AS
SELECT
  c.user_id,
  dc.timezone,
  DATETIME(c.event_timestamp, dc.timezone) AS event_local_datetime,
  CASE WHEN COALESCE(c.push_notify_send, 0) > 0 THEN 1 ELSE 0 END AS is_send,
  CASE WHEN COALESCE(c.push_notify_open, 0) > 0 THEN 1 ELSE 0 END AS is_open,
  sc.push_type,
  CONCAT(
    CASE EXTRACT(DAYOFWEEK FROM DATETIME(c.event_timestamp, dc.timezone))
      WHEN 2 THEN 'MON' WHEN 3 THEN 'TUE' WHEN 4 THEN 'WED' WHEN 5 THEN 'THU' WHEN 6 THEN 'FRI' WHEN 7 THEN 'SAT' WHEN 1 THEN 'SUN' END,
    '_', UPPER(occ.occasion)
  ) AS hist_slot
FROM `peya-datamarts-pro.dm_growth.canvas_curated` c
INNER JOIN sampled_users su ON c.user_id = su.user_id 
INNER JOIN selected_canvas sc ON c.canvas_id = sc.canvas_id
LEFT JOIN `peya-bi-tools-pro.il_core.dim_user` du ON c.user_id = du.user_id
LEFT JOIN `peya-bi-tools-pro.il_core.dim_country` dc ON du.country_id = dc.country_id
LEFT JOIN `peya-bi-tools-pro.il_core.dim_occasion` occ ON (
    (occ.from_time <= occ.to_time AND TIME(DATETIME(c.event_timestamp, dc.timezone)) BETWEEN occ.from_time AND occ.to_time)
    OR
    (occ.from_time > occ.to_time AND (TIME(DATETIME(c.event_timestamp, dc.timezone)) >= occ.from_time OR TIME(DATETIME(c.event_timestamp, dc.timezone)) <= occ.to_time))
)
WHERE c.event IN ('experiment_step_split_entry', 'push_notify_send')
  AND du.country_id IN UNNEST(country_ids)
  AND c.event_timestamp >= TIMESTAMP_SUB(d_start, INTERVAL 35 DAY) 
  AND dc.timezone IS NOT NULL;

-- 5. Global Open Rate (PIT 30d)
CREATE OR REPLACE TEMP TABLE user_global_features AS
WITH reference_weeks AS (SELECT DISTINCT user_id, week_start_local FROM p_open_sharp_base)
SELECT
  r.week_start_local, r.user_id,
  SAFE_DIVIDE(
    COUNTIF(h.is_open > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30), 
    COUNTIF(h.is_send > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30)
  ) AS global_or_30d,
  COUNTIF(h.is_send > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30) AS total_sends_30d
FROM reference_weeks r
INNER JOIN historical_events_local h ON r.user_id = h.user_id AND h.event_local_datetime < DATETIME(r.week_start_local)
GROUP BY 1, 2;

-- 6. Slot Affinity (PIT 30d)
CREATE OR REPLACE TEMP TABLE user_slot_affinity_features AS
WITH reference_weeks AS (SELECT DISTINCT user_id, week_start_local, slot FROM p_open_sharp_base)
SELECT
  r.user_id, r.week_start_local, r.slot,
  COUNTIF(h.hist_slot = r.slot AND h.is_send > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30) AS slot_sends_30d,
  SAFE_DIVIDE(
    COUNTIF(h.hist_slot = r.slot AND h.is_open > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30), 
    COUNTIF(h.hist_slot = r.slot AND h.is_send > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 30)
  ) AS slot_affinity_30d
FROM reference_weeks r
INNER JOIN historical_events_local h ON r.user_id = h.user_id AND h.event_local_datetime < DATETIME(r.week_start_local)
GROUP BY 1, 2, 3;

-- 7. Recency & Fatigue
CREATE OR REPLACE TEMP TABLE user_recency_fatigue AS
WITH reference_weeks AS (SELECT DISTINCT user_id, week_start_local FROM p_open_sharp_base)
SELECT
  r.user_id, r.week_start_local,
  DATETIME_DIFF(DATETIME(r.week_start_local), MAX(IF(h.is_open > 0, h.event_local_datetime, NULL)), DAY) AS days_since_last_open,
  COUNTIF(h.is_send > 0 AND DATETIME_DIFF(DATETIME(r.week_start_local), h.event_local_datetime, DAY) <= 7) AS pushes_sent_last_7d
FROM reference_weeks r
INNER JOIN historical_events_local h ON r.user_id = h.user_id AND h.event_local_datetime < DATETIME(r.week_start_local)
GROUP BY 1, 2;

-- 8. Push Type Balance
CREATE OR REPLACE TEMP TABLE user_push_balance_features AS
WITH reference_weeks AS (SELECT DISTINCT user_id, week_start_local FROM p_open_sharp_base),
historical_counts AS (
  SELECT
    r.user_id, 
    r.week_start_local, -- CORREGIDO: Coma agregada
    COUNTIF(sc.push_type = 1) AS food_sends_30d,
    COUNTIF(sc.push_type = 2) AS groceries_sends_30d
  FROM reference_weeks r
  INNER JOIN `peya-datamarts-pro.dm_growth.canvas_curated` c ON r.user_id = c.user_id
  INNER JOIN selected_canvas sc ON c.canvas_id = sc.canvas_id
  WHERE c.event_timestamp < TIMESTAMP(r.week_start_local)
    AND c.event_timestamp >= TIMESTAMP_SUB(TIMESTAMP(r.week_start_local), INTERVAL 35 DAY)
    AND COALESCE(c.push_notify_send, 0) > 0
  GROUP BY 1, 2
)
SELECT
  user_id, week_start_local, food_sends_30d, groceries_sends_30d,
  SAFE_DIVIDE(food_sends_30d, (food_sends_30d + groceries_sends_30d)) AS food_push_ratio_30d,
  CASE 
    WHEN food_sends_30d > 0 AND groceries_sends_30d = 0 THEN 1 
    WHEN groceries_sends_30d > 0 AND food_sends_30d = 0 THEN 2 
    WHEN food_sends_30d > groceries_sends_30d THEN 3 
    WHEN groceries_sends_30d > food_sends_30d THEN 4 
    ELSE 5 
  END AS user_push_profile
FROM historical_counts;

-- 9. Afinidad de Consumo (Fact Orders)
CREATE OR REPLACE TEMP TABLE user_order_affinity_features AS
WITH reference_weeks AS (
  SELECT DISTINCT user_id, week_start_local FROM p_open_sharp_base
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
    AND fo.country_id IN UNNEST(country_ids) -- Filtro temprano
    AND fo.registered_date >= DATE_SUB(DATE(d_start), INTERVAL 180 DAY)
),
order_metrics AS (
  SELECT
    r.user_id,
    r.week_start_local,
    COUNTIF(h.vertical = 1) AS food_orders_180d,
    COUNTIF(h.vertical = 2) AS groceries_orders_180d,
    COUNTIF(h.vertical != 3) AS total_orders_180d
  FROM reference_weeks r
  INNER JOIN user_orders_local h ON r.user_id = h.user_id
    AND h.order_local_datetime < DATETIME(r.week_start_local)
    AND DATETIME_DIFF(DATETIME(r.week_start_local), h.order_local_datetime, DAY) <= 180
  GROUP BY 1, 2
)
SELECT
  user_id, week_start_local, food_orders_180d, groceries_orders_180d,
  SAFE_DIVIDE(food_orders_180d, total_orders_180d) AS food_order_ratio,
  CASE 
    WHEN total_orders_180d = 0 THEN 0 
    WHEN food_orders_180d > 0 AND groceries_orders_180d = 0 THEN 1 
    WHEN groceries_orders_180d > 0 AND food_orders_180d = 0 THEN 2 
    WHEN SAFE_DIVIDE(food_orders_180d, total_orders_180d) BETWEEN 0.4 AND 0.6 THEN 3 
    WHEN food_orders_180d > groceries_orders_180d THEN 4 
    ELSE 5 
  END AS main_vertical_preference
FROM order_metrics;

-- 10. Recencia de Órdenes y AOV (Simplificado en una tabla por performance)
CREATE OR REPLACE TEMP TABLE user_order_recency_aov AS
WITH reference_weeks AS (
  SELECT DISTINCT user_id, week_start_local FROM p_open_sharp_base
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
    AND fo.registered_date >= DATE_SUB(DATE(d_start), INTERVAL 180 DAY)
)
SELECT
  r.user_id,
  r.week_start_local,
  DATETIME_DIFF(DATETIME(r.week_start_local), MAX(h.order_local_datetime), DAY) AS days_since_last_order,
  CASE WHEN DATETIME_DIFF(DATETIME(r.week_start_local), MAX(h.order_local_datetime), HOUR) <= 48 THEN 1 ELSE 0 END AS ordered_last_weekend_flag,
  ROUND(SAFE_DIVIDE(SUM(IF(DATETIME_DIFF(DATETIME(r.week_start_local), h.order_local_datetime, DAY) <= 30, h.total_amount_eur, 0)), 
              NULLIF(COUNTIF(DATETIME_DIFF(DATETIME(r.week_start_local), h.order_local_datetime, DAY) <= 30), 0)), 4) AS avg_ticket_eur_30d
FROM reference_weeks r
LEFT JOIN order_history h ON r.user_id = h.user_id AND h.order_local_datetime < DATETIME(r.week_start_local)
GROUP BY 1, 2;

-- 11. Payday y Weekend Buffer
CREATE OR REPLACE TEMP TABLE user_payday_weekend AS
SELECT
  user_id,
  week_start_local,
  slot,
  CASE 
    WHEN EXTRACT(DAY FROM DATE_ADD(DATE(week_start_local), INTERVAL (CASE day_of_week WHEN 'MON' THEN 0 WHEN 'TUE' THEN 1 WHEN 'WED' THEN 2 WHEN 'THU' THEN 3 WHEN 'FRI' THEN 4 WHEN 'SAT' THEN 5 WHEN 'SUN' THEN 6 END) DAY)) >= 28 
      OR EXTRACT(DAY FROM DATE_ADD(DATE(week_start_local), INTERVAL (CASE day_of_week WHEN 'MON' THEN 0 WHEN 'TUE' THEN 1 WHEN 'WED' THEN 2 WHEN 'THU' THEN 3 WHEN 'FRI' THEN 4 WHEN 'SAT' THEN 5 WHEN 'SUN' THEN 6 END) DAY)) <= 5 THEN 1
    WHEN EXTRACT(DAY FROM DATE_ADD(DATE(week_start_local), INTERVAL (CASE day_of_week WHEN 'MON' THEN 0 WHEN 'TUE' THEN 1 WHEN 'WED' THEN 2 WHEN 'THU' THEN 3 WHEN 'FRI' THEN 4 WHEN 'SAT' THEN 5 WHEN 'SUN' THEN 6 END) DAY)) BETWEEN 14 AND 17 THEN 1
    ELSE 0 
  END AS is_payday_window,
  CASE 
    WHEN (day_of_week = 'THU' AND occasion = 'DINNER') OR (day_of_week = 'FRI' AND occasion IN ('SNACK', 'DINNER')) THEN 1
    ELSE 0 
  END AS is_weekend_eve
FROM p_open_sharp_base;

-- =================================================================================
-- TABLA FINAL: ENSAMBLADO DE FEATURES
-- =================================================================================

--CREATE OR REPLACE TABLE `peya-growth-and-onboarding.ml_cross.p_open_sharp_with_features` 
CREATE OR REPLACE TABLE `peya-growth-and-onboarding.ml_cross.p_open_sharp_with_features_sampled` 
PARTITION BY date_week_start_local
CLUSTER BY user_id
AS
SELECT 
    base.*,
    DATE(base.week_start_local) AS date_week_start_local,
    feat.global_or_30d,
    feat.total_sends_30d,
    slot_feat.slot_sends_30d,
    slot_feat.slot_affinity_30d,
    recency_feat.days_since_last_open,
    recency_feat.pushes_sent_last_7d,
    balance_feat.food_push_ratio_30d,
    balance_feat.user_push_profile,
    order_feat.food_order_ratio,
    order_feat.main_vertical_preference,
    ord_rec.days_since_last_order AS days_since_last_order_batch,
    ord_rec.ordered_last_weekend_flag,
    ord_rec.avg_ticket_eur_30d,
    pw.is_payday_window,
    pw.is_weekend_eve,
    CASE WHEN income_feat.income = 'LOW' THEN 1
         WHEN income_feat.income = 'MID-LOW' THEN 2
         WHEN income_feat.income = 'MID' THEN 3
         WHEN income_feat.income = 'MID-HIGH' THEN 4
         WHEN income_feat.income = 'HIGH' THEN 5
         ELSE 0 END AS income_level,
    ltv_users.pclv_10_years,
    CASE WHEN LOWER(aul.lifecycle_stage) = 'prospect' THEN 1
         WHEN LOWER(aul.lifecycle_stage) = 'new' THEN 2
         WHEN LOWER(aul.lifecycle_stage) = 'onboarded' THEN 3
         WHEN LOWER(aul.lifecycle_stage) = 'stable' THEN 4
         WHEN LOWER(aul.lifecycle_stage) = 'heavy' THEN 5
         WHEN LOWER(aul.lifecycle_stage) = 'super heavy' THEN 6
         ELSE 0 END AS lifecycle_level
FROM p_open_sharp_base base
LEFT JOIN user_global_features feat ON base.user_id = feat.user_id AND base.week_start_local = feat.week_start_local
LEFT JOIN user_slot_affinity_features slot_feat ON base.user_id = slot_feat.user_id AND base.week_start_local = slot_feat.week_start_local AND base.slot = slot_feat.slot
LEFT JOIN user_recency_fatigue recency_feat ON base.user_id = recency_feat.user_id AND base.week_start_local = recency_feat.week_start_local
LEFT JOIN user_push_balance_features balance_feat ON base.user_id = balance_feat.user_id AND base.week_start_local = balance_feat.week_start_local
LEFT JOIN user_order_affinity_features order_feat ON base.user_id = order_feat.user_id AND base.week_start_local = order_feat.week_start_local
LEFT JOIN user_order_recency_aov ord_rec ON base.user_id = ord_rec.user_id AND base.week_start_local = ord_rec.week_start_local
LEFT JOIN user_payday_weekend pw ON base.user_id = pw.user_id AND base.week_start_local = pw.week_start_local AND base.slot = pw.slot
LEFT JOIN `peya-bi-tools-pro.il_growth.user_income` income_feat ON base.user_id = income_feat.user_id 
LEFT JOIN `peya-growth-and-onboarding.ml_cross.ltv_onboarded_users_3_months` ltv_users ON base.user_id = ltv_users.user_id 
  AND DATE_TRUNC(ltv_users.evaluation_date, MONTH) = DATE_TRUNC(DATE(base.week_start_local), MONTH)
LEFT JOIN `peya-bi-tools-pro.il_growth.agg_user_lifecycle` aul ON base.user_id = aul.user_id 
