# JohnSQL UIUC Marketplace — CS411 Database Project Report

## 1. Application Overview

JohnSQL is a student-to-student marketplace web application built for the University of Illinois at Urbana-Champaign community. It allows UIUC students to post listings to buy or sell items — textbooks, furniture, electronics, and more — filtered by campus and category. Authentication is restricted to `@illinois.edu` email addresses, ensuring a closed, trusted community. The application is backed by a MySQL database hosted on Google Cloud Platform (Cloud SQL), with a Node.js/Express REST API and a React/TypeScript frontend.

---

## 2. CRUD Operations

The application exposes a full set of CRUD operations centered on two core tables: `market_posts` and `market_items`.

**Create** is handled by `POST /api/flea`. Before inserting, the server validates that the title is 1–200 characters, that a meetup location is provided, and that 1–10 items are included with prices in the range $0–$99,999. A new row is inserted into `market_posts`, followed by one row per item in `market_items`.

**Read** is handled by `GET /api/flea` (paginated list with filters), `GET /api/flea/latest` (8 most recent posts for the homepage), and `GET /api/flea/:id` (single post detail). Each detail fetch also increments `view_count`. Joins with the `users` table attach seller name and email to every response.

**Update** is handled by `PUT /api/flea/:id`. The server first verifies that the requester is either the original seller or an admin. The post's metadata fields are updated, and all associated items are atomically replaced (delete old → insert new).

**Delete** is a soft delete: `DELETE /api/flea/:id` sets `deleted_at = NOW()` on `market_posts` rather than removing the row. All read queries include `WHERE deleted_at IS NULL`.

---

## 3. Keyword Search

`GET /api/flea` accepts a `search` query parameter. Internally it appends:

```sql
(mp.title LIKE ? OR mp.content LIKE ?)
```

with `%<keyword>%` bound to both placeholders. The same endpoint supports filters — `category`, `type` (BUY/SELL), `minPrice`, `maxPrice`, `sort`, `slug` — each conditionally appended to the same WHERE clause. When a price filter is active, a derived table is joined:

```sql
LEFT JOIN (
  SELECT post_id, MIN(price) AS min_price
  FROM market_items GROUP BY post_id
) pi ON pi.post_id = mp.id
```

Results are paginated using `LIMIT`/`OFFSET` driven by `page` and `size` query parameters.

---

## 4. Advanced Database Programs

### Transaction 1 — POST /api/flea (Create Listing)
**Isolation level: REPEATABLE READ (explicitly set)**

Both transactions begin with:
```sql
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
```

**Why REPEATABLE READ?** Rows read within the transaction return the same value for its entire duration, even if another session commits changes in between. This matters for the listing cap check (max 50 active listings): without REPEATABLE READ, two simultaneous requests could both pass the count check and both insert, exceeding the cap. REPEATABLE READ prevents this non-repeatable read.

**Advanced Query 1 — Scalar Subquery (seller cap check):**
```sql
SELECT u.user_id, u.is_banned,
       (SELECT COUNT(*) FROM market_posts
        WHERE seller_id = u.user_id AND deleted_at IS NULL) AS active_count
FROM users u
WHERE u.illinois_email = ?
```
A scalar correlated subquery inside SELECT — cannot be replaced by a simple join because it aggregates inside a SELECT alongside non-aggregated user columns. Checks both `is_banned` and `active_count` in one query.

**Advanced Query 2 — JOIN (campus resolution by email domain):**
```sql
SELECT c.id
FROM campuses c
JOIN users u ON c.domain = SUBSTRING_INDEX(u.illinois_email, '@', -1)
WHERE u.illinois_email = ?
LIMIT 1
```
Derives `campus_id` automatically from the seller's email domain. The JOIN matches `campuses.domain` against the `@`-suffix of the email. On any error, `ROLLBACK` ensures either the full listing (post + all items) is saved or nothing is.

---

### Transaction 2 — PUT /api/flea/:id (Update Listing)
**Isolation level: REPEATABLE READ (explicitly set)**

**Advanced Query 1 — LEFT JOIN (ownership check):**
```sql
SELECT u.illinois_email, u.role
FROM market_posts mp
LEFT JOIN users u ON mp.seller_id = u.user_id
WHERE mp.id = ? AND mp.deleted_at IS NULL
```
A single LEFT JOIN retrieves both the post's existence and the seller's identity in one round trip.

