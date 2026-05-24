-- ============================================================
--  QuickBite Data Cleaning Pipeline
--  Source DB : quickbite_raw
--  Target DB : intermediate
--  Description: Deduplicates and standardises all four raw
--               tables into clean_* equivalents. Raw tables
--               are never modified -- they are treated as
--               append-only source data.
-- ============================================================

CREATE DATABASE IF NOT EXISTS intermediate;
USE intermediate;


-- ============================================================
-- SECTION 1: RIDERS
-- Issues fixed:
--   - Duplicate rows removed via DISTINCT
--   - Name casing standardised to lowercase
--   - Phone numbers stripped to last 10 digits (removes +91,
--     dashes, spaces)
--   - City standardised to lowercase
--   - Vehicle type standardised to lowercase
--   - Rating stripped of symbols (★, /5) and cast to DECIMAL;
--     'N/A' values stored as NULL
--   - joined_date parsed from both YYYY-MM-DD and DD-MM-YYYY
-- ============================================================

-- Step 1a: Remove duplicate rows from raw_riders
CREATE TABLE intermediate.deduplicated_riders AS
SELECT DISTINCT * FROM quickbite_raw.raw_riders;

-- Step 1b: Build clean_riders with all standardisation applied
CREATE TABLE intermediate.clean_riders AS
SELECT
    rider_id,
    LOWER(full_name)                                            AS full_name,
    -- Strip all non-numeric characters then take last 10 digits
    RIGHT(REGEXP_REPLACE(phone, '[^0-9]', ''), 10)              AS phone,
    LOWER(city)                                                 AS city,
    LOWER(vehicle)                                              AS vehicle,
    -- Convert rating to numeric; treat 'N/A' as NULL
    CASE
        WHEN TRIM(rating) = 'N/A' THEN NULL
        ELSE CAST(LEFT(REGEXP_REPLACE(rating, '[^0-9.]', ''), 3) AS DECIMAL(2,1))
    END                                                         AS rating,
    -- Handle both date formats present in source data
    CASE
        WHEN joined_date REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
            THEN STR_TO_DATE(joined_date, '%Y-%m-%d')
        WHEN joined_date REGEXP '^[0-9]{2}-[0-9]{2}-[0-9]{4}$'
            THEN STR_TO_DATE(joined_date, '%d-%m-%Y')
    END                                                         AS joined_date
FROM deduplicated_riders;


-- ============================================================
-- SECTION 2: RESTAURANTS
-- Issues fixed:
--   - Cuisine text normalised: slashes replaced with commas,
--     lowercased
--   - avg_cost stripped of currency symbols (₹, Rs, Rs.)
--     and cast to DECIMAL
--   - opens_at / closes_at parsed to TIME
--   - is_active lowercased for consistent comparison
--   - joined_date parsed from both date formats
-- ============================================================

CREATE TABLE intermediate.clean_restaurants AS
SELECT
    restaurant_id,
    name,
    city,
    -- Normalise cuisine: replace '/' separator with ', ' then lowercase
    LOWER(REGEXP_REPLACE(cuisine, '/', ', '))                   AS cuisine,
    -- Strip all non-numeric characters from cost string
    CAST(REGEXP_REPLACE(avg_cost, '[^0-9]', '') AS DECIMAL)     AS avg_cost,
    STR_TO_DATE(opens_at, '%H:%i')                              AS opens_at,
    STR_TO_DATE(closes_at, '%H:%i')                             AS closes_at,
    LOWER(is_active)                                            AS is_active,
    CASE
        WHEN joined_date REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
            THEN STR_TO_DATE(joined_date, '%Y-%m-%d')
        WHEN joined_date REGEXP '^[0-9]{2}-[0-9]{2}-[0-9]{4}$'
            THEN STR_TO_DATE(joined_date, '%d-%m-%Y')
    END                                                         AS joined_date
FROM quickbite_raw.raw_restaurants;


