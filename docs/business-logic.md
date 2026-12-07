# DAI-NSCT — Business Logic Reference

> Knowledge base for developers and AI agents.
> Last updated: 2026-12-07 (rev 5)

---

## 1. Purpose & Scope

NSCT (National Skills Competency Test) is a standardized online MCQ examination platform for assessing student competency across multiple technical subjects.

**Scope:**
- Admin manages all users, content, and configuration
- Teachers monitor student performance within their assigned sections
- Students take randomized exams and optionally review results
- All exam content is drawn from a centralized question data bank
- Each exam attempt is unique per student (randomized questions + options)

---

## 2. User Roles & Permissions

### Admin
- Full access to everything
- Creates and manages teachers, students, sections, subjects
- Manages the question data bank (add, edit, delete, bulk upload)
- Configures exam settings (total questions, time limit, show results toggle)
- Can reset password of any user (admin, teacher, student) via User Passwords page
- Views all performance data across all sections and students
- Cannot self-register — first admin created manually via Supabase dashboard + seed.sql

### Teacher
- Created by admin only
- Can view ALL teachers, students, sections, subjects, and exam attempts (read-only via RLS)
- Can view and manage their assigned sections and students within them (Section Progress page)
- Can review full question-by-question detail of any student attempt in their sections
- Can generate and share password-protected public report links for any student attempt in their sections
- Can add, edit, and delete questions in the data bank
- Can change passwords for students in their assigned sections only
- Cannot manage users, sections, subjects, or exam settings (no write access)
- Cannot change passwords for admins, other teachers, or students outside their sections

### Student
- Created by admin only
- Belongs to exactly one section (cannot be moved without admin action)
- Can take unlimited exam attempts
- Can view their own attempt history and scores
- Can review exam answers only if `show_results_to_students = true`
- Can share any completed attempt as a public password-protected report
- Cannot see other students' data
- Cannot access questions directly (only via exam snapshots)

---

## 3. Authentication Rules

| Rule | Detail |
|---|---|
| Self-registration | Not allowed — admin creates all users |
| Email confirmation | Disabled — admin-created accounts are immediately active |
| First login | All new users must change password before accessing any page |
| Password requirements | Min 8 chars, 1 uppercase, 1 number |
| Account deactivation | Admin can set `is_active = false` — user sees "Account Disabled" screen and cannot proceed |
| Role mismatch | If user navigates to wrong role URL, redirected to their correct home |
| Session persistence | JWT stored in localStorage, auto-refreshed by Supabase SDK |
| Force password change | `must_change_password = true` blocks all pages until changed — modal cannot be dismissed |

---

## 4. Exam Configuration

Managed by admin in Settings page. Stored as a singleton row in `exam_settings`.

| Setting | Default | Range | Effect |
|---|---|---|---|
| total_questions | 100 | 1–500 | Number of questions per exam attempt |
| total_minutes | 100 | 1–300 | Exam duration countdown |
| show_results_to_students | false | boolean | Controls access to ExamReview page |

Current live values: 100 questions, 100 minutes, show_results = true.

---

## 5. Question Data Bank Rules

- Questions belong to exactly one subject
- `option_a` is always the correct answer in the database (DB contract)
- Options are shuffled at exam render time — students never see option_a as always correct
- Questions can have 2–5 options (option_b through option_e are nullable)
- Questions can be toggled active/inactive without deletion
- Only active questions are included in exam builds
- Deleting a subject cascades to delete all its questions and all related snapshots
- Teachers can add/edit/delete questions (same DataBank page as admin)
- Bulk upload format: first line = question, remaining lines = options, prefix correct with `correct:`, blank line separates questions

### Bulk Upload Parser Rules
- `correct:` prefix is case-insensitive
- If no `correct:` prefix found, first option is assumed correct (backward compatible)
- `correct:` prefix is stripped before storing
- Correct answer is rotated to `option_a` position before DB insert
- Inserted in chunks of 100 to avoid Supabase request size limits
- Minimum 2 options required per question

---

## 6. Exam Generation Logic

### Pre-conditions (checked on ExamLanding)
- At least 1 active subject must exist
- Total active questions across all active subjects must be >= `total_questions` setting
- If pre-conditions fail, start button is disabled with explanation

Since 2026-12-07 the exam is built **on the server** by the `start_exam()` RPC (`exam_rpcs.sql`). The browser never sees the question bank or the answer key, and cannot insert its own exam.