**Advanced Query 2 — GROUP BY (snapshot before replacement):**
```sql
SELECT status, COUNT(*) AS cnt, SUM(price) AS total_value
FROM market_items
WHERE post_id = ?
GROUP BY status
```
Before deleting all existing items, the transaction takes a grouped snapshot of what is being replaced. Items are then deleted and re-inserted atomically. Without this transaction, a crash between DELETE and INSERT would leave the listing with no items — a broken state visible to all users.

---

### Stored Procedure: GetSellerStats

Called by `GET /api/users/me/stats`, displayed in the "My Stats" tab of the user profile page.

**Control Structure — seller existence check:**
```sql
DECLARE v_user_exists INT DEFAULT 0;

SELECT COUNT(*) INTO v_user_exists
FROM users WHERE user_id = p_seller_id;

IF v_user_exists = 0 THEN
    -- return empty result sets
ELSE
    -- run full statistics queries
END IF;
```
Before executing expensive joins, the procedure verifies the `user_id` exists. If not, it returns empty result sets rather than running queries that produce no useful output.

**Advanced Query 1 — 3-Table JOIN with GROUP BY aggregation:**
```sql
SELECT
    u.first_name, u.last_name, u.illinois_email,
    COUNT(DISTINCT mp.id)                                 AS total_posts,
    COUNT(mi.id)                                          AS total_items,
    COALESCE(AVG(mi.price), 0)                            AS avg_price,
    COALESCE(SUM(mi.price), 0)                            AS total_value,
    SUM(IF(mi.status = 'SOLD', 1, 0))                     AS sold_count,
    COALESCE(SUM(IF(mi.status = 'SOLD', mi.price, 0)), 0) AS revenue
FROM users u
LEFT JOIN market_posts mp ON u.user_id = mp.seller_id AND mp.deleted_at IS NULL
LEFT JOIN market_items mi ON mp.id = mi.post_id
WHERE u.user_id = p_seller_id
GROUP BY u.user_id, u.first_name, u.last_name, u.illinois_email
```
Joins three tables with GROUP BY + multiple aggregate functions. `COALESCE` handles sellers with no items yet. `IF(mi.status = 'SOLD', ...)` allows conditional aggregation without a subquery.

**Advanced Query 2 — Correlated Subquery with GROUP BY:**
```sql
SELECT mi.status, COUNT(*) AS item_count,
    COALESCE(SUM(mi.price), 0) AS total_price,
    COALESCE(AVG(mi.price), 0) AS avg_price
FROM market_items mi
WHERE mi.post_id IN (
    SELECT id FROM market_posts
    WHERE seller_id = p_seller_id AND deleted_at IS NULL
)
GROUP BY mi.status
ORDER BY FIELD(mi.status, 'AVAILABLE', 'RESERVED', 'SOLD')
```
Correlated subquery scopes items to only the seller's active posts. Groups by status for a per-status breakdown. `ORDER BY FIELD(...)` enforces logical display order.

**API call:**
```js
const [results] = await conn.query('CALL GetSellerStats(?)', [userId]);
const summary         = results[0]?.[0] || null;
const statusBreakdown = results[1] || [];
res.json({ summary, statusBreakdown });
```

---

### Trigger: trg_auto_flag_post

Fires **AFTER INSERT on `post_reports`**.

```sql
CREATE TRIGGER trg_auto_flag_post
AFTER INSERT ON post_reports
FOR EACH ROW
BEGIN
    DECLARE v_count INT;
    SELECT COUNT(*) INTO v_count
    FROM post_reports WHERE post_id = NEW.post_id;

    IF v_count >= 3 THEN
        UPDATE market_posts
        SET flag_count = v_count, is_flagged = 1
        WHERE id = NEW.post_id;
    ELSE
        UPDATE market_posts
        SET flag_count = v_count
        WHERE id = NEW.post_id;
    END IF;
END;
```

Every time `POST /api/flea/:id/report` inserts a report, the trigger fires automatically, counts total reports for that post, and sets `is_flagged = 1` once the count reaches 3. The application code never manually touches `flag_count` or `is_flagged` — the trigger handles both atomically in the same database transaction as the insert.

**Why a trigger?** Using application-level logic would require every code path that inserts a report to remember to call the update. With a trigger, enforcement lives in the database and cannot be bypassed — even future batch tools or direct SQL inserts will correctly maintain the flag state.

---

## 5. Schema Constraints

