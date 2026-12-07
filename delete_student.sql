-- ============================================================
-- delete_student.sql
-- Deleting a student from the admin Students page removed only the
-- students row (and, by cascade, their attempts, snapshots and shared
-- reports); the login (auth.users) and user_profiles row stayed behind
-- as an orphan student account. Same fix as delete_teacher.sql:
--
--   delete_student(p_student_id)
--     1. students row       (cascades: exam_attempts → snapshots, shared_reports)
--     2. user_profiles row  (only if its role is 'student')
--     3. auth.users login   (only once no profile remains)
--
-- Admin only. Safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION delete_student(p_student_id UUID)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_user UUID;
BEGIN
  IF get_my_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Only admins can delete students' USING ERRCODE = '42501';
  END IF;

  SELECT user_id INTO v_user FROM students WHERE id = p_student_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Student not found' USING ERRCODE = 'P0002';
  END IF;

  DELETE FROM students WHERE id = p_student_id;

  IF v_user IS NOT NULL AND v_user IS DISTINCT FROM auth.uid() THEN
    DELETE FROM user_profiles WHERE id = v_user AND role = 'student';
    DELETE FROM auth.users u
    WHERE u.id = v_user
      AND NOT EXISTS (SELECT 1 FROM user_profiles p WHERE p.id = u.id);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION delete_student(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION delete_student(UUID) TO authenticated;
