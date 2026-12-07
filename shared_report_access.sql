-- ============================================================
-- shared_report_access.sql
-- Makes shared report links work for logged-out visitors, and stops
-- exposing every share's password to the public.
--
-- Before: /report/:token read shared_reports through the anon policy
-- shared_reports_public_read (USING true), so anyone with the public
-- anon key could list every token and plaintext password. After the
-- password check the page read exam_attempts / exam_question_snapshots
-- directly, which anon has no access to, so the report never opened
-- for a logged-out visitor.
--
-- After: two SECURITY DEFINER RPCs, callable by anon and authenticated:
--   shared_report_exists(p_token)          → boolean (link valid?)
--   get_shared_report(p_token, p_password) → report JSON, or NULL if the
--                                            link or password is wrong
-- The password is checked on the server. Only FINISHED attempts are
-- served, so a share of an in-progress attempt can't leak the answer key.
-- shared_reports_public_read is dropped; owners, teachers and admins
-- keep their existing policies (they re-display the link and password).
--
-- Safe to re-run. Rollback:
--   CREATE POLICY "shared_reports_public_read" ON shared_reports
--     FOR SELECT TO anon USING (true);
-- ============================================================

-- A share that can be opened: token matches, not expired, attempt finished.
CREATE OR REPLACE FUNCTION shared_report_exists(p_token TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM shared_reports r
    JOIN exam_attempts a ON a.id = r.attempt_id
    WHERE r.token = p_token
      AND (r.expires_at IS NULL OR r.expires_at > now())
      AND a.status <> 'in_progress'
  );
$$;

CREATE OR REPLACE FUNCTION get_shared_report(p_token TEXT, p_password TEXT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_attempt UUID;
BEGIN
  SELECT r.attempt_id INTO v_attempt
  FROM shared_reports r
  JOIN exam_attempts a ON a.id = r.attempt_id
  WHERE r.token = p_token
    AND r.password_plain = p_password
    AND (r.expires_at IS NULL OR r.expires_at > now())
    AND a.status <> 'in_progress';

  IF v_attempt IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN (
    SELECT jsonb_build_object(
      'attempt', jsonb_build_object(
        'started_at',      a.started_at,
        'time_taken_secs', a.time_taken_secs,
        'total_questions', a.total_questions,
        'correct_answers', a.correct_answers,
        'score_percent',   a.score_percent),
      'questions', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                 'id',             s.id,
                 'question_order', s.question_order,
                 'question_text',  s.question_text,
                 'options',        s.options,
                 'selected_label', s.selected_label,
                 'is_correct',     s.is_correct)
               ORDER BY s.question_order)
        FROM exam_question_snapshots s
        WHERE s.attempt_id = a.id), '[]'::jsonb))
    FROM exam_attempts a
    WHERE a.id = v_attempt
  );
END;
$$;

REVOKE ALL ON FUNCTION shared_report_exists(TEXT)       FROM PUBLIC;
REVOKE ALL ON FUNCTION get_shared_report(TEXT, TEXT)    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION shared_report_exists(TEXT)    TO anon, authenticated;
GRANT EXECUTE ON FUNCTION get_shared_report(TEXT, TEXT) TO anon, authenticated;

-- No more public reads of the table (tokens and passwords).
DROP POLICY IF EXISTS "shared_reports_public_read" ON shared_reports;

-- Verify
SELECT policyname, roles, cmd FROM pg_policies WHERE tablename = 'shared_reports' ORDER BY policyname;
