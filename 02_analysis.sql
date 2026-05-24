-- ============================================================
--  QuickBite Business Analysis
--  DB: intermediate
--  Description: Answers four business problems using the
--               clean_* tables produced by 01_cleaning.sql.
--               Run 01_cleaning.sql first.
-- ============================================================

USE intermediate;


-- ============================================================
-- PROBLEM A: Is delivery time related to distance?
--            Which riders are underperforming?
-- ============================================================

-- ------------------------------------------------------------
-- A1: Speed per order (km / min) to get a sense of variance
--     Not a summary -- use this to eyeball individual orders
-- ------------------------------------------------------------
SELECT
    order_id,
    distance,
    delivery_time_mins,
    ROUND(distance / delivery_time_mins, 2)     AS speed_km_per_min,
    ROUND(delivery_time_mins / distance, 1)     AS mins_per_km
FROM clean_orders
WHERE order_status = 'Delivered';


-- ------------------------------------------------------------
-- A2: Identify consistently slow riders
--     Method: rank riders by average delivery time using
--     NTILE(4); band 1 = slowest 25%.
--     Riders with fewer than 2 completed orders are excluded
--     to avoid flagging someone on a single bad day.
-- ------------------------------------------------------------
SELECT
    t.rider_id,
    r.full_name,
    t.orders,
    t.avg_delivery_time,
    t.band
FROM (
    SELECT
        rider_id,
        COUNT(*)                                                AS orders,
        ROUND(AVG(delivery_time_mins), 1)                       AS avg_delivery_time,
        NTILE(4) OVER (ORDER BY AVG(delivery_time_mins) DESC)   AS band
    FROM clean_orders
    WHERE order_status = 'Delivered'
    GROUP BY rider_id
    HAVING COUNT(*) >= 2
) t
JOIN clean_riders r ON t.rider_id = r.rider_id
WHERE t.band = 1;


-- ------------------------------------------------------------
-- A3: Control for distance -- find riders slow per km
--     A high avg_mins_per_km means the rider is slow even
--     relative to the distance they cover, which is the
--     fairest measure of underperformance.
-- ------------------------------------------------------------
SELECT
    rider_id,
    ROUND(AVG(delivery_time_mins), 1)                           AS avg_delivery_mins,
    ROUND(AVG(distance), 2)                                     AS avg_distance_km,
    ROUND(AVG(delivery_time_mins / NULLIF(distance, 0)), 1)     AS avg_mins_per_km
FROM clean_orders
WHERE order_status = 'Delivered'
GROUP BY rider_id
HAVING COUNT(*) >= 2
ORDER BY avg_mins_per_km DESC;


-- ------------------------------------------------------------
-- A4: Does distance actually correlate with delivery time?
--     Method: bucket orders into short / medium / long using
--     NTILE(3) after removing slow-rider noise, then compare
--     average delivery times across buckets.
--     A clear step-up across buckets confirms the relationship.
-- ------------------------------------------------------------
SELECT
    ROUND(AVG(distance), 2)             AS avg_distance_km,
    ROUND(AVG(delivery_time_mins), 1)   AS avg_delivery_mins,
    MIN(delivery_time_mins)             AS fastest_mins,
    MAX(delivery_time_mins)             AS slowest_mins,
    CASE dis_band
        WHEN 1 THEN 'short'
        WHEN 2 THEN 'medium'
        ELSE        'long'
    END                                 AS distance_category
FROM (
    SELECT
        *,
        NTILE(3) OVER (ORDER BY distance ASC) AS dis_band
    FROM clean_orders
    WHERE order_status = 'Delivered'
      -- Exclude slow riders so their bias doesn't inflate long-distance times
      AND rider_id NOT IN (
          SELECT rider_id FROM (
              SELECT
                  rider_id,
                  NTILE(4) OVER (ORDER BY AVG(delivery_time_mins) DESC) AS band
              FROM clean_orders
              WHERE order_status = 'Delivered'
              GROUP BY rider_id
              HAVING COUNT(*) >= 2
          ) ranked
          WHERE band = 1
      )
) bucketed
GROUP BY dis_band, distance_category
ORDER BY FIELD(distance_category, 'short', 'medium', 'long');


