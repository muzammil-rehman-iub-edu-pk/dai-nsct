-- ============================================================
-- delete_teacher.sql
-- Deleting a teacher from the admin Teachers page removed only the
-- teachers row; the login (auth.users) and user_profiles row stayed
-- behind as an orphan teacher account. The browser can't delete auth
-- users, so this admin-only SECURITY DEFINER RPC does all three:
--
--   delete_teacher(p_teacher_id)
--     1. teachers row       (their sections become unassigned: SET NULL)
--     2. user_profiles row  (only if its role is 'teacher')
--     3. auth.users login   (only once no profile remains)
--
-- Questions the teacher created keep existing (created_by → NULL).
-- Safe to re-run.
-- ============================================================

CREATE OR REPLACE FUNCTION delete_teacher(p_teacher_id UUID)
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
    RAISE EXCEPTION 'Only admins can delete teachers' USING ERRCODE = '42501';
  END IF;

  SELECT user_id INTO v_user FROM teachers WHERE id = p_teacher_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Teacher not found' USING ERRCODE = 'P0002';
  END IF;

  DELETE FROM teachers WHERE id = p_teacher_id;

  IF v_user IS NOT NULL AND v_user IS DISTINCT FROM auth.uid() THEN
    -- exam_settings.updated_by has no ON DELETE action
    UPDATE exam_settings SET updated_by = NULL WHERE updated_by = v_user;
    DELETE FROM user_profiles WHERE id = v_user AND role = 'teacher';
    DELETE FROM auth.users u
    WHERE u.id = v_user
      AND NOT EXISTS (SELECT 1 FROM user_profiles p WHERE p.id = u.id);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION delete_teacher(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION delete_teacher(UUID) TO authenticated;