-- ============================================================
-- SECTION 3: ORDERS
-- Issues fixed:
--   - order_timestamp parsed from both YYYY-MM-DD and
--     DD-MM-YYYY datetime formats
--   - delivery_time_mins: values <= 0 (negatives, data entry
--     errors) stored as NULL
--   - total_amount: negative values stored as NULL; currency
--     symbols stripped; cast to DECIMAL
--   - distance_km: 'km' suffix and spaces stripped; cast to FLOAT
--   - order_status: six variants collapsed to two canonical
--     values ('Delivered', 'Cancelled'); anything else is NULL
--   - Rows with NULL customer_id excluded entirely -- they
--     cannot be linked to a customer and are useless for
--     any customer-level analysis
-- ============================================================

CREATE TABLE intermediate.clean_orders AS
SELECT
    order_id,
    customer_id,
    restaurant_id,
    rider_id,
    -- Parse timestamp; return NULL if format is unrecognised
    CASE
        WHEN order_timestamp REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}'
            THEN STR_TO_DATE(order_timestamp, '%Y-%m-%d %H:%i:%s')
        WHEN order_timestamp REGEXP '^[0-9]{2}-[0-9]{2}-[0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2}'
            THEN STR_TO_DATE(order_timestamp, '%d-%m-%Y %H:%i:%s')
        ELSE NULL
    END                                                         AS order_timestamp,
    -- Exclude delivery times that are zero or negative
    CASE
        WHEN CAST(delivery_time_mins AS DECIMAL) <= 0 THEN NULL
        ELSE CAST(delivery_time_mins AS DECIMAL)
    END                                                         AS delivery_time_mins,
    -- Exclude negative amounts (data entry errors); strip currency symbols
    CASE
        WHEN total_amount REGEXP '-[0-9]' THEN NULL
        ELSE CAST(REGEXP_REPLACE(total_amount, '[^0-9]', '') AS DECIMAL)
    END                                                         AS total_amount,
    -- Strip 'km' and whitespace; cast to FLOAT
    CAST(REGEXP_REPLACE(distance_km, '[^0-9.]', '') AS FLOAT)   AS distance,
    -- Collapse all status variants to canonical values
    CASE
        WHEN LOWER(TRIM(order_status)) IN ('delivered', 'done') THEN 'Delivered'
        WHEN LOWER(TRIM(order_status)) = 'cancelled'            THEN 'Cancelled'
        ELSE NULL
    END                                                         AS order_status,
    payment_method
FROM quickbite_raw.raw_orders
-- Exclude rows with no customer reference -- not recoverable
WHERE customer_id IS NOT NULL;


-- ============================================================
-- SECTION 4: CUSTOMERS
-- Issues fixed:
--   - Name casing standardised to lowercase
--   - Invalid emails excluded at row level using REGEXP;
--     this removes: bhavna@@hotmail.com, priya.krishnan@gmail
--     (no TLD), karthik.rao@ (incomplete), vikram.nairoutlook.com
--     (missing @)
--   - Age: zero and negative values stored as NULL;
--     impossibly high values (e.g. 200) also set to NULL
--   - Duplicate phone numbers are kept -- they may be
--     data entry errors but we cannot determine the correct
--     owner without additional context
--   - City lowercased for consistent joining
--   - signup_date parsed from both date formats
-- ============================================================

CREATE TABLE intermediate.clean_customers AS
SELECT
    customer_id,
    LOWER(full_name)                                            AS full_name,
    email,
    phone,
    LOWER(city)                                                 AS city,
    -- Null out impossible age values
    CASE
        WHEN CAST(age AS FLOAT) <= 0  THEN NULL
        WHEN CAST(age AS FLOAT) > 120 THEN NULL
        ELSE CAST(age AS FLOAT)
    END                                                         AS age,
    CASE
        WHEN signup_date REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
            THEN STR_TO_DATE(signup_date, '%Y-%m-%d')
        WHEN signup_date REGEXP '^[0-9]{2}-[0-9]{2}-[0-9]{4}$'
            THEN STR_TO_DATE(signup_date, '%d-%m-%Y')
    END                                                         AS signup_date
FROM quickbite_raw.raw_customers
-- Exclude rows with structurally invalid email addresses
WHERE email REGEXP '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$';
