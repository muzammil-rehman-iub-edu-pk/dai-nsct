-- ============================================================
-- submit_exam.sql
-- One-call, server-graded exam submission.
--
-- Problem: ExamRoom submitted with 101 separate requests (one UPDATE per
-- snapshot + one for the attempt) and graded in the browser. Submitting
-- took up to ~26 s, and any failed request left the page stuck on
-- "Submitting…" with a half-saved attempt.
--
-- submit_exam(p_attempt_id, p_answers, p_timed_out):
--   * p_answers: JSON object { "<snapshot id>": "<label>" | null, ... }
--   * Only the calling student's own in_progress attempt can be submitted.
--   * Labels not present in that snapshot's options are ignored (null).
--   * Grades on the server from the snapshot options; unanswered = wrong.
--   * Past the exam duration → status 'timed_out' regardless of p_timed_out;
--     past exam_window() (duration + 5 min grace) → rejected.
--   * Idempotent: re-submitting an already-finished attempt returns its
--     stored result (safe to retry after a network error).
--   * Returns { status, total, correct, percent, time_taken_secs }.
--
-- Requires expire_stale_attempts.sql (exam_window()). Safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION submit_exam(
  p_attempt_id UUID,
  p_answers    JSONB,
  p_timed_out  BOOLEAN DEFAULT false
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  att      exam_attempts%ROWTYPE;
  dur      INTEGER := COALESCE((SELECT total_minutes FROM exam_settings LIMIT 1), 100);
  elapsed  INTEGER;
  v_status TEXT;
  v_total  INTEGER;
  v_right  INTEGER;
  v_pct    NUMERIC(5,2);
BEGIN
  IF p_answers IS NULL OR jsonb_typeof(p_answers) <> 'object' THEN
    p_answers := '{}'::jsonb;
  END IF;

  SELECT * INTO att FROM exam_attempts
  WHERE id = p_attempt_id AND student_id = get_my_student_id()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Exam attempt not found' USING ERRCODE = 'P0002';
  END IF;

  -- Already finished (double click, retry after a dropped response,
  -- or expired by expire_stale_attempts): return the stored result.
  IF att.status <> 'in_progress' THEN
    RETURN jsonb_build_object(
      'status', att.status,
      'total', att.total_questions,
      'correct', att.correct_answers,
      'percent', att.score_percent,
      'time_taken_secs', att.time_taken_secs,
      'already_submitted', true
    );
  END IF;

  IF now() > att.started_at + exam_window() THEN
    RAISE EXCEPTION 'The time window for this exam has closed' USING ERRCODE = 'P0001';
  END IF;

  elapsed  := LEAST(EXTRACT(EPOCH FROM now() - att.started_at)::INTEGER, dur * 60);
  v_status := CASE
                WHEN p_timed_out OR now() > att.started_at + make_interval(mins => dur)
                THEN 'timed_out' ELSE 'completed'
              END;

  -- Save + grade every snapshot of this attempt in one statement.
  UPDATE exam_question_snapshots s
  SET selected_label = a.label,
      is_correct     = COALESCE(a.correct, false)
  FROM (
    SELECT s2.id,
           o.label,
           (o.opt->>'is_correct')::boolean AS correct
    FROM exam_question_snapshots s2
    LEFT JOIN LATERAL (
      SELECT o2->>'label' AS label, o2 AS opt
      FROM jsonb_array_elements(s2.options) o2
      WHERE o2->>'label' = p_answers->>(s2.id::text)
      LIMIT 1
    ) o ON true
    WHERE s2.attempt_id = att.id
  ) a
  WHERE s.id = a.id;

  SELECT COUNT(*), COUNT(*) FILTER (WHERE is_correct)
    INTO v_total, v_right
  FROM exam_question_snapshots
  WHERE attempt_id = att.id;

  v_pct := CASE WHEN v_total > 0 THEN ROUND(v_right * 100.0 / v_total, 2) ELSE 0 END;

  UPDATE exam_attempts
  SET status          = v_status,
      submitted_at    = now(),
      time_taken_secs = elapsed,
      correct_answers = v_right,
      score_percent   = v_pct
  WHERE id = att.id;

  RETURN jsonb_build_object(
    'status', v_status,
    'total', v_total,
    'correct', v_right,
    'percent', v_pct,
    'time_taken_secs', elapsed,
    'already_submitted', false
  );
END;
$$;

REVOKE ALL ON FUNCTION submit_exam(UUID, JSONB, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION submit_exam(UUID, JSONB, BOOLEAN) TO authenticated;
