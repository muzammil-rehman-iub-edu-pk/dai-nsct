-- ============================================================
-- lock_student_exam_access.sql  (step 2 of the student lockdown)
-- Removes students' direct write access to exam data.
--
-- Before: students had ALL on their own exam_attempts and
-- exam_question_snapshots, and SELECT on active questions during an
-- exam. A student could, via the REST API with their own JWT:
--   * set their own score_percent / correct_answers / status
--   * insert an exam whose options all have is_correct = true
--   * move started_at to get more time
--   * read is_correct for every option during the exam
--   * read the whole question bank (option_a = answer) during an exam
--
-- After: students only READ their own attempts, and only READ snapshots
-- of their FINISHED attempts (review). Everything else goes through the
-- SECURITY DEFINER RPCs: start_exam, get_exam_questions, save_answers,
-- submit_exam, expire_stale_attempts. Students get no access to questions.
--
-- Apply ONLY AFTER the app version using those RPCs is deployed
-- (requires exam_rpcs.sql and submit_exam.sql). Safe to re-run.
--
-- Rollback (restores the previous student access):
--   CREATE POLICY "student_own_attempts" ON exam_attempts FOR ALL
--     USING (student_id = get_my_student_id());
--   CREATE POLICY "student_own_snapshots" ON exam_question_snapshots FOR ALL
--     USING (attempt_id IN (SELECT id FROM exam_attempts WHERE student_id = get_my_student_id()));
--   (and re-run expire_stale_attempts.sql for questions_read_student)
-- ============================================================

-- exam_attempts: read-only for the owning student.
DROP POLICY IF EXISTS "student_own_attempts"      ON exam_attempts;
DROP POLICY IF EXISTS "student_read_own_attempts" ON exam_attempts;
CREATE POLICY "student_read_own_attempts"
  ON exam_attempts FOR SELECT
  TO authenticated
  USING (student_id = (SELECT get_my_student_id()));

-- exam_question_snapshots: read-only, finished attempts only (no answer
-- key while the exam is running; the room uses get_exam_questions).
DROP POLICY IF EXISTS "student_own_snapshots"          ON exam_question_snapshots;
DROP POLICY IF EXISTS "snapshots_read_own"             ON exam_question_snapshots;
DROP POLICY IF EXISTS "student_read_finished_snapshots" ON exam_question_snapshots;
CREATE POLICY "student_read_finished_snapshots"
  ON exam_question_snapshots FOR SELECT
  TO authenticated
  USING (
    attempt_id IN (
      SELECT id FROM exam_attempts
      WHERE student_id = (SELECT get_my_student_id())
        AND status <> 'in_progress'
    )
  );

-- questions: students never read the bank directly any more.
DROP POLICY IF EXISTS "questions_read_student" ON questions;

-- Verify
SELECT tablename, policyname, cmd, roles
FROM pg_policies
WHERE tablename IN ('exam_attempts', 'exam_question_snapshots', 'questions')
ORDER BY tablename, policyname;