### `start_exam()` — one transaction
1. Caller must be a student; serialized per student (advisory lock) so a double click can't create two attempts
2. If the student has an `in_progress` attempt inside `exam_window()`, that attempt's id is returned (resume, no new attempt)
3. Allocation over subjects that are active **and** have active questions: `allocated = round(weightage / totalWeight × N)`; rounding drift goes to the largest allocation
4. First pass: random pick (`ORDER BY random()`) of up to `allocated` active questions per subject
5. Second pass: shortage filled randomly from any remaining active question in those subjects
6. Fewer than N available → error ("Only X questions available, but N required")
7. Insert the `exam_attempts` row (`in_progress`, `total_questions` = count) and one snapshot per question: random `question_order`; options built from `option_a` (correct) + `option_b–e` (non-empty), shuffled and relabelled A–E as `[{label, text, is_correct}]`
8. Returns the attempt id; the client navigates to ExamRoom with `{ attemptId, settings }`

Verified 2026-12-07 by a rolled-back dry run as the demo student: 100 questions, exactly one correct option each, distribution 41/11/11/11/6/6/4/3/3/2/2 matching the weights.

(The old client-side `buildWeightedExam` / `prepareQuestion` in `src/lib/examEngine.js` are no longer used.)

The landing-page availability check (pre-conditions) uses the `get_active_question_counts()` RPC, which returns counts only.

---

## 7. Exam Room Rules

| Rule | Detail |
|---|---|
| Entry | `attemptId` from location.state, or else the student's latest `in_progress` attempt; none, or attempt no longer `in_progress` → redirect to `/student` |
| Questions source | `get_exam_questions(attempt_id)` RPC — the caller's own attempt, options **without** `is_correct` |
| Answer recording | Each selection queued and saved via the `save_answers(attempt_id, {snapshot_id: label})` RPC after an 800ms debounce (one request per batch; labels not in the options are ignored; rejected once the attempt is closed or past `exam_window()`); pending saves are flushed when the tab is hidden or closed. (Before 2026-12-07 nothing was saved until submit, so a reload lost every answer.) |
| Resume | Reloading, or returning via Take Exam → **Resume Exam**, reopens the same attempt with saved answers restored. A new attempt cannot be started while one is still in its time window |
| Leave warning | Browser "Leave site?" prompt while an exam is open |
| Navigation | Free navigation — student can go back and change answers at any time |
| Timer | Counts down from `total_minutes * 60 − (now − started_at)` — based on the attempt's server `started_at`, so reloading does not reset it. (A client clock that is off shifts the remaining time by the same amount.) |
| Timer warning | Urgent pulse animation when < 300 seconds (5 minutes) remaining |
| Auto-submit | Triggered when timer reaches 0 — status set to `timed_out` |
| Manual submit | Student clicks Submit — status set to `completed` |
| Double submit | Prevented by `submitting` flag check client-side, and server-side by `submit_exam` returning the stored result for a finished attempt |

### Submit Flow
Submission is **one request** to the `submit_exam(p_attempt_id, p_answers, p_timed_out)` RPC (`submit_exam.sql`), graded on the server:

1. Client stops the timer and sends `{ snapshot_id: label | null }` for every question
2. Server checks the attempt belongs to the caller (`get_my_student_id()`) and locks it
3. Already finished → returns the stored result (idempotent; safe to retry)
4. Past `exam_window()` (duration + 5 min) → rejected ("time window has closed"); the attempt is later closed by `expire_stale_attempts()`
5. Saves `selected_label` and grades `is_correct` for all snapshots in one UPDATE; labels not in the snapshot's options are ignored
6. Status: `timed_out` if the client auto-submitted **or** the server time is past the exam duration, else `completed`
7. `time_taken_secs = min(now − started_at, duration)`; `score_percent = round(correct / snapshot count × 100, 2)`
8. Returns `{ status, total, correct, percent, time_taken_secs }`; client shows the inline results screen from it
9. On failure the client shows an error banner with **Try Again** (answers stay saved); a closed window shows **Back to Dashboard** instead. The countdown resumes from the true remaining time; a failed **auto**-submit at 00:00 is not retried automatically (avoids a retry loop while offline) — the student uses Try Again

Before 2026-12-07 the browser graded and sent 101 separate requests, which took up to ~26 s and could leave the page stuck on "Submitting…"

