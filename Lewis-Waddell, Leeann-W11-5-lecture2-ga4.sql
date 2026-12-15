-- =====================================================================
-- Lecture 2: Intermediate/Advanced BigQuery for GA4
-- Author: Leeann Lewis-Waddell
-- Dataset: bigquery-public-data.ga4_obfuscated_sample_ecommerce
-- =====================================================================


-- =====================================================================
-- 1) CTEs (WITH) to structure logic
-- =====================================================================

-- Query 1: Total users + new users
-- The CTE builds one row per user and flags anyone with a first_visit
-- or first_open event as new. The outer query counts all users and
-- sums the new-user flags.
WITH UserInfo AS (
  SELECT
    user_pseudo_id,
    MAX(IF(event_name IN ('first_visit', 'first_open'), 1, 0)) AS is_new_user
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201101' AND '20201130'
  GROUP BY user_pseudo_id
)
SELECT
  COUNT(*) AS total_users,
  SUM(is_new_user) AS new_users
FROM UserInfo;


-- =====================================================================
-- 2) Arrays + UNNEST
-- =====================================================================

-- Query 2 (Pattern A): Scalar subquery extraction
-- Pulls page_location out of event_params for each page_view
-- without adding rows.
SELECT
  TIMESTAMP_MICROS(event_timestamp) AS event_time,
  (
    SELECT value.string_value
    FROM UNNEST(event_params)
    WHERE key = 'page_location' LIMIT 1
  ) AS page_location
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE event_name = 'page_view'
  AND _TABLE_SUFFIX BETWEEN '20201201' AND '20201202'
LIMIT 50;


-- Query 3 (Pattern B): Flattening (UNNEST in FROM) for item-level analysis
-- One row per item inside each purchase event, then counts item rows
-- by day and product. The grain changes from event to item row.
SELECT
  event_date,
  item.item_name,
  COUNT(*) AS item_rows
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*` e,
  UNNEST(e.items) AS item
WHERE e.event_name = 'purchase'
  AND _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
GROUP BY event_date, item.item_name
ORDER BY item_rows DESC
LIMIT 20;


-- =====================================================================
-- 3) STRING_AGG, ARRAY_AGG
-- =====================================================================

-- Query 4: Event names seen per day (STRING_AGG)
-- Combines the distinct event names for each day into one
-- comma-separated string.
-- Fix: the lecture text reads "RDER BY"; corrected to ORDER BY so it runs.
SELECT
  event_date,
  STRING_AGG(DISTINCT event_name, ', ' ORDER BY event_name) AS events_seen
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20201203'
GROUP BY event_date
ORDER BY event_date;


-- Query 5 (Use Case 1): Items added to cart (ARRAY_AGG)
-- Task: Create a list of items per session
-- Note: this version groups by user_pseudo_id, so each row is one
-- user's list of add_to_cart items for December 2020.
SELECT
  user_pseudo_id,
  ARRAY_AGG(item_name) AS items_added_to_cart
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`,
  UNNEST(items) AS item
WHERE event_name = 'add_to_cart'
  AND _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
GROUP BY user_pseudo_id
ORDER BY user_pseudo_id
LIMIT 10;


