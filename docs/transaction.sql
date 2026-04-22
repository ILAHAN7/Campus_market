-- ============================================================
-- Transactions in JohnSQL Marketplace
-- ============================================================
-- Two transactions are used in the application:
--
--   1. Create Listing  — POST /api/flea
--   2. Update Listing  — PUT /api/flea/:id
--
-- Both explicitly set REPEATABLE READ isolation level before
-- BEGIN, ensuring consistent reads within the transaction.
-- ============================================================

-- ────────────────────────────────────────────────────────────
-- Transaction 1: Create a new listing (POST /api/flea)
-- Isolation level: REPEATABLE READ (explicitly set)
-- Advanced concepts covered: Subquery, Join
-- ────────────────────────────────────────────────────────────
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
BEGIN;

-- Advanced query 1 (Subquery): enforce per-seller active listing cap.
-- Scalar correlated subquery counts active posts — cannot be replaced by a join
-- because it aggregates inside a SELECT alongside other user columns.
SELECT u.user_id, u.is_banned,
       (SELECT COUNT(*) FROM market_posts
        WHERE seller_id = u.user_id AND deleted_at IS NULL) AS active_count
FROM users u
WHERE u.illinois_email = :seller_email;

-- Advanced query 2 (Join): resolve campus_id by joining campuses on seller email domain.
SELECT c.id
FROM campuses c
JOIN users u ON c.domain = SUBSTRING_INDEX(u.illinois_email, '@', -1)
WHERE u.illinois_email = :seller_email
LIMIT 1;

-- Insert the new post
INSERT INTO market_posts
    (title, content, contact_place, trade_type, category, campus_id, seller_id)
VALUES
    (:title, :content, :contact_place, :trade_type, :category, :campus_id, :seller_id);

-- Insert related items (one per item in the listing)
INSERT INTO market_items
    (post_id, name, price, description, product_link, `condition`, image_urls)
VALUES
    (:post_id, :name, :price, :description, :product_link, :condition, :image_urls);

COMMIT;
-- On any error: ROLLBACK
-- Result: atomically creates post + all items, or nothing is saved.


-- ────────────────────────────────────────────────────────────
-- Transaction 2: Update an existing listing (PUT /api/flea/:id)
-- Isolation level: REPEATABLE READ (explicitly set)
-- Advanced concepts covered: Join, GROUP BY
-- ────────────────────────────────────────────────────────────
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
BEGIN;

-- Advanced query 1 (Join): ownership check — fetch post and seller in one query.
SELECT mp.*, u.illinois_email AS seller_email, u.role
FROM market_posts mp
LEFT JOIN users u ON mp.seller_id = u.user_id
WHERE mp.id = :post_id AND mp.deleted_at IS NULL;

-- Requester role lookup
SELECT role FROM users WHERE illinois_email = :requester_email;

-- Update post fields
UPDATE market_posts
SET title         = :title,
    content       = :content,
    contact_place = :contact_place,
    trade_type    = :trade_type,
    category      = :category,
    updated_at    = NOW()
WHERE id = :post_id;

-- Advanced query 2 (GROUP BY): snapshot of existing item status counts before deletion.
SELECT status, COUNT(*) AS cnt, SUM(price) AS total_value
FROM market_items
WHERE post_id = :post_id
GROUP BY status;

-- Fetch image URLs for GCS cleanup
SELECT image_urls FROM market_items WHERE post_id = :post_id;

-- Replace all items atomically
DELETE FROM market_items WHERE post_id = :post_id;

INSERT INTO market_items
    (post_id, name, price, description, product_link, `condition`, image_urls)
VALUES
    (:post_id, :name, :price, :description, :product_link, :condition, :image_urls);

COMMIT;
-- On any error: ROLLBACK
-- Result: atomically replaces all items, or the listing stays unchanged.