| Constraint | Location | Purpose |
|---|---|---|
| PRIMARY KEY | All tables | Unique row identity |
| FK `seller_id → users(user_id)` ON DELETE SET NULL | `market_posts` | Posts survive user deletion |
| FK `post_id → market_posts(id)` ON DELETE CASCADE | `market_items` | Items auto-deleted with post |
| UNIQUE `illinois_email` | `users` | One account per email |
| UNIQUE `(post_id, buyer_id)` | `chat_rooms` | One chat room per buyer per listing |
| UNIQUE `(post_id, reporter_email)` | `post_reports` | One report per user per post |
| ENUM `('BUY','SELL')` | `market_posts.trade_type` | Valid trade types only |
| ENUM `('AVAILABLE','RESERVED','SOLD')` | `market_items.status` | Valid status values only |
| NOT NULL | `title`, `name`, `post_id`, etc. | Prevent incomplete records |

---

## 6. GCP Hosting

The database runs on **Cloud SQL (MySQL 8.0)** — managed backups, automatic failover, private VPC. User-uploaded images are stored in a **Google Cloud Storage** bucket; image URLs are stored in `market_items.image_urls` (a JSON column) as public GCS paths. When a listing is updated or deleted, the backend deletes orphaned GCS objects.

---

## 7. Creative Component

- **Real-time WebSocket chat**: buyers and sellers can negotiate directly on a listing
- **OTP email authentication**: 6-digit code sent to `@illinois.edu` address; login only after verification against `otp_tokens` table (TTL-enforced expiry)
- **GCS image upload**: up to 10 images per listing, stored persistently in GCS
- **Admin moderation system**: `campus_admin`/`super_admin` roles can view trigger-flagged posts, ban accounts, manage listings; all actions logged in `admin_logs`

---

## 8. Technical Challenges

**Challenge 1 — Race condition in listing cap check.**
Two simultaneous POST requests from the same seller could both read `active_count = 49`, both pass validation, and both insert — exceeding the cap of 50. Fix: explicitly set `REPEATABLE READ` before each transaction, and hold the same `conn` object throughout the entire transaction rather than using the pool shorthand.

**Challenge 2 — Trigger deployment in Node.js migration.**
MySQL does not allow a trigger body containing semicolons when submitted via the standard prepared-statement path. The driver treated the first `;` inside `BEGIN...END` as the end of the statement. Fix: use `conn.query()` (not `conn.execute()`) for all DDL, and omit the trailing semicolon after `END` in the JavaScript string.

**Challenge 3 — Stored procedure returning multiple result sets.**
The `mysql2` driver returns `CALL` results as a nested array: `results[0]` = first result set, `results[1]` = second, `results[2]` = the OK packet. Early versions accidentally forwarded the raw array to the frontend, crashing the React component. Fix: destructure `results[0]?.[0]` for the summary row and `results[1]` for the status breakdown, return as a clean named object.

**Challenge 4 — GCS image cleanup on listing update.**
When a seller removes images in an edit, old GCS objects had to be deleted to prevent accumulation. Challenge: identifying which URLs were dropped vs. retained. Fix: collect all existing `image_urls` JSON values from the DB within the transaction, flatten into a URL set, subtract the set of URLs in the incoming request body, and issue GCS delete calls for the difference — but only after the DB transaction committed successfully.

---

## 9. Changes from Original Proposal

The overall direction of the project — a campus-exclusive student marketplace for UIUC — remained consistent with the Stage 1 proposal. The core value proposition (verified Illinois email login, buy/sell listings, in-app chat) was fully delivered. However, several specific features evolved during implementation.

**Features completed as proposed:**
- Verified @illinois.edu-only authentication
- Buy/sell listing creation with category and condition filters
- Keyword search and filtered browsing
- In-app buyer–seller chat
- Campus-scoped marketplace

**Features not completed due to time constraints:**
- **Admin login portal**: A dedicated admin login flow was not implemented. Admin access is currently granted by manually updating a user's `role` column in the database to `campus_admin` or `super_admin`. The admin dashboard UI exists and is functional once role is set, but a self-service admin login page was not completed.
- **Information collection and statistics dashboard**: A platform-wide analytics page (category engagement, top sellers leaderboard, market trend charts) was planned as a public-facing feature. This was not completed. Individual seller statistics are available on the user's own profile page via the `GetSellerStats` stored procedure, but aggregated market-wide statistics are not exposed.
- **Bookmarks**: Users bookmarking listings for later was part of the original proposal. It was cut during implementation as priority shifted to the real-time chat and admin moderation features.