-- Query 6 (Use Case 2): Session-level "cart summary" using ARRAY_AGG
-- The CTE flattens add_to_cart items and pulls ga_session_id from
-- event_params. The outer query builds one row per user session with
-- an event count and a nested list of up to 10 items.
WITH add_to_cart AS (
  SELECT
    user_pseudo_id,
    (
      SELECT value.int_value
      FROM UNNEST(event_params)
      WHERE key = 'ga_session_id'
    ) AS session_id,
    TIMESTAMP_MICROS(event_timestamp) AS event_timestamp,
    i.item_id,
    i.item_name,
    i.quantity,
    i.price
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`,
    UNNEST(items) AS i
  WHERE event_name = 'add_to_cart'
    AND _TABLE_SUFFIX BETWEEN '20210101' AND '20211231'  -- cost control
)
SELECT
  user_pseudo_id,
  session_id,
  COUNT(*) AS total_add_to_cart_events,              -- added insight
  ARRAY_AGG(
    STRUCT(item_id, item_name, quantity, price, event_timestamp)
    ORDER BY quantity DESC, event_timestamp ASC
    LIMIT 10
  ) AS cart_items
FROM add_to_cart
WHERE session_id IS NOT NULL                          -- filter nulls
GROUP BY user_pseudo_id, session_id;


-- =====================================================================
-- 4) Joins (INNER and LEFT)
-- =====================================================================

-- Query 7: Daily users joined with daily purchases (LEFT JOIN)
-- Two CTEs count daily users and daily distinct transactions. The
-- LEFT JOIN keeps every day, IFNULL turns missing purchases into 0,
-- and NULLIF prevents division by zero in the conversion rate.
WITH daily_users AS (
  SELECT
    event_date,
    COUNT(DISTINCT user_pseudo_id) AS users
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
  GROUP BY event_date
),
daily_purchases AS (
  SELECT
    event_date,
    COUNT(DISTINCT
      (SELECT value.string_value
       FROM UNNEST(event_params)
       WHERE key = 'transaction_id')
    ) AS purchases    -- distinct transactions
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE event_name = 'purchase'
    AND _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
  GROUP BY event_date
)
SELECT
  u.event_date,
  u.users,
  -- turns "no purchase row (NULL)" into 0 purchases for a daily time series
  IFNULL(p.purchases, 0) AS purchases,
  -- Conversion rate: what % of daily users made a purchase
  ROUND(
    IFNULL(p.purchases, 0) / NULLIF(u.users, 0) * 100, 2
  ) AS conversion_rate_pct        -- NULLIF prevents division by zero
FROM daily_users u
LEFT JOIN daily_purchases p
  ON u.event_date = p.event_date
ORDER BY u.event_date;


-- =====================================================================
-- 5) Window functions + QUALIFY
-- =====================================================================

-- Query 8: Top 3 event types per day (RANK + QUALIFY)
-- Counts events by day and name, ranks them within each day, and
-- QUALIFY keeps only ranks 1 to 3.
WITH daily_event_counts AS (
  SELECT
    event_date,
    event_name,
    COUNT(*) AS events
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20201207'
  GROUP BY event_date, event_name
)
SELECT
  event_date,
  event_name,
  events,
  RANK() OVER (PARTITION BY event_date ORDER BY events DESC) AS rnk
FROM daily_event_counts
QUALIFY rnk <= 3
ORDER BY event_date, rnk;


-- Query 9: Rolling 7-day average of daily purchases
-- Counts purchase events per day, then averages the current day and
-- the 6 days before it.
WITH daily_purchases AS (
  SELECT
    PARSE_DATE('%Y%m%d', event_date) AS dt,
    COUNT(*) AS purchases
  FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
  WHERE event_name = 'purchase'
    AND _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
  GROUP BY dt
)
SELECT
  dt,
  purchases,
  AVG(purchases) OVER (
    ORDER BY dt
    ROWS BETWEEN 6 PRECEDING AND CURRENT ROW
  ) AS purchases_7d_avg
FROM daily_purchases
ORDER BY dt;


-- =====================================================================
-- 6) Approximate functions
-- =====================================================================

-- Query 10: Approx distinct users per event type
-- APPROX_COUNT_DISTINCT estimates unique users per event name,
-- trading a small amount of accuracy for speed on large data.
SELECT
  event_name,
  APPROX_COUNT_DISTINCT(user_pseudo_id) AS approx_users
FROM `bigquery-public-data.ga4_obfuscated_sample_ecommerce.events_*`
WHERE _TABLE_SUFFIX BETWEEN '20201201' AND '20201231'
GROUP BY event_name
ORDER BY approx_users DESC
LIMIT 15;