-- ============================================================
-- PROBLEM B: Which restaurants are underperforming?
-- ============================================================

-- ------------------------------------------------------------
-- B1: City-level revenue baseline
--     Use this to understand what "normal" looks like in each
--     city before judging individual restaurants.
-- ------------------------------------------------------------
SELECT
    r.city,
    COUNT(*)                            AS total_orders,
    ROUND(SUM(o.total_amount), 0)       AS total_revenue,
    ROUND(AVG(o.total_amount), 0)       AS avg_order_value
FROM clean_orders o
JOIN clean_restaurants r ON o.restaurant_id = r.restaurant_id
WHERE o.order_status = 'Delivered'
GROUP BY r.city
ORDER BY total_revenue DESC;


-- ------------------------------------------------------------
-- B2: Restaurant-level performance with city average overlay
--     Useful for a first pass before percentile ranking.
-- ------------------------------------------------------------
SELECT
    r.restaurant_id,
    r.city,
    ROUND(AVG(o.total_amount), 0)                                       AS avg_order_value,
    COUNT(*)                                                             AS orders,
    ROUND(AVG(AVG(o.total_amount)) OVER (PARTITION BY r.city), 0)       AS city_avg_order_value
FROM clean_orders o
JOIN clean_restaurants r ON r.restaurant_id = o.restaurant_id
GROUP BY r.restaurant_id, r.city
ORDER BY r.city, avg_order_value;


-- ------------------------------------------------------------
-- B3: Performance tier per restaurant using CUME_DIST
--     Method: rank each restaurant within its city by both
--     total revenue and order volume. Restaurants in the
--     bottom third on both dimensions are flagged as
--     underperformers -- low revenue AND low volume is a
--     clearer signal than either metric alone.
-- ------------------------------------------------------------
SELECT
    *,
    CASE
        WHEN revenue_percentile >= 0.66 AND order_percentile >= 0.66 THEN 'top performer'
        WHEN revenue_percentile <  0.33 AND order_percentile <  0.33 THEN 'underperformer'
        ELSE 'average'
    END AS performance_tier
FROM (
    SELECT
        restaurant_id,
        city,
        orders,
        total_revenue,
        -- Percentile within city: 1.0 = best in city
        ROUND(CUME_DIST() OVER (PARTITION BY city ORDER BY total_revenue), 3) AS revenue_percentile,
        ROUND(CUME_DIST() OVER (PARTITION BY city ORDER BY orders), 3)        AS order_percentile
    FROM (
        SELECT
            o.restaurant_id,
            r.city,
            COUNT(*)                            AS orders,
            ROUND(SUM(o.total_amount), 0)       AS total_revenue
        FROM clean_orders o
        JOIN clean_restaurants r ON o.restaurant_id = r.restaurant_id
        WHERE r.is_active = 'yes'
          AND o.order_status = 'Delivered'
        GROUP BY o.restaurant_id, r.city
        -- Minimum 2 orders required for a meaningful comparison
        HAVING COUNT(*) >= 2
    ) base
) ranked
ORDER BY performance_tier, city, revenue_percentile;


-- ============================================================
-- PROBLEM C: Where are cancellations concentrated?
-- ============================================================

-- ------------------------------------------------------------
-- C1: Overall cancellation rate
-- ------------------------------------------------------------
SELECT
    COUNT(*)                                                                        AS total_orders,
    SUM(CASE WHEN order_status = 'Cancelled' THEN 1 ELSE 0 END)                    AS cancelled_orders,
    ROUND(SUM(CASE WHEN order_status = 'Cancelled' THEN 1 ELSE 0 END) * 100.0
          / COUNT(*), 1)                                                            AS cancel_pct
FROM clean_orders;


