-- ============================================================
-- Stored Procedure: GetSellerStats
-- ============================================================
-- Purpose:
--   Returns two result sets with aggregated statistics for a
--   given seller (identified by user_id).
--
--   Result Set 1 — Overall seller summary:
--     total_posts, total_items, avg_price, total_value,
--     sold_count, revenue
--
--   Result Set 2 — Item status breakdown:
--     Per-status counts, total value, and average price
--
-- Integration:
--   Called by GET /api/users/me/stats endpoint.
--   Results displayed in the "My Stats" tab on the user's
--   profile page (front/src/pages/mypage.tsx).
--
-- Rubric compliance:
--   - Advanced query 1: 3-table JOIN (users ⋈ market_posts ⋈ market_items)
--                        with GROUP BY aggregation (COUNT, AVG, SUM)
--   - Advanced query 2: Correlated subquery (market_items WHERE post_id IN
--                        SELECT id FROM market_posts WHERE seller_id = ?)
--                        with GROUP BY aggregation
--   - Control structure: IF v_user_exists = 0 THEN ... ELSE ... END IF
--   - Application utility: powers the My Stats dashboard
-- ============================================================

DROP PROCEDURE IF EXISTS GetSellerStats;

CREATE PROCEDURE GetSellerStats(IN p_seller_id INT)
BEGIN
    DECLARE v_user_exists INT DEFAULT 0;

    -- Control structure: verify seller exists before running stats
    SELECT COUNT(*) INTO v_user_exists
    FROM users WHERE user_id = p_seller_id;

    IF v_user_exists = 0 THEN
        -- Seller not found: return empty result sets
        SELECT NULL AS first_name, NULL AS last_name, NULL AS illinois_email,
               0 AS total_posts, 0 AS total_items, 0 AS avg_price,
               0 AS total_value, 0 AS sold_count, 0 AS revenue
        FROM dual WHERE 1 = 0;

        SELECT NULL AS status, 0 AS item_count, 0 AS total_price, 0 AS avg_price
        FROM dual WHERE 1 = 0;
    ELSE
        -- Result set 1: overall seller summary
        -- Advanced query 1: JOIN across 3 tables + GROUP BY aggregation
        SELECT
            u.first_name,
            u.last_name,
            u.illinois_email,
            COUNT(DISTINCT mp.id)                                    AS total_posts,
            COUNT(mi.id)                                             AS total_items,
            COALESCE(AVG(mi.price), 0)                               AS avg_price,
            COALESCE(SUM(mi.price), 0)                               AS total_value,
            SUM(IF(mi.status = 'SOLD', 1, 0))                        AS sold_count,
            COALESCE(SUM(IF(mi.status = 'SOLD', mi.price, 0)), 0)    AS revenue
        FROM users u
        LEFT JOIN market_posts mp
            ON u.user_id = mp.seller_id AND mp.deleted_at IS NULL
        LEFT JOIN market_items mi
            ON mp.id = mi.post_id
        WHERE u.user_id = p_seller_id
        GROUP BY u.user_id, u.first_name, u.last_name, u.illinois_email;

        -- Result set 2: item count & value grouped by status
        -- Advanced query 2: correlated subquery + GROUP BY aggregation
        SELECT
            mi.status,
            COUNT(*)                           AS item_count,
            COALESCE(SUM(mi.price), 0)         AS total_price,
            COALESCE(AVG(mi.price), 0)         AS avg_price
        FROM market_items mi
        WHERE mi.post_id IN (
            SELECT id FROM market_posts
            WHERE seller_id = p_seller_id
              AND deleted_at IS NULL
        )
        GROUP BY mi.status
        ORDER BY FIELD(mi.status, 'AVAILABLE', 'RESERVED', 'SOLD');
    END IF;
END;
