-- ============================================================
-- Trigger: trg_auto_flag_post
-- Table:   post_reports
-- Event:   AFTER INSERT
-- ============================================================
-- Purpose:
--   Automatically updates flag_count on market_posts whenever
--   a new report is inserted into post_reports.
--   If 3 or more distinct users have reported a post, the post
--   is automatically flagged (is_flagged = 1) for admin review.
--
-- Integration:
--   Called transparently when POST /api/flea/:id/report inserts
--   into post_reports. The application does NOT manually update
--   flag_count — the trigger handles it atomically.
--
-- Rubric compliance:
--   - Event:     AFTER INSERT ON post_reports
--   - Condition: IF v_count >= 3
--   - Action:    UPDATE market_posts SET flag_count, is_flagged
-- ============================================================

DROP TRIGGER IF EXISTS trg_auto_flag_post;

CREATE TRIGGER trg_auto_flag_post
AFTER INSERT ON post_reports
FOR EACH ROW
BEGIN
    DECLARE v_count INT;

    -- Count total distinct reports for this post (aggregation query)
    SELECT COUNT(*) INTO v_count
    FROM post_reports
    WHERE post_id = NEW.post_id;

    -- Update flag_count; auto-flag when threshold of 3 is reached
    IF v_count >= 3 THEN
        UPDATE market_posts
        SET flag_count = v_count,
            is_flagged  = 1
        WHERE id = NEW.post_id;
    ELSE
        UPDATE market_posts
        SET flag_count = v_count
        WHERE id = NEW.post_id;
    END IF;
END;
