-- ============================================================
-- exam_rpcs.sql  (step 1 of the student lockdown — additive only)
-- Server-side exam start, question fetch and answer saving, so that
-- students no longer need direct write access to exam_attempts /
-- exam_question_snapshots or any read access to questions.
--
--   start_exam()                      → attempt id (resumes an open one)
--   get_exam_questions(p_attempt_id)  → questions WITHOUT is_correct
--   save_answers(p_attempt_id, p_answers) → number of answers saved
--
-- Apply BEFORE deploying the app code that calls these. Changes no
-- policies; lock_student_exam_access.sql (step 2) does that after deploy.
-- Requires expire_stale_attempts.sql (exam_window). Safe to re-run.
-- ============================================================

-- ── start_exam ──────────────────────────────────────────────
-- Builds the exam on the server from the questions table:
-- weighted allocation per active subject (round(weight/total * N),
-- rounding drift applied to the largest allocation), random pick per
-- subject, shortage filled randomly from any active subject, random
-- question order, options shuffled with labels A–E.
CREATE OR REPLACE FUNCTION start_exam()
RETURNS UUID
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  v_student UUID := get_my_student_id();
  v_n       INTEGER := COALESCE((SELECT total_questions FROM exam_settings LIMIT 1), 100);
  v_open    UUID;
  v_attempt UUID;
  v_total_w NUMERIC;
  v_drift   INTEGER;
  v_count   INTEGER;
BEGIN
  IF v_student IS NULL OR get_my_role() <> 'student' THEN
    RAISE EXCEPTION 'Only students can start an exam' USING ERRCODE = '42501';
  END IF;

  -- Serialize per student so two clicks can't create two attempts.
  PERFORM pg_advisory_xact_lock(hashtext('start_exam:' || v_student::text));

  -- An attempt still inside its window is resumed, not duplicated.
  SELECT id INTO v_open FROM exam_attempts
  WHERE student_id = v_student AND status = 'in_progress'
    AND started_at > now() - exam_window()
  ORDER BY started_at DESC LIMIT 1;
  IF v_open IS NOT NULL THEN
    RETURN v_open;
  END IF;

  -- Allocation per subject that is active and has active questions.
  CREATE TEMP TABLE _alloc ON COMMIT DROP AS
  SELECT s.id AS subject_id, s.weightage, COUNT(q.id) AS avail, 0 AS allocated
  FROM subjects s
  JOIN questions q ON q.subject_id = s.id AND q.is_active
  WHERE s.is_active
  GROUP BY s.id, s.weightage;

  SELECT SUM(weightage) INTO v_total_w FROM _alloc;
  IF v_total_w IS NULL OR v_total_w <= 0 THEN
    RAISE EXCEPTION 'No active subjects with questions are configured' USING ERRCODE = 'P0001';
  END IF;

  -- WHERE true: Supabase's safeupdate blocks WHERE-less UPDATEs from the API.
  UPDATE _alloc SET allocated = ROUND(weightage / v_total_w * v_n)::INTEGER WHERE true;
  SELECT v_n - SUM(allocated) INTO v_drift FROM _alloc;
  IF v_drift <> 0 THEN
    UPDATE _alloc SET allocated = GREATEST(0, allocated + v_drift)
    WHERE subject_id = (SELECT subject_id FROM _alloc ORDER BY allocated DESC, subject_id LIMIT 1);
  END IF;

  -- First pass: random pick up to the allocation in each subject.
  CREATE TEMP TABLE _picked ON COMMIT DROP AS
  SELECT x.id
  FROM _alloc a
  CROSS JOIN LATERAL (
    SELECT q.id FROM questions q
    WHERE q.subject_id = a.subject_id AND q.is_active
    ORDER BY random()
    LIMIT a.allocated
  ) x;

  -- Second pass: fill any shortage from the remaining active questions.
  SELECT COUNT(*) INTO v_count FROM _picked;
  IF v_count < v_n THEN
    INSERT INTO _picked
    SELECT q.id FROM questions q
    JOIN _alloc a ON a.subject_id = q.subject_id
    WHERE q.is_active AND q.id NOT IN (SELECT id FROM _picked)
    ORDER BY random()
    LIMIT v_n - v_count;
    SELECT COUNT(*) INTO v_count FROM _picked;
  END IF;

  IF v_count < v_n THEN
    RAISE EXCEPTION 'Only % questions available, but % required', v_count, v_n USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO exam_attempts (student_id, total_questions, status)
  VALUES (v_student, v_count, 'in_progress')
  RETURNING id INTO v_attempt;

  -- Snapshots: random question order; options shuffled and relabelled.
  INSERT INTO exam_question_snapshots
    (attempt_id, question_id, question_text, options, selected_label, is_correct, question_order)
  SELECT v_attempt, q.id, q.question_text, opts.options, NULL, NULL,
         ROW_NUMBER() OVER (ORDER BY random())
  FROM _picked p
  JOIN questions q ON q.id = p.id
  CROSS JOIN LATERAL (
    SELECT jsonb_agg(
             jsonb_build_object(
               'label', chr(64 + rn::INTEGER),
               'text', t,
               'is_correct', c)
             ORDER BY rn) AS options
    FROM (
      SELECT t, c, ROW_NUMBER() OVER (ORDER BY random()) AS rn
      FROM (VALUES (q.option_a, true), (q.option_b, false), (q.option_c, false),
                   (q.option_d, false), (q.option_e, false)) v(t, c)
      WHERE t IS NOT NULL AND btrim(t) <> ''
    ) o
  ) opts;

  RETURN v_attempt;
