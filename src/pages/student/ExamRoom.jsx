import { useEffect, useState, useRef, useCallback } from 'react'
import { useLocation, useNavigate } from 'react-router-dom'
import { supabase } from '../../lib/supabase'
import { dbQuery } from '../../lib/db'
import { Spinner } from '../../components/ui/Spinner'
import { ConfirmDialog } from '../../components/ui/ConfirmDialog'
import { useAuth } from '../../contexts/AuthContext'
import { Clock, ChevronLeft, ChevronRight, CheckCircle, AlertTriangle, Flag, Award } from 'lucide-react'

export default function ExamRoom() {
  const location  = useLocation()
  const navigate  = useNavigate()
  const { user }  = useAuth()
  const stateAttemptId = location.state?.attemptId

  const [attemptId, setAttemptId]   = useState(stateAttemptId || null)
  const [questions, setQuestions]   = useState([])
  const [answers, setAnswers]       = useState({})
  const [current, setCurrent]       = useState(0)
  const [timeLeft, setTimeLeft]     = useState(null)
  const [loading, setLoading]       = useState(true)
  const [submitting, setSubmitting] = useState(false)
  const [result, setResult]         = useState(null)
  const [confirmOpen, setConfirmOpen] = useState(false)
  const [submitError, setSubmitError] = useState(null)   // { message, retryable, autoSubmit }
  const startTime = useRef(Date.now())   // replaced by the attempt's started_at on load
  const durationSecs = useRef(100 * 60)  // exam duration, from exam_settings on load
  const timerRef  = useRef(null)
  const saveQueue = useRef({})           // { snapshotId: label } waiting to be saved
  const saveTimer = useRef(null)
  const attemptRef = useRef(null)        // attempt id for save callbacks (avoids stale state)

  useEffect(() => {
    loadQuestions().catch(() => navigate('/student'))
    return () => { clearTimeout(saveTimer.current); flushSaves() }
  }, [])

  // Countdown — 1 second tick (legitimate timer use). Paused while a submit
  // is in flight; resumes if it fails. A failed auto-submit is not retried
  // automatically (that would loop while offline) — the banner offers Try Again.
  useEffect(() => {
    if (timeLeft === null || submitting || result) return
    if (timeLeft <= 0) { if (!submitError?.autoSubmit) handleSubmit(true); return }
    timerRef.current = setTimeout(() => setTimeLeft(t => t - 1), 1000)
    return () => clearTimeout(timerRef.current)
  }, [timeLeft, submitting, result, submitError])

  function secondsLeft() {
    const elapsed = Math.max(0, Math.floor((Date.now() - startTime.current) / 1000))
    return Math.max(0, durationSecs.current - elapsed)
  }

  // Warn before closing/reloading mid-exam, and push pending answers out.
  useEffect(() => {
    if (loading || result) return
    const onBeforeUnload = (e) => { flushSaves(); e.preventDefault(); e.returnValue = '' }
    const onHide = () => { if (document.visibilityState === 'hidden') flushSaves() }
    window.addEventListener('beforeunload', onBeforeUnload)
    document.addEventListener('visibilitychange', onHide)
    return () => {
      window.removeEventListener('beforeunload', onBeforeUnload)
      document.removeEventListener('visibilitychange', onHide)
    }
  }, [loading, result])

  async function loadQuestions() {
    // Resolve the attempt: from navigation state, else the student's open attempt.
    let id = stateAttemptId
    if (!id) {
      const stu = await dbQuery(supabase.from('students').select('id').eq('user_id', user.id).single())
      const open = await dbQuery(
        supabase.from('exam_attempts').select('id')
          .eq('student_id', stu.id).eq('status', 'in_progress')
          .order('started_at', { ascending: false }).limit(1)
      )
      id = open?.[0]?.id
    }
    if (!id) { navigate('/student'); return }

    // get_exam_questions (exam_rpcs.sql) returns the caller's own attempt
    // with options WITHOUT is_correct — the answer key stays on the server.
    const [res, cfg] = await Promise.all([
      supabase.rpc('get_exam_questions', { p_attempt_id: id }),
      dbQuery(supabase.from('exam_settings').select('total_minutes').single()),
    ])
    if (res.error) throw new Error(res.error.message)
    const attempt = res.data
    // Already submitted or expired — don't reopen it.
    if (attempt.status !== 'in_progress') { navigate('/student'); return }

    setAttemptId(id)
    attemptRef.current = id
    const normalized = attempt.questions || []
    setQuestions(normalized)
    const saved = {}
    for (const q of normalized) { if (q.selected_label) saved[q.id] = q.selected_label }
    setAnswers(saved)

    // Timer runs from when the attempt started, so a reload doesn't reset it.
    startTime.current = new Date(attempt.started_at).getTime()
    durationSecs.current = (cfg?.total_minutes || 100) * 60
    setTimeLeft(secondsLeft())
    setLoading(false)
  }

  // Save queued answers in one save_answers call (fire-and-forget;
  // submit re-sends the full answer set anyway).
  function flushSaves() {
    const batch = saveQueue.current
    saveQueue.current = {}
    if (!attemptRef.current || !Object.keys(batch).length) return
    supabase.rpc('save_answers', { p_attempt_id: attemptRef.current, p_answers: batch })
      .then(({ error }) => { if (error) console.error('Auto-save error:', error) })
  }

  function handleAnswer(snapshotId, label) {
    setAnswers(a => ({ ...a, [snapshotId]: label }))
    saveQueue.current[snapshotId] = label
    clearTimeout(saveTimer.current)
    saveTimer.current = setTimeout(flushSaves, 800)
  }

  // Submit in one call: the submit_exam RPC (submit_exam.sql) saves every
  // answer, grades on the server and closes the attempt atomically.
  // It is idempotent, so a failed/lost response can simply be retried.
  const handleSubmit = useCallback(async (autoSubmit = false) => {
    if (submitting) return
    setSubmitting(true)
    setSubmitError(null)
    clearTimeout(timerRef.current)
    clearTimeout(saveTimer.current)
    saveQueue.current = {}   // the full answer set goes with the submit

    const payload = {}
    for (const q of questions) payload[q.id] = answers[q.id] || null

    const { data, error } = await supabase.rpc('submit_exam', {
      p_attempt_id: attemptId,
      p_answers:    payload,
      p_timed_out:  autoSubmit,
    })

    if (error) {
      const closed = /time window/i.test(error.message || '')
      setSubmitError({
        message: closed
          ? 'The time window for this exam has closed, so it can no longer be submitted. It will be recorded as timed out.'
          : 'Could not submit your exam — check your internet connection and try again. Your answers are saved.',
        retryable: !closed,
        autoSubmit,
      })
      setTimeLeft(secondsLeft())   // resync the clock; the effect resumes ticking
      setSubmitting(false)
      return
    }

    setResult({
      total:     data.total,
      correct:   data.correct,
      percent:   Number(data.percent),
      timeTaken: data.time_taken_secs ?? 0,
      status:    data.status,
    })
    setSubmitting(false)
  }, [questions, answers, submitting, attemptId])

  function fmtTime(secs) {
    if (secs === null) return '--:--'
    const m = Math.floor(secs / 60).toString().padStart(2, '0')
    const s = (secs % 60).toString().padStart(2, '0')
    return `${m}:${s}`
  }

  const answered  = Object.keys(answers).length
  const total     = questions.length
  const progress  = total > 0 ? (answered / total) * 100 : 0
  const isUrgent  = timeLeft !== null && timeLeft < 300
  const q         = questions[current]

  // ── RESULTS ──────────────────────────────────────────────────────────────
  if (result) {
    const grade     = result.percent >= 80 ? 'Excellent' : result.percent >= 65 ? 'Good' : result.percent >= 50 ? 'Pass' : 'Fail'
    const gradeColor = result.percent >= 65 ? 'text-success-dark' : result.percent >= 50 ? 'text-accent-dark' : 'text-danger-dark'
    const gradeBg   = result.percent >= 65 ? 'bg-success/10 border-success/20' : result.percent >= 50 ? 'bg-accent/10 border-accent/20' : 'bg-danger/10 border-danger/20'

    return (
      <div className="min-h-screen bg-gradient-to-br from-primary-dark via-primary to-secondary-dark flex items-center justify-center p-4">
        <div className="bg-white rounded-xl2 shadow-lift p-6 sm:p-10 max-w-md w-full text-center fade-up">
          <div className={`inline-flex items-center justify-center w-16 h-16 sm:w-20 sm:h-20 rounded-full border-2 mb-4 sm:mb-6 ${gradeBg}`}>
            <Award size={28} className={gradeColor} />
          </div>
          <h1 className="font-display text-3xl sm:text-4xl text-ink mb-2">{result.percent.toFixed(1)}%</h1>
          <div className={`badge text-sm sm:text-base px-3 py-0.5 mb-4 ${gradeColor} ${gradeBg}`}>{grade}</div>

          {result.status === 'timed_out' && (
            <div className="p-3 rounded-xl bg-accent/10 border border-accent/20 text-sm text-accent-dark mb-4 flex items-center gap-2">
              <AlertTriangle size={16} /> Time expired — exam was auto-submitted
            </div>
          )}

          <div className="grid grid-cols-3 gap-2 sm:gap-4 my-4 sm:my-6 text-center">
            {[
              { label: 'Correct', value: result.correct, color: 'text-success' },
              { label: 'Wrong',   value: result.total - result.correct, color: 'text-danger' },
              { label: 'Total',   value: result.total, color: 'text-ink' },
            ].map(({ label, value, color }) => (
              <div key={label} className="p-2 sm:p-3 rounded-xl bg-surface border border-surface-border">
                <div className={`text-xl sm:text-2xl font-bold ${color}`}>{value}</div>
                <div className="text-xs text-ink-muted">{label}</div>
              </div>
            ))}
          </div>

          <p className="text-sm text-ink-muted mb-4 sm:mb-6">
            Time taken: {Math.floor(result.timeTaken / 60)}m {result.timeTaken % 60}s
          </p>
          <button className="btn-primary w-full justify-center" onClick={() => navigate('/student')}>
            Back to Dashboard
          </button>
        </div>
      </div>
    )
  }

  if (loading || !q) return (
    <div className="min-h-screen flex items-center justify-center bg-surface">
      <Spinner size="lg" />
    </div>
  )

  // ── EXAM ─────────────────────────────────────────────────────────────────
  return (
    <div className="min-h-screen bg-surface flex flex-col">
      {/* Sticky header */}
      <header className="sticky top-0 z-20 bg-white border-b border-surface-border shadow-sm">
        <div className="max-w-3xl mx-auto px-3 sm:px-4 py-2 sm:py-3 flex items-center gap-2 sm:gap-4">
          {/* Progress */}
          <div className="flex-1 min-w-0">
            <div className="flex justify-between text-xs text-ink-muted mb-1">
              <span className="hidden sm:inline">{answered} / {total} answered</span>
              <span className="sm:hidden">{answered}/{total}</span>
              <span>Q {current + 1}/{total}</span>
            </div>
            <div className="h-1.5 sm:h-2 rounded-full bg-surface-border overflow-hidden">
              <div className="h-full rounded-full bg-primary transition-all duration-300"
                   style={{ width: `${progress}%` }} />
            </div>
          </div>

          {/* Timer */}
          <div className={`flex items-center gap-1 sm:gap-1.5 px-2 sm:px-3 py-1 sm:py-1.5 rounded-xl
                           font-mono font-semibold text-xs sm:text-sm flex-shrink-0
                           ${isUrgent ? 'bg-danger/10 text-danger timer-urgent' : 'bg-primary/10 text-primary'}`}>
            <Clock size={13} />
            {fmtTime(timeLeft)}
          </div>

          {/* Submit */}
          <button
            className="btn-accent text-xs sm:text-sm px-2 sm:px-4 py-1.5 sm:py-2 flex-shrink-0"
            onClick={() => setConfirmOpen(true)}
            disabled={submitting}>
            <Flag size={13} />
            <span className="hidden sm:inline">{submitting ? 'Submitting…' : 'Submit'}</span>
          </button>
        </div>
      </header>

      {submitError && (
        <div className="max-w-3xl mx-auto mt-4 px-4">
          <div className="p-4 rounded-xl bg-danger/10 border border-danger/20 text-sm text-danger-dark flex flex-col sm:flex-row sm:items-center gap-3">
            <div className="flex items-start gap-2 flex-1">
              <AlertTriangle size={16} className="flex-shrink-0 mt-0.5" />
              <span>{submitError.message}</span>
            </div>
            {submitError.retryable ? (
              <button className="btn-danger flex-shrink-0" disabled={submitting}
                onClick={() => handleSubmit(submitError.autoSubmit)}>
                {submitting ? 'Submitting…' : 'Try Again'}
              </button>
            ) : (
              <button className="btn-outline flex-shrink-0" onClick={() => navigate('/student')}>
                Back to Dashboard
              </button>
            )}
          </div>
        </div>
      )}

      <ConfirmDialog
        open={confirmOpen && !submitting}
        onClose={() => setConfirmOpen(false)}
        onConfirm={() => handleSubmit(false)}
        title="Submit exam?"
        message={answered < total
          ? `You've answered ${answered} of ${total} questions. Unanswered questions count as wrong. You can't change answers after submitting.`
          : `You've answered all ${total} questions. You can't change answers after submitting.`}
        confirmLabel="Submit Exam"
        cancelLabel="Keep Working"
        danger={answered < total}
      />

      {/* Question */}
      <div className="flex-1 max-w-3xl mx-auto w-full px-3 sm:px-4 py-4 sm:py-8">
        <div className="card mb-4 sm:mb-6 p-4 sm:p-6">
          <div className="flex items-start gap-3 sm:gap-4 mb-4 sm:mb-6">
            <span className="flex-shrink-0 w-8 h-8 sm:w-9 sm:h-9 rounded-full bg-primary text-white text-sm font-bold flex items-center justify-center">
              {current + 1}
            </span>
            <p className="text-base sm:text-lg text-ink leading-relaxed font-medium">{q.question_text}</p>
          </div>

          <div className="space-y-2 sm:space-y-3">
            {q.options.map(opt => {
              const selected = answers[q.id] === opt.label
              return (
                <button key={opt.label} onClick={() => handleAnswer(q.id, opt.label)}
                  className={`w-full flex items-center gap-3 p-3 sm:p-4 rounded-xl border text-left transition-all duration-150
                              ${selected ? 'border-primary bg-primary/10 shadow-glow' : 'border-surface-border hover:border-primary/40 hover:bg-primary/5'}`}>
                  <div className={`w-7 h-7 rounded-full border-2 flex items-center justify-center text-xs font-bold flex-shrink-0
                                   ${selected ? 'border-primary bg-primary text-white' : 'border-ink-faint text-ink-muted'}`}>
                    {opt.label}
                  </div>
                  <span className={`text-sm ${selected ? 'text-primary font-medium' : 'text-ink'}`}>
                    {opt.text}
                  </span>
                  {selected && <CheckCircle size={16} className="text-primary ml-auto flex-shrink-0" />}
                </button>
              )
            })}
          </div>
        </div>

        {/* Navigation */}
        <div className="flex items-center justify-between gap-2">
          <button className="btn-outline text-sm"
            onClick={() => setCurrent(c => Math.max(0, c - 1))} disabled={current === 0}>
            <ChevronLeft size={16} />
            <span className="hidden sm:inline">Previous</span>
          </button>

          {/* Question dot navigator — scrollable on mobile */}
          <div className="flex gap-1 overflow-x-auto max-w-[200px] sm:max-w-xs py-1 scrollbar-none">
            {Array.from({ length: Math.min(total, 20) }, (_, i) => {
              const offset     = Math.max(0, Math.min(total - 20, current - 10))
              const idx        = i + offset
              const isAnswered = !!answers[questions[idx]?.id]
              const isCurrent  = idx === current
              return (
                <button key={idx} onClick={() => setCurrent(idx)}
                  className={`w-6 h-6 rounded-md text-xs font-medium flex-shrink-0 transition-colors
                              ${isCurrent ? 'bg-primary text-white' : isAnswered ? 'bg-success/20 text-success-dark' : 'bg-surface-border text-ink-muted hover:bg-ink-faint'}`}>
                  {idx + 1}
                </button>
              )
            })}
          </div>

          <button className="btn-primary text-sm"
            onClick={() => setCurrent(c => Math.min(total - 1, c + 1))} disabled={current === total - 1}>
            <span className="hidden sm:inline">Next</span>
            <ChevronRight size={16} />
          </button>
        </div>
      </div>
    </div>
  )
}
