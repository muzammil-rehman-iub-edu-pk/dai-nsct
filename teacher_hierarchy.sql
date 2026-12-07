-- ============================================================
-- teacher_hierarchy.sql  (FALL 2026 faculty list)
-- Teachers are listed in faculty hierarchy everywhere in the app:
--   Chairperson → Professors → Associate Professors →
--   Assistant Professors → Lecturers → anything else.
-- Within a rank, active teachers come before inactive ones, then
-- by display_order (this column), then by name. The rank comes from
-- `designation` (compareTeachers in src/utils/formatters.js), so a
-- new teacher lands in the right group without a display_order.
--
-- Also removes Muhammad Altaf Ahmad (inactive, no sections) together
-- with his login. Safe to re-run.
-- ============================================================

ALTER TABLE teachers ADD COLUMN IF NOT EXISTS display_order INTEGER;

-- Order from the FALL 2026 faculty list; inactive members go last in
-- their rank (Amna Shifa: Assistant Professors, Qurat: Lecturers).
UPDATE teachers t SET display_order = v.ord
FROM (VALUES
  ('najia.saher@iub.edu.pk',          1),   -- Professor | Chairperson
  ('wareesa.sharif@iub.edu.pk',       2),   -- Assistant Professor
  ('ghulam.gilanie@iub.edu.pk',       3),   -- Assistant Professor
  ('amna.shifa@iub.edu.pk',           4),   -- Assistant Professor (inactive)
  ('muzammil.rehman@iub.edu.pk',      5),   -- Lecturer
  ('amnace39@gmail.com',              6),   -- Lecturer (Amna Ashraf)
  ('mobeen.shahroz@iub.edu.pk',       7),   -- Lecturer
  ('adnan.shah@iub.edu.pk',           8),   -- Lecturer
  ('haseeb.ali@iub.edu.pk',           9),   -- Lecturer
  ('saba.tahir@iub.edu.pk',          10),   -- Lecturer
  ('quratulain.quraishi@lums.edu.pk', 11)   -- Lecturer (inactive)
) AS v(email, ord)
WHERE t.email = v.email;

-- Remove Muhammad Altaf Ahmad: teacher record, profile and login.
-- (teachers.user_id → user_profiles is NO ACTION, so the teacher row goes
-- first; deleting the auth user cascades to user_profiles.)
DO $$
DECLARE v_user UUID;
BEGIN
  SELECT user_id INTO v_user FROM teachers WHERE email = 'muhammadaltaf.ahmad@iub.edu.pk';
  IF v_user IS NULL THEN RETURN; END IF;
  IF EXISTS (SELECT 1 FROM sections s JOIN teachers t ON t.id = s.teacher_id WHERE t.user_id = v_user) THEN
    RAISE EXCEPTION 'Altaf still has sections; reassign them first';
  END IF;
  DELETE FROM teachers WHERE user_id = v_user;
  DELETE FROM user_profiles WHERE id = v_user AND role = 'teacher';
  DELETE FROM auth.users WHERE id = v_user;
END $$;

-- Verify
SELECT teacher_name, designation, is_active, display_order
FROM teachers ORDER BY display_order NULLS LAST, teacher_name;