---

## 10. Usefulness: What the Application Achieved and Did Not Achieve

**Achieved:**
JohnSQL successfully creates a closed, trusted marketplace for UIUC students. The Illinois email OTP verification ensures only university-affiliated users can access the platform, which directly addresses the safety concern that motivated the project. Full CRUD on listings, multi-item posts (e.g., moving sales), rich-text descriptions, image uploads, and real-time WebSocket chat make the application genuinely usable for peer-to-peer trading. The admin moderation system with trigger-automated flagging and audit logging makes the platform maintainable at scale.

**Did Not Achieve:**
The market-trend analytics and featured-sellers leaderboard features, which would have differentiated JohnSQL from generic marketplaces, were not completed. Without these, the platform's data advantage over alternatives like GroupMe posts or Facebook Marketplace groups is limited. The missing bookmark feature also reduces engagement for habitual browsers who want to track specific listings over time.

---

## 11. Schema and Data Source Changes

No external data sources were used in the final application. All data is user-generated through the application interface. The Stage 3 submission used a synthetic dataset generated with the Faker library and a Kaggle listing dataset for seeding — this was only for testing and was not carried into production.

The schema changed significantly from the Stage 3 design (see Section 12 for details). The application's live database on GCP Cloud SQL (MySQL 8.0) contains 10 tables, compared to 7 in the Stage 3 DDL.

---

## 12. ERD and Schema Changes

### Summary of Changes

| Stage 3 Design (7 tables) | Final Implementation (10 tables) | Change |
|---|---|---|
| `users` | `users` | Modified: removed `rating`, `account_status`; added `role`, `is_banned` |
| `auth_sessions` | `otp_tokens` | Replaced: SSO session tokens → time-limited 6-digit OTP codes |
| `categories` | *(removed)* | Merged into `market_posts.category` as a VARCHAR ENUM |
| `listings` | `market_posts` + `market_items` | Split into two tables |
| `conversations` | `chat_rooms` | Renamed; added `seller_id` column directly |
| `messages` | `chat_messages` | Renamed |
| `bookmarks` | *(removed)* | Cut due to time constraints |
| *(new)* | `campuses` | Added for multi-campus scalability |
| *(new)* | `admin_logs` | Added for admin action audit trail |
| *(new)* | `post_reports` | Added for user reporting and trigger integration |
| *(new)* | `popups` | Added for admin-managed announcement banners |

### Key Design Decisions and Reasons

**`listings` → `market_posts` + `market_items`:** The original design assumed one listing = one item and one price. In practice, students frequently sell multiple items together (e.g., moving sales with furniture, textbooks, and appliances). Splitting into a parent `market_posts` and a child `market_items` (one-to-many) made this natural to express. Each item has its own price, condition, status, and image set.

**`categories` table → ENUM column:** A separate `categories` table is appropriate when categories need to be user-defined or frequently updated. For a campus marketplace with a fixed set of categories (ELECTRONICS, TEXTBOOKS, FURNITURE, CLOTHING, APPLIANCES, OTHER), a VARCHAR column with application-level validation is simpler and avoids an extra JOIN on every listing read.

**`auth_sessions` → `otp_tokens`:** The original design assumed SSO integration with the university's identity provider. When this proved infeasible within the project timeline, we designed an OTP-over-email flow instead. Users enter their @illinois.edu address, receive a 6-digit code valid for 10 minutes, and exchange it for a JWT. This is stored in `otp_tokens` and deleted upon verification.

**Removing `rating` from `users`:** The rating system (buyers and sellers rating each other after a trade) would require a separate transaction flow and moderation logic. It was deprioritized in favor of the reporting/flagging system, which provides a simpler but functional trust signal.

**Adding `post_reports` + trigger:** The flagging system was not in the original proposal but emerged as a necessary moderation tool. Rather than building an application-layer counter, we implemented it as a database trigger (`trg_auto_flag_post`) that fires on every insert to `post_reports`, keeping `flag_count` and `is_flagged` in sync atomically.

**What design would be more suitable:** The final design is more appropriate than the Stage 3 design for the actual use case. The one-to-many post/item model is more expressive, and co-locating `seller_id` in `chat_rooms` avoids a three-table join every time a chat list is loaded. If we were to redesign, we would add back a proper `bookmarks` table and a `ratings` table with foreign keys to both users and market_posts.