END;
$$;

-- ── get_exam_questions ──────────────────────────────────────
-- The caller's own in-window attempt, options WITHOUT is_correct.
CREATE OR REPLACE FUNCTION get_exam_questions(p_attempt_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  att exam_attempts%ROWTYPE;
BEGIN
  SELECT * INTO att FROM exam_attempts
  WHERE id = p_attempt_id AND student_id = get_my_student_id();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Exam attempt not found' USING ERRCODE = 'P0002';
  END IF;

  RETURN jsonb_build_object(
    'id', att.id,
    'status', att.status,
    'started_at', att.started_at,
    'questions', CASE WHEN att.status <> 'in_progress' THEN '[]'::jsonb ELSE COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', s.id,
               'question_order', s.question_order,
               'question_text', s.question_text,
               'selected_label', s.selected_label,
               'options', (SELECT jsonb_agg(jsonb_build_object('label', o->>'label', 'text', o->>'text')
                                            ORDER BY o->>'label')
                           FROM jsonb_array_elements(s.options) o))
             ORDER BY s.question_order)
      FROM exam_question_snapshots s WHERE s.attempt_id = att.id), '[]'::jsonb) END
  );
END;
$$;

-- ── save_answers ────────────────────────────────────────────
-- p_answers: { "<snapshot id>": "<label>" | null }. Only the caller's own
-- in-window in_progress attempt; labels not in the options are skipped.
CREATE OR REPLACE FUNCTION save_answers(p_attempt_id UUID, p_answers JSONB)
RETURNS INTEGER
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
  n INTEGER;
BEGIN
  IF p_answers IS NULL OR jsonb_typeof(p_answers) <> 'object' THEN
    RETURN 0;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM exam_attempts
    WHERE id = p_attempt_id AND student_id = get_my_student_id()
      AND status = 'in_progress' AND started_at > now() - exam_window()
  ) THEN
    RAISE EXCEPTION 'This exam is no longer open' USING ERRCODE = 'P0001';
  END IF;

  UPDATE exam_question_snapshots s
  SET selected_label = NULLIF(p_answers->>(s.id::text), '')
  WHERE s.attempt_id = p_attempt_id
    AND p_answers ? (s.id::text)
    AND (p_answers->>(s.id::text) IS NULL
         OR EXISTS (SELECT 1 FROM jsonb_array_elements(s.options) o
                    WHERE o->>'label' = p_answers->>(s.id::text)));
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

REVOKE ALL ON FUNCTION start_exam()                     FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION get_exam_questions(UUID)         FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION save_answers(UUID, JSONB)        FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION start_exam()                  TO authenticated;
GRANT EXECUTE ON FUNCTION get_exam_questions(UUID)      TO authenticated;
GRANT EXECUTE ON FUNCTION save_answers(UUID, JSONB)     TO authenticated;
