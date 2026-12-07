-- ============================================================
-- expire_stale_attempts.sql
-- Closes out abandoned exam attempts and time-limits question access.
--
-- Problem: attempts left 'in_progress' (browser closed, page reloaded)
-- stayed in_progress forever. Under questions_read_student, any student
-- with an in_progress attempt can read the whole question bank
-- (option_a = correct answer), so an abandoned attempt granted that
-- access permanently.
--
-- Fix:
--   1. has_active_exam() — true only while the student's in_progress
--      attempt is inside its time window (total_minutes + 5 min grace).
--   2. questions_read_student now uses has_active_exam().
--   3. expire_stale_attempts() — grades and marks past-deadline
--      in_progress attempts as 'timed_out'. Called by the app (exam
--      landing + dashboards), so no pg_cron is needed.
--   4. Runs the cleanup once for the existing backlog.
--
-- Requires fix_exam_start.sql. Safe to re-run.
-- ============================================================

-- Grace period on top of the exam duration, so a student whose client
-- auto-submits right at 00:00 is never expired underneath them.
CREATE OR REPLACE FUNCTION exam_window()
RETURNS INTERVAL
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT make_interval(mins => COALESCE((SELECT total_minutes FROM exam_settings LIMIT 1), 100))
         + INTERVAL '5 minutes';
$$;

-- 1. Does the current student have an in_progress attempt still in its window?
CREATE OR REPLACE FUNCTION has_active_exam()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT EXISTS (
    SELECT 1 FROM exam_attempts ea
    WHERE ea.student_id = get_my_student_id()
      AND ea.status = 'in_progress'
      AND ea.started_at > now() - exam_window()
  );
$$;

-- 2. Students read questions only during a live (in-window) attempt.
DROP POLICY IF EXISTS "questions_read_student" ON questions;

CREATE POLICY "questions_read_student"
  ON questions FOR SELECT
  TO authenticated
  USING (
    is_active = true
    AND (SELECT get_my_role()) = 'student'
    AND (SELECT has_active_exam())   -- evaluated once per query, not per row
  );

-- 3. Grade + close past-deadline attempts. Returns how many were closed.
--    Scoring matches the app (calculateScore): correct / snapshot count,
--    unanswered = wrong, rounded to 2 decimals.
CREATE OR REPLACE FUNCTION expire_stale_attempts()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  closed INTEGER;
  dur    INTEGER := COALESCE((SELECT total_minutes FROM exam_settings LIMIT 1), 100);
BEGIN
  WITH stale AS (
    SELECT id, started_at
    FROM exam_attempts
    WHERE status = 'in_progress'
      AND started_at <= now() - exam_window()
    FOR UPDATE SKIP LOCKED
  ),
  graded AS (
    UPDATE exam_question_snapshots s
    SET is_correct = COALESCE((
          SELECT (o->>'is_correct')::boolean
          FROM jsonb_array_elements(s.options) o
          WHERE o->>'label' = s.selected_label
          LIMIT 1
        ), false)
    FROM stale
    WHERE s.attempt_id = stale.id
    RETURNING s.attempt_id, s.is_correct
  ),
  scores AS (
    SELECT attempt_id,
           COUNT(*) FILTER (WHERE is_correct) AS correct,
           COUNT(*)                           AS total
    FROM graded
    GROUP BY attempt_id
  ),
  closed_rows AS (
    UPDATE exam_attempts a
    SET status          = 'timed_out',
        submitted_at    = stale.started_at + make_interval(mins => dur),
        time_taken_secs = dur * 60,
        correct_answers = COALESCE(sc.correct, 0),
        score_percent   = CASE WHEN COALESCE(sc.total, 0) > 0
                               THEN ROUND(sc.correct * 100.0 / sc.total, 2)
                               ELSE 0 END
    FROM stale
    LEFT JOIN scores sc ON sc.attempt_id = stale.id
    WHERE a.id = stale.id
    RETURNING a.id
  )
  SELECT COUNT(*) INTO closed FROM closed_rows;

  RETURN closed;
END;
$$;

REVOKE ALL ON FUNCTION exam_window()           FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION has_active_exam()       FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION expire_stale_attempts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION exam_window()           TO authenticated;
GRANT EXECUTE ON FUNCTION has_active_exam()       TO authenticated;
GRANT EXECUTE ON FUNCTION expire_stale_attempts() TO authenticated;

-- 4. Clear the existing backlog now.
SELECT expire_stale_attempts() AS attempts_closed;