---

## 13. Features Added and Removed

**Added (not in original proposal):**
- Multi-item listings (one post, multiple items each with price/condition/images)
- Real-time WebSocket chat (the original proposal described HTTP-based messaging)
- GCS image uploads with automatic cleanup on listing edit/delete
- Admin moderation dashboard with role-based access control
- Trigger-automated post flagging (`trg_auto_flag_post`)
- Seller statistics page powered by `GetSellerStats` stored procedure
- Campus-scoped browsing (groundwork for multi-campus expansion)
- Announcement popup management (admin-controlled banners)

**Removed from original proposal:**
- Bookmarks
- Market-wide analytics / category engagement dashboard
- Featured sellers leaderboard
- User rating system
- Admin self-service login portal

---

## 14. How Advanced Database Features Complement the Application

**Transaction:** The listing creation and update flows are the most critical write operations in the application. Wrapping them in REPEATABLE READ transactions ensures that the seller cap check (max 50 active listings) cannot be bypassed by concurrent requests, and that a crash between deleting old items and inserting new ones never leaves a listing in a broken, item-less state. Without the transaction, these are genuine failure modes in a multi-user environment.

**Stored Procedure (`GetSellerStats`):** The My Stats tab on the user profile page gives sellers actionable insight — how many items they have sold, their total revenue, and a breakdown of listing status. Computing this in the application layer would require multiple round trips and manual aggregation in JavaScript. The stored procedure performs all three joins and aggregations in a single database call, returning two structured result sets that map directly onto the frontend dashboard components.

**Trigger (`trg_auto_flag_post`):** Community reporting is only useful if acted upon consistently. The trigger guarantees that every report insertion — whether from the web app, a future mobile client, or a direct SQL insert by an admin — correctly updates `flag_count` and sets `is_flagged` once the threshold of 3 reports is reached. This enforcement lives in the database layer, not the application layer, so it cannot be accidentally omitted in future code paths.

**Constraints:** The UNIQUE constraint on `(post_id, reporter_email)` in `post_reports` prevents a user from inflating a post's report count by submitting multiple reports. The UNIQUE constraint on `(post_id, buyer_id)` in `chat_rooms` prevents duplicate chat rooms between the same buyer and seller for the same listing. These constraints provide correctness guarantees that would otherwise require separate application-level duplicate checks on every write.

---

## 15. Technical Challenges by Team Member



---

## 16. Other Changes from Original Proposal

The original proposal described pricing insights based on historical data to help users make informed buying and selling decisions. This was interpreted as market-wide price analytics (average price by category, price trends over time). This feature was not implemented. The closest realized feature is the per-seller `GetSellerStats` procedure, which shows average and total value of a single seller's listings rather than market-wide benchmarks.

The proposal also assumed university SSO integration for authentication. This was replaced by OTP-over-email because SSO integration requires institutional approval and API keys that were not obtainable within the project timeline. OTP over Illinois email achieves the same goal of restricting access to university-affiliated users.

---

## 17. Future Work

- **Admin login portal**: Implement a self-service admin login flow so that campus administrators can be onboarded without direct database access.
- **Bookmarks / saved listings**: Re-add the `bookmarks` table with a user-facing saved-listings page.
- **Market analytics dashboard**: Implement the category engagement and featured-sellers queries from Stage 3 as a public-facing market trends page.
- **User ratings**: Add post-transaction rating flow with a `ratings` table, linking buyer and seller ratings to completed sales (items with status `SOLD`).
- **Multi-campus expansion**: The `campuses` table and campus filter are already in place. Adding new campuses requires only inserting a row into `campuses` and configuring the email domain — no schema changes needed.
- **Push notifications**: Replace polling-based unread count with WebSocket push so buyers and sellers receive instant alerts without a page refresh.
- **Price suggestion**: Use aggregated `market_items` price data by category and condition to suggest a price range when a seller creates a new listing.

---

## 18. Division of Labor and Teamwork

| Team Member | Primary Responsibilities |
|---|---|
| Rishi Sandrana | |
| Kevin Kim | |
| Aditya Mandal |  |
| Tushar Jain | |



---

*Backend: Node.js/Express · Database: MySQL 8.0 on GCP Cloud SQL · Storage: Google Cloud Storage · Frontend: React/TypeScript · Auth: OTP via Illinois email*