-- ------------------------------------------------------------
-- C2: Cancellation rate by city
--     Joining to clean_restaurants (not clean_riders) to get
--     the city the order was placed in, not the rider's city.
-- ------------------------------------------------------------
SELECT
    r.city,
    COUNT(*)                                                                        AS total_orders,
    SUM(CASE WHEN o.order_status = 'Cancelled' THEN 1 ELSE 0 END)                  AS cancelled_orders,
    ROUND(SUM(CASE WHEN o.order_status = 'Cancelled' THEN 1 ELSE 0 END) * 100.0
          / COUNT(*), 1)                                                            AS cancel_pct
FROM clean_orders o
JOIN clean_restaurants r ON o.restaurant_id = r.restaurant_id
GROUP BY r.city
ORDER BY cancel_pct DESC;


-- ------------------------------------------------------------
-- C3: Cancellation rate by restaurant, with volume tier
--     High cancel_pct at a high-volume restaurant (tier 1)
--     is a more urgent problem than the same rate at a
--     low-volume one (tier 3).
-- ------------------------------------------------------------
SELECT
    restaurant_id,
    city,
    total_orders,
    cancelled_orders,
    cancel_pct,
    -- Tier 1 = highest order volume restaurants
    NTILE(3) OVER (ORDER BY total_orders DESC) AS volume_tier
FROM (
    SELECT
        o.restaurant_id,
        r.city,
        COUNT(*)                                                                    AS total_orders,
        SUM(CASE WHEN o.order_status = 'Cancelled' THEN 1 ELSE 0 END)              AS cancelled_orders,
        ROUND(SUM(CASE WHEN o.order_status = 'Cancelled' THEN 1 ELSE 0 END) * 100.0
              / COUNT(*), 1)                                                        AS cancel_pct
    FROM clean_orders o
    JOIN clean_restaurants r ON o.restaurant_id = r.restaurant_id
    GROUP BY o.restaurant_id, r.city
    HAVING COUNT(*) > 1
) base
ORDER BY volume_tier, cancel_pct DESC;


-- ------------------------------------------------------------
-- C4: Cancellation rate by time of day
--     Hours are grouped into business-meaningful buckets.
--     cancel_pct is the key metric -- raw count alone is
--     misleading since peak hours naturally have more orders.
-- ------------------------------------------------------------
SELECT
    time_bucket,
    COUNT(*)                                                                        AS total_orders,
    SUM(CASE WHEN order_status = 'Cancelled' THEN 1 ELSE 0 END)                    AS cancelled_orders,
    ROUND(SUM(CASE WHEN order_status = 'Cancelled' THEN 1 ELSE 0 END) * 100.0
          / COUNT(*), 1)                                                            AS cancel_pct
FROM (
    SELECT
        *,
        CASE
            WHEN HOUR(order_timestamp) BETWEEN 12 AND 15
              OR HOUR(order_timestamp) BETWEEN 19 AND 21 THEN 'peak'
            WHEN HOUR(order_timestamp) BETWEEN 9  AND 11
              OR HOUR(order_timestamp) BETWEEN 16 AND 18 THEN 'moderate'
            WHEN HOUR(order_timestamp) BETWEEN 7  AND 8
              OR HOUR(order_timestamp) BETWEEN 22 AND 23 THEN 'off-peak'
            ELSE 'dead hours'
        END AS time_bucket
    FROM clean_orders
) bucketed
GROUP BY time_bucket
ORDER BY cancel_pct DESC;


-- ============================================================
-- PROBLEM D: Who are our most valuable customers?
-- ============================================================

-- ------------------------------------------------------------
-- D1: Sanity check -- do any customers place two orders at
--     exactly the same timestamp? (Would indicate data issues
--     or order splitting at source.)
-- ------------------------------------------------------------
SELECT
    o1.customer_id,
    o1.order_id,
    o2.order_id       AS duplicate_order_id,
    o1.order_timestamp
FROM clean_orders o1
JOIN clean_orders o2
    ON  o1.customer_id     = o2.customer_id
    AND o1.order_timestamp = o2.order_timestamp
    AND o1.order_id       != o2.order_id;