### Stale Attempt Expiry
An attempt still `in_progress` after `total_minutes + 5 minutes` (`exam_window()`) is abandoned. `expire_stale_attempts()` grades its saved answers (unanswered = wrong), then sets it to `timed_out` with `submitted_at = started_at + total_minutes` and `time_taken_secs = total_minutes * 60`.

- Called (best effort) on load of the student Dashboard and ExamLanding — no cron job; any student visit closes out every stale attempt
- Applied once on 2026-12-07, closing 154 abandoned attempts
- Expired attempts are `timed_out`, so they are listed in histories but excluded from averages (stats count `completed` only)

### Scoring
- `correct_answers` = count of snapshots where `is_correct = true`
- `score_percent` = `(correct_answers / total_questions) * 100` rounded to 2 decimal places
- Unanswered questions count as wrong (is_correct = false, selected_label = null)

---

## 8. Grade Thresholds

| Score | Grade | Display |
|---|---|---|
| >= 80% | Excellent | Green |
| >= 65% | Good | Green |
| >= 50% | Pass | Accent (blue/teal) |
| < 50% | Fail | Red |

---

## 9. Exam Review Rules

- Only accessible if `show_results_to_students = true` in exam_settings
- If false: redirect to `/student` immediately
- Student can only review their own attempts (RLS enforced)
- Shows all questions with:
  - Correct answer always highlighted green
  - Student's wrong answer highlighted red
  - Unanswered questions show correct answer in outlined green
- Summary: correct count, wrong count, skipped count

---

## 10. Section Management Rules

- A section can exist without a teacher (teacher_id is nullable)
- A section cannot be deleted if students are assigned to it (RESTRICT FK)
- A student belongs to exactly one section — section_id is NOT NULL
- Teacher sees only sections assigned to them
- Student sees only their own section

---

## 11. Subject & Weightage Rules

- Subject names must be unique
- Weightage must be > 0 and <= 100
- Weightages do not need to sum to 100 — the exam engine normalizes them proportionally
- Deactivating a subject excludes it from exam builds (but keeps its questions)
- Deleting a subject cascades to delete all questions and all related snapshots — destructive, use with caution

---

## 12. Data Integrity Rules

| Rule | Enforcement |
|---|---|
| One auth account per teacher | UNIQUE on teachers.user_id |
| One auth account per student | UNIQUE on students.user_id |
| Unique email per teacher | UNIQUE on teachers.email |
| Unique email per student | UNIQUE on students.email |
| Unique reg number per student | UNIQUE on students.reg_number |
| Unique section name | UNIQUE on sections.section_name |
| Unique subject name | UNIQUE on subjects.subject_name |
| Valid role values | CHECK constraint on user_profiles.role |
| Valid attempt status | CHECK constraint on exam_attempts.status |
| Valid weightage range | CHECK constraint on subjects.weightage |
| Singleton exam_settings | Convention only — the UNIQUE INDEX from recommendations.sql (REC 9) was never applied |
| Correct answer always option_a | Application-level contract enforced by DataBank form + bulk parser |

---

## 13. Restrictions & Checks

### What admin CANNOT do
- Delete a section that has students assigned (DB RESTRICT)
- Set weightage to 0 or negative (DB CHECK)
- Set role to anything other than admin/teacher/student (DB CHECK)
- Set attempt status to anything other than in_progress/completed/timed_out (DB CHECK)

### What teacher CANNOT do
- Write to teachers, sections, students, subjects, or exam_settings tables (RLS — SELECT only)
- Change passwords for admins, other teachers, or students outside their sections (Edge Function scope check)
- Access exam question snapshots outside their assigned section students (RLS)

### What student CANNOT do
- See other students' data (RLS)
- Read the `questions` table at all (no student policy after `lock_student_exam_access.sql`)
- Insert, update or delete `exam_attempts` or `exam_question_snapshots` directly — only SELECT on own attempts, and on snapshots of own **finished** attempts. All writes go through `start_exam`, `save_answers`, `submit_exam`, `expire_stale_attempts`
- See `is_correct` during an exam (`get_exam_questions` strips it; snapshots are readable only after the attempt is finished)
- Change `started_at`, scores or status, or forge options
- Access ExamReview if show_results_to_students = false
- Dismiss the force-password-change modal (required=true, no close button)
- Submit an exam twice (submitting flag + status check)

### What nobody can do without admin role
- Insert into user_profiles (profile_insert_admin policy)
- Insert into teachers (teachers_insert_admin policy)
- Insert into students (students_insert_admin policy)
- Insert into sections (sections_insert_admin policy)
- Modify exam_settings (admin_manage_settings policy)

