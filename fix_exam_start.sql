-- ============================================================
-- fix_exam_start.sql
-- Makes exam start compatible with the restricted student
-- question policy (recommendations.sql REC 7).
--
-- Problem: ExamLanding read the questions table BEFORE creating
-- the attempt. Under REC 7 a student can only read questions while
-- they have an in_progress attempt, so the landing page saw
-- 0 questions and exam start failed with "No questions in the
-- data bank". The app now creates the attempt first; this file
-- adds a count-only function for the landing page and pins the
-- REC 7 policy so the live DB is in a known state.
--
-- Safe to re-run.
-- ============================================================

-- 1. Per-subject active question counts (no question content exposed).
--    SECURITY DEFINER so students can see counts without SELECT on questions.
CREATE OR REPLACE FUNCTION get_active_question_counts()
RETURNS TABLE (subject_id UUID, question_count BIGINT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT q.subject_id, COUNT(*)::BIGINT
  FROM questions q
  JOIN subjects s ON s.id = q.subject_id
  WHERE q.is_active = true AND s.is_active = true
  GROUP BY q.subject_id;
$$;

REVOKE ALL ON FUNCTION get_active_question_counts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION get_active_question_counts() TO authenticated;

-- 2. Students may read active questions only while they have an
--    in_progress attempt (same as recommendations.sql REC 7).
DROP POLICY IF EXISTS "questions_read_student" ON questions;

CREATE POLICY "questions_read_student"
  ON questions FOR SELECT
  TO authenticated
  USING (
    is_active = true
    AND get_my_role() = 'student'
    AND EXISTS (
      SELECT 1
      FROM exam_attempts ea
      WHERE ea.student_id = get_my_student_id()
        AND ea.status = 'in_progress'
    )
  );

-- Verify
SELECT policyname, cmd, qual FROM pg_policies
WHERE tablename = 'questions' AND policyname = 'questions_read_student';
SELECT * FROM get_active_question_counts();