-- ------------------------------------------------------------
-- D2: City-level summary
--     Establish city baselines before diving into customers.
-- ------------------------------------------------------------
SELECT
    c.city,
    COUNT(*)                            AS total_orders,
    ROUND(SUM(o.total_amount), 0)       AS total_revenue,
    ROUND(AVG(o.total_amount), 0)       AS avg_order_value,
    MIN(o.total_amount)                 AS min_order_value,
    MAX(o.total_amount)                 AS max_order_value
FROM clean_orders o
JOIN clean_customers c ON o.customer_id = c.customer_id
WHERE c.city IS NOT NULL
GROUP BY c.city
ORDER BY total_revenue DESC;


-- ------------------------------------------------------------
-- D3: Customer-level summary
-- ------------------------------------------------------------
SELECT
    o.customer_id,
    c.city,
    COUNT(*)                            AS orders,
    ROUND(SUM(o.total_amount), 0)       AS total_revenue,
    ROUND(AVG(o.total_amount), 0)       AS avg_order_value,
    MIN(o.total_amount)                 AS min_order_value,
    MAX(o.total_amount)                 AS max_order_value
FROM clean_orders o
JOIN clean_customers c ON o.customer_id = c.customer_id
WHERE c.city IS NOT NULL
  AND o.order_status = 'Delivered'
GROUP BY o.customer_id, c.city
ORDER BY orders DESC;


-- ------------------------------------------------------------
-- D4: RFM-style customer scoring
--
--     Three dimensions scored via CUME_DIST (0-1 scale):
--       Recency    -- days since last order (lower = better,
--                     so score is inverted)
--       Frequency  -- orders per day of tenure (higher = better)
--       Value      -- average order value (higher = better)
--
--     Weighted composite score (weights sum to 1.0):
--       Recency   35%
--       Frequency 35%
--       Value     30%
--
--     Customers banded into 5 tiers: 1 = top, 5 = bottom.
-- ------------------------------------------------------------
SELECT
    customer_id,
    orders,
    total_revenue,
    avg_order_value,
    recency_score,
    frequency_score,
    value_score,
    rfm_score,
    -- Band 1 = highest value customers
    NTILE(5) OVER (ORDER BY rfm_score DESC) AS rfm_band
FROM (
    SELECT
        customer_id,
        orders,
        total_revenue,
        avg_order_value,
        days_since_first_order,
        days_since_last_order,
        -- Recency: invert so recent customers score higher
        ROUND(1 - CUME_DIST() OVER (ORDER BY days_since_last_order), 3)         AS recency_score,
        -- Frequency: orders per active day (nullsafe division)
        ROUND(CUME_DIST() OVER (
            ORDER BY orders * 1.0 / NULLIF(days_since_first_order - days_since_last_order, 0)
        ), 3)                                                                    AS frequency_score,
        -- Value: average ticket size
        ROUND(CUME_DIST() OVER (ORDER BY avg_order_value), 3)                   AS value_score,
        -- Weighted composite
        ROUND(
            (1 - CUME_DIST() OVER (ORDER BY days_since_last_order))             * 0.35 +
            CUME_DIST() OVER (
                ORDER BY orders * 1.0 / NULLIF(days_since_first_order - days_since_last_order, 0)
            )                                                                    * 0.35 +
            CUME_DIST() OVER (ORDER BY avg_order_value)                         * 0.30
        , 3)                                                                     AS rfm_score
    FROM (
        SELECT
            customer_id,
            COUNT(*)                                                             AS orders,
            ROUND(SUM(total_amount), 0)                                          AS total_revenue,
            ROUND(AVG(total_amount), 0)                                          AS avg_order_value,
            TIMESTAMPDIFF(DAY, MIN(order_timestamp), '2024-01-20')               AS days_since_first_order,
            TIMESTAMPDIFF(DAY, MAX(order_timestamp), '2024-01-20')               AS days_since_last_order
        FROM clean_orders
        WHERE order_status = 'Delivered'
        GROUP BY customer_id
    ) base
) scored
ORDER BY rfm_score DESC;