---

## 14. Cascade & Deletion Consequences

| Action | Consequence |
|---|---|
| Delete student | Admin Students page calls `delete_student()`: removes the student record, their `user_profiles` row and login; all their exam_attempts → exam_question_snapshots and shared_reports deleted |
| Delete subject | All questions in that subject deleted → all snapshots referencing those questions deleted |
| Delete teacher | Admin Teachers page calls `delete_teacher()`: removes the teacher record, their `user_profiles` row and login together; sections.teacher_id set to NULL (section stays, unassigned) |
| Delete user_profile | teachers.user_id or students.user_id set to NULL (record stays, unlinked) |
| Delete section | BLOCKED if students are assigned |
| Deactivate question | Excluded from future exams, existing snapshots unaffected |
| Deactivate subject | Excluded from future exams, existing questions and snapshots unaffected |
| Deactivate user | User sees "Account Disabled" screen, cannot log in or proceed |

---

## 15. Exam Attempt Lifecycle

```
[Student clicks Start Exam]
        ↓
[ExamLanding validates: active subjects exist, enough questions (counts via RPC)]
        ↓
[INSERT exam_attempts (status: in_progress)]
        ↓
[SELECT active questions (paginated) → buildWeightedExam → prepareQuestion × N]
        ↓
[INSERT exam_question_snapshots × N]   (on failure: DELETE the attempt)
        ↓
[Navigate to ExamRoom]
        ↓
[Student answers questions — debounced auto-save; reload/return resumes same attempt]
        ↓
[Timer expires OR student clicks Submit]   (abandoned → expire_stale_attempts() → timed_out)
        ↓
[RPC submit_exam: save + grade all snapshots, close the attempt — one request]
        ↓
[Show results screen]
        ↓
[If show_results_to_students=true → Review button available]
```

---

## 16. Admin Password Management Rules

- Admin can reset the password of any user (admin, teacher, or student)
- Accessed via `/admin/users/passwords` — "User Passwords" in sidebar
- Search by name or email; filter by role
- Password must meet complexity rules: 8+ chars, 1 uppercase, 1 number
- Confirm password field required — must match new password
- On success: password updated in Supabase Auth + `must_change_password` set to false
- Admin setting a password is treated as intentional — user is not forced to change again
- Uses `admin-set-password` Edge Function (service_role key, never in browser)

## 17. Teacher Password Management Rules

- Teachers can reset passwords for students in their assigned sections only
- Accessed via Section Progress page — "Password" button per student row
- Same password complexity rules as admin: 8+ chars, 1 uppercase, 1 number
- Scope enforced server-side in the Edge Function: teacher's JWT is verified, then target student's section is checked against teacher's assigned sections
- Teachers cannot reset passwords for: admins, other teachers, or students outside their sections
- On success: password updated + `must_change_password` set to false (student not forced to change again)
- "Password" button only shown if student has a linked auth account (`user_id` is not null)

---

## 18. Shareable Public Report Rules

- Any student can share any of their completed exam attempts
- Sharing generates a unique token (UUID-based, no dashes) and a 16-char password
- Password composition: guaranteed at least 1 letter, 1 number, 1 symbol from `!@#$%^&*`, rest random, shuffled
- Token + password stored in `shared_reports` table
- Sharing the same attempt again returns the same token + password (idempotent)
- Public URL format: `{app_origin}/report/{token}`
- The URL is fully public — no login required to access
- Anyone with the URL must enter the correct password to view the report
- The password is checked on the server (`get_shared_report`); visitors never read `shared_reports` directly
- Only finished attempts can be opened through a share link
- Wrong password shows: "Incorrect password. Please try again."
- Invalid or expired token shows: "Report Not Found" screen
- Report shows full exam review: all questions, correct/wrong/skipped indicators, score summary
- `expires_at = NULL` by default — reports never expire unless manually set
- Deleting the exam attempt cascades to delete the shared_report row

---

## 19. Performance Considerations

| Concern | Mitigation |
|---|---|
| 4,732 questions in exam build | Partial index on is_active, index on subject_id |
| Bulk snapshot insert (100 questions) | Chunked in batches of 100 |
| Rapid answer clicks during exam | 800ms debounce on auto-save |
| Large tables in admin views | Pagination at 50 rows per page |
| Initial page load | All pages lazy-loaded via React.lazy |
| Supabase free tier pausing | UptimeRobot ping every 10 minutes |

---

## 20. Student Sorting Logic (IUB Reg Number)

Students are sorted by `reg_number` using `compareRegNumbers()` from `src/utils/formatters.js`.

**Pattern:** `[S|F][YY][Campus][Dept][Program][Shift][Prefix][Serial]`
**Example:** `S23BARIN1M01037`

| Segment | Example | Meaning |
|---|---|---|
| S / F | S | Semester: Spring (S) or Fall (F) |
| YY | 23 | Year of admission (2023) |
| Campus+Dept | BARIN | Bahawalpur, Artificial Intelligence |
| Program | 1 | 1=BS Morning, 2=BS Evening, 7=ADP |
| Shift | M | M=Morning, E=Evening |
| Prefix | 01 | Program prefix |
| Serial | 037 | Student serial number |

**Sort priority (ascending):**
1. Year (older batches first)
2. Semester: Spring (0) before Fall (1) within same year
3. Program number: 1 → 2 → 7
4. Shift: Morning (0) before Evening (1)
5. Serial number

Applied in: `Students.jsx` (default sort), `SectionProgress.jsx` (within each section), `teacher/Dashboard.jsx` (within sections overview), `admin/Dashboard.jsx` (top students tie-breaking).

---

## 21. Section Sorting Logic (IUB Section Name)

Sections are sorted by `section_name` using `compareSectionNames()` from `src/utils/formatters.js`.

**Pattern:** `[Program]-[N]TH-[Num][Shift]`, all upper case
**Examples:** `BSARIN-7TH-1M` (BS), `BSADARIN-7TH-1M` (ADP)

| Segment | Example | Meaning |
|---|---|---|
| Program | BSARIN / BSADARIN | `BSARIN-` for BS sections, `BSADARIN-` for ADP sections |
| NTH | 7TH | Semester number |
| Num | 1 | Section number within semester |
| Shift | M | M=Morning, E=Evening |

**Sort priority (ascending):**
1. Semester number (7TH < 8TH < 9TH)
2. Program: BS (BSARIN) before ADP (BSADARIN)
3. Shift: Morning (M=0) before Evening (E=1)
4. Section number (1 < 2 < 3)

Names that don't match the pattern (e.g. `DEMO-SECTION`) go last.

**FALL 2026 sorted order (with teacher):**
1. BSARIN-7TH-1M, BSARIN-7TH-2M — Syed Adnan Shah Bukhari
2. BSARIN-7TH-3M, BSARIN-7TH-4M — Mobeen Shahroz
3. BSARIN-7TH-1E, BSARIN-7TH-2E — Haseeb Ali
4. BSARIN-7TH-3E, BSARIN-7TH-4E — Saba Tahir
5. BSADARIN-7TH-1M — Amna Ashraf
6. BSARIN-8TH-1M — Amna Ashraf
7. BSARIN-8TH-2M, BSARIN-8TH-3M — Wareesa Sharif
8. DEMO-SECTION — Muzammil Ur Rehman (test section with DEMO-STUDENT-01)

Applied in: `Sections.jsx` (card grid + sort button), `Students.jsx` (section filter dropdown), `SectionProgress.jsx` (tab buttons + default selection), `teacher/Dashboard.jsx` (sections overview), `admin/Dashboard.jsx` (teacher stats sections).

---

## 22. Teacher Ordering (Faculty Hierarchy)

Teachers are always listed in this order (admin Teachers page default, Sections teacher dropdown/filter and "Teacher" sort, admin Dashboard per-teacher table, User Passwords):

1. Chairperson (designation contains "Chairperson", e.g. `Professor | Chairperson`)
2. Professors
3. Associate Professors
4. Assistant Professors
5. Lecturers
6. Anything else / no designation

Within a rank: **active before inactive**, then `teachers.display_order` (lower first; empty goes last), then name. The rank comes from `designation`, so a new teacher lands in the right group without a `display_order`; set the order from Edit Teacher → "Order within designation".

Implemented by `designationRank()` / `compareTeachers()` in `src/utils/formatters.js`.

FALL 2026 order: Najia Saher (Chairperson) · Wareesa Sharif, Ghulam Gilanie, Amna Shifa (inactive) · Muzammil Ur Rehman, Amna Ashraf, Mobeen Shahroz, Syed Adnan Shah Bukhari, Haseeb Ali, Saba Tahir, Qurat ul Ain Quraishi (inactive).
