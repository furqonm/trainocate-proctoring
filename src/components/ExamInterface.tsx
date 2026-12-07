import { useCallback, useEffect, useRef, useState } from "react";
import { useProctoring } from "../hooks/useProctoring";
import { DEFAULT_SEVERITY, type ConfirmedEvent, type EventType, type Severity } from "../proctoring/rules";
import {
  flushEventQueue,
  newEventId,
  pendingEventCount,
  reportEvent,
  sendHeartbeat,
  submitExam,
  type EventResponse,
} from "../services/proctorApi";
import { getMonitorCount, listenFocusLost, saveExamReport } from "../services/tauriBridge";
import type {
  ExamOutcome,
  ExamQuestion,
  ExamSession,
  OptionKey,
  PendingSubmission,
  ProctoringEventRecord,
  SelectedDevices,
} from "../types/exam";

interface ExamInterfaceProps {
  session: ExamSession;
  questions: ExamQuestion[];
  selectedDevices: SelectedDevices;
  onFinished: (outcome: ExamOutcome) => void;
}

interface Termination {
  type: string;
  reason: string;
}

const OPTION_KEYS: OptionKey[] = ["A", "B", "C", "D"];

/** Label singkat untuk indikator deteksi di panel kamera. */
const HIT_LABELS: Partial<Record<EventType, string>> = {
  MULTIPLE_PEOPLE: "Multiple people",
  NO_PERSON: "Participant not visible",
  CELL_PHONE: "Mobile phone visible",
  BOOK: "Book / notes visible",
  EXTRA_SCREEN: "Extra screen visible",
  HEAD_TURN: "Turning head",
  HEAD_TILT: "Tilting head up/down",
  EYE_GLANCE: "Glancing away",
  HAND_NEAR_FACE: "Hand near face",
  STANDING: "Standing up",
  HAND_RAISED: "Hand raised",
};

function formatTimer(s: number): string {
  const m = Math.floor(s / 60);
  const sec = s % 60;
  return `${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}`;
}

export function ExamInterface({ session, questions, selectedDevices, onFinished }: ExamInterfaceProps) {
  const participantId = session.participant.participant_id;
  const MAX_WARNINGS = session.policy.max_warnings;

  const [currentIndex, setCurrentIndex] = useState(0);
  const [answers, setAnswers] = useState<Record<number, OptionKey>>({});
  const [secondsLeft, setSecondsLeft] = useState(session.exam.duration_seconds);

  const [warningCount, setWarningCount] = useState(0);
  const [activeWarningNotice, setActiveWarningNotice] = useState<{ count: number; reason: string } | null>(null);
  const [infoNotice, setInfoNotice] = useState<string | null>(null);
  const [serverOnline, setServerOnline] = useState(true);
  const [queuedEvents, setQueuedEvents] = useState(0);

  const [terminatedViolation, setTerminatedViolation] = useState<Termination | null>(null);
  const [submitting, setSubmitting] = useState(false);

  const videoRef = useRef<HTMLVideoElement | null>(null);
  const violationDialogRef = useRef<HTMLDialogElement | null>(null);
  const submittedRef = useRef(false);
  const terminatedRef = useRef<Termination | null>(null);
  const warningCountRef = useRef(0);
  const warningTimerRef = useRef<number | null>(null);
  const infoTimerRef = useRef<number | null>(null);
  const missedHeartbeatsRef = useRef(0);
  const eventsRef = useRef<ProctoringEventRecord[]>([]);

  const severityOf = useCallback(
    (type: EventType): Severity => session.policy.severity_by_type[type] ?? DEFAULT_SEVERITY[type] ?? "WARNING",
    [session.policy],
  );

  // Hentikan ujian (sekali saja), tampilkan dialog pelanggaran
  const terminate = useCallback((type: string, reason: string) => {
    if (terminatedRef.current || submittedRef.current) return;
    const t = { type, reason };
    terminatedRef.current = t;
    setTerminatedViolation(t);
  }, []);

  const showWarning = useCallback((count: number, reason: string) => {
    setActiveWarningNotice({ count, reason });
    if (warningTimerRef.current) window.clearTimeout(warningTimerRef.current);
    warningTimerRef.current = window.setTimeout(() => setActiveWarningNotice(null), 6000);
  }, []);

  /** Server adalah sumber kebenaran: sinkronkan hitungan & hentikan jika server memutuskan begitu. */
  const applyServerDecision = useCallback(
    (res: EventResponse | null) => {
      if (!res) return;
      if (res.warnings_count > warningCountRef.current) {
        warningCountRef.current = res.warnings_count;
        setWarningCount(res.warnings_count);
      }
      if (res.action === "terminate" || res.status === "TERMINATED") {
        terminate("SERVER_DECISION", res.termination_reason ?? "Exam terminated by proctoring server.");
      }
    },
    [terminate],
  );

  /**
   * Satu pintu untuk semua event (AI kamera, fokus jendela, monitor tambahan):
   * catat -> kirim foto + log ke server -> tegakkan kebijakan bertingkat secara lokal juga
   * (agar tetap berlaku walau server sedang tidak terjangkau).
   */
  const handleProctorEvent = useCallback(
    (ev: ConfirmedEvent, snapshot: string) => {
      if (terminatedRef.current || submittedRef.current) return;
      const severity = severityOf(ev.type);
      const record: ProctoringEventRecord = {
        client_event_id: newEventId(),
        client_timestamp: new Date().toISOString(),
        type: ev.type,
        severity,
        reason: ev.reason,
        confidence: ev.confidence,
        details: { ...ev.details, occurrences_in_window: ev.occurrences },
      };
      eventsRef.current.push(record);

      void reportEvent(record, snapshot)
        .then((res) => {
          setServerOnline(res !== null);
          setQueuedEvents(pendingEventCount());
          applyServerDecision(res);
        })
        .catch(() => setQueuedEvents(pendingEventCount()));

      if (severity === "SEVERE") {
        terminate(ev.type, ev.reason);
      } else if (severity === "WARNING") {
        const next = warningCountRef.current + 1;
        warningCountRef.current = next;
        setWarningCount(next);
        if (next >= MAX_WARNINGS) {
          terminate("REPEATED_WARNINGS", `Reached ${MAX_WARNINGS} warnings. Latest: ${ev.reason}`);
        } else {
          showWarning(next, ev.reason);
        }
      } else if (ev.type === "HAND_RAISED") {
        setInfoNotice("Assistance request has been sent to the proctor.");
        if (infoTimerRef.current) window.clearTimeout(infoTimerRef.current);
        infoTimerRef.current = window.setTimeout(() => setInfoNotice(null), 5000);
      }
    },
    [MAX_WARNINGS, applyServerDecision, severityOf, showWarning, terminate],
  );

  const proctoring = useProctoring({
    videoRef,
    videoDeviceId: selectedDevices.videoDeviceId || undefined,
    audioDeviceId: selectedDevices.audioDeviceId || undefined,
    active: true,
    detectViolations: !submitting && !terminatedViolation,
    proctoringConfig: session.proctoring_config,
    onEvent: handleProctorEvent,
  });

  const captureRef = useRef(proctoring.captureSnapshot);
  captureRef.current = proctoring.captureSnapshot;

  const raiseSystemEvent = useCallback(
    (type: EventType, reason: string) => {
      handleProctorEvent({ type, reason, confidence: null, occurrences: 1 }, captureRef.current(type));
    },
    [handleProctorEvent],
  );

  useEffect(() => {
    const dialog = violationDialogRef.current;
    if (terminatedViolation && dialog && !dialog.open) dialog.showModal();
  }, [terminatedViolation]);

  // Jendela kehilangan fokus (Alt+Tab, notifikasi OS, dll.)
  useEffect(() => {
    let unlisten: (() => void) | undefined;
    listenFocusLost(() => {
      raiseSystemEvent("WINDOW_FOCUS_LOST", "Application lost focus — window switching attempt detected.");
    }).then((fn) => {
      unlisten = fn;
    });
    return () => unlisten?.();
  }, [raiseSystemEvent]);

  // Monitor tambahan dipasang saat ujian
  useEffect(() => {
    const check = async () => {
      if (submittedRef.current || terminatedRef.current) return;
      try {
        const c = await getMonitorCount();
        if (c > 1) raiseSystemEvent("MULTIPLE_DISPLAYS", `Detected ${c} active monitors during the exam.`);
      } catch {
        /* abaikan */
      }
    };
    void check();
    const t = window.setInterval(() => void check(), 2000);
    return () => window.clearInterval(t);
  }, [raiseSystemEvent]);

  // Heartbeat to server + flush queued events with exponential backoff + receive proctor commands
  useEffect(() => {
    const beat = async () => {
      if (submittedRef.current) return;
      try {
        const hb = await sendHeartbeat();
        missedHeartbeatsRef.current = 0;
        setServerOnline(true);
        applyServerDecision(await flushEventQueue());
        setQueuedEvents(pendingEventCount());
        if (hb.action === "terminate") {
          terminate("PROCTOR_TERMINATED", hb.termination_reason ?? "Exam terminated by the proctor.");
        }
      } catch {
        // High-latency / transient blip tolerance: mark offline only after 2 consecutive missed heartbeats
        missedHeartbeatsRef.current += 1;
        if (missedHeartbeatsRef.current >= 2) {
          setServerOnline(false);
        }
      }
    };
    void beat();
    const t = window.setInterval(() => void beat(), session.heartbeat_interval_seconds * 1000);
    return () => window.clearInterval(t);
  }, [applyServerDecision, session.heartbeat_interval_seconds, terminate]);

  // Submit answers to server (uses exponential backoff inside proctorApi.ts); save locally if unreachable
  const handleFinalizeExam = useCallback(
    async (_status: "COMPLETED" | "FAIL", _reason: string | null) => {
      if (submittedRef.current) return;
      submittedRef.current = true;
      setSubmitting(true);

      const answerMap: Record<string, OptionKey | null> = {};
      for (const q of questions) {
        const displayChoice = answers[q.id];
        answerMap[String(q.id)] = displayChoice ? (q.optionMap?.[displayChoice] ?? displayChoice) : null;
      }
      const termination = terminatedRef.current;

      let lastError = "Server did not respond.";
      try {
        await flushEventQueue({ force: true });
        const result = await submitExam(answerMap, termination);
        onFinished({ kind: "result", result });
        return;
      } catch (err) {
        lastError = err instanceof Error ? err.message : String(err);
      }

      const submission: PendingSubmission = {
        session_id: session.session_id,
        participant_id: participantId,
        answers: answerMap,
        termination_type: termination?.type ?? null,
        termination_reason: termination?.reason ?? null,
        warnings_count: warningCountRef.current,
        events: eventsRef.current,
        saved_at: new Date().toISOString(),
      };
      let savedPath: string | null = null;
      try {
        savedPath = await saveExamReport(submission);
      } catch {
        /* tetap tampilkan ringkasan */
      }
      onFinished({ kind: "pending", submission, savedPath, error: lastError });
    },
    [answers, onFinished, participantId, questions, session.session_id],
  );

  useEffect(() => {
    if (submitting || terminatedViolation) return;
    const t = window.setInterval(() => {
      setSecondsLeft((prev) => {
        if (prev <= 1) {
          window.clearInterval(t);
          void handleFinalizeExam("COMPLETED", null);
          return 0;
        }
        return prev - 1;
      });
    }, 1000);
    return () => window.clearInterval(t);
  }, [handleFinalizeExam, submitting, terminatedViolation]);

  const q = questions[currentIndex];
  const answered = Object.keys(answers).length;
  const isUrgent = secondsLeft <= 300;

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100vh", background: "#f4f6f9", fontFamily: "Inter, system-ui, sans-serif" }}>
      {/* Top Bar */}
      <header style={{ background: "#1a365d", color: "#fff", padding: "0 24px", height: 56, display: "flex", alignItems: "center", justifyContent: "space-between", flexShrink: 0 }}>
        <div style={{ display: "flex", alignItems: "center", gap: 16 }}>
          <div style={{ background: "rgba(255,255,255,0.15)", padding: "4px 10px", borderRadius: 4, fontSize: 12, fontWeight: 600, letterSpacing: 0.5 }}>
            ACTIVE EXAM
          </div>
          <div>
            <div style={{ fontSize: 14, fontWeight: 600 }}>{session.exam.topic}</div>
            <div style={{ fontSize: 12, color: "#90cdf4" }}>
              Participant: {participantId}{session.participant.name ? ` (${session.participant.name})` : ""} · Answered {answered}/{questions.length}
            </div>
          </div>
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 16 }}>
          <div title={serverOnline ? "Connected to proctoring server" : "Server unreachable — logs queued locally"} style={{ fontSize: 12, color: serverOnline ? "#9ae6b4" : "#fbd38d" }}>
            {serverOnline ? "● Server connected" : `● Offline${queuedEvents ? ` (${queuedEvents} queued logs)` : ""}`}
          </div>
          <div style={{
            background: isUrgent ? "#c53030" : "rgba(255,255,255,0.1)",
            border: isUrgent ? "1px solid #fc8181" : "1px solid rgba(255,255,255,0.2)",
            borderRadius: 6, padding: "6px 16px", fontWeight: 700, fontSize: 20,
            fontFamily: "monospace", letterSpacing: 2, color: "#fff",
            transition: "background 0.3s",
          }}>
            {formatTimer(secondsLeft)}
          </div>
          <button
            type="button"
            disabled={submitting || Boolean(terminatedViolation)}
            onClick={() => void handleFinalizeExam("COMPLETED", null)}
            style={{
              padding: "8px 20px", borderRadius: 6, border: "1px solid rgba(255,255,255,0.3)",
              background: "rgba(255,255,255,0.1)", color: "#fff", fontSize: 14, fontWeight: 600,
              cursor: (submitting || terminatedViolation) ? "not-allowed" : "pointer", opacity: (submitting || terminatedViolation) ? 0.5 : 1,
            }}
          >
            {submitting ? "Submitting..." : "Finish Exam"}
          </button>
        </div>
      </header>

      {/* Warning Banner */}
      {activeWarningNotice && !terminatedViolation && (
        <div role="alert" style={{ background: "#fffbeb", borderBottom: "2px solid #f6ad55", padding: "10px 24px", display: "flex", alignItems: "center", gap: 12, flexShrink: 0 }}>
          <span style={{ fontSize: 20 }}>⚠️</span>
          <div>
            <span style={{ fontSize: 14, fontWeight: 700, color: "#7b341e" }}>
              Warning {activeWarningNotice.count}/{MAX_WARNINGS}:
            </span>
            <span style={{ fontSize: 14, color: "#744210", marginLeft: 8 }}>
              {activeWarningNotice.reason}
            </span>
            {activeWarningNotice.count < MAX_WARNINGS && (
              <span style={{ fontSize: 13, color: "#c05621", marginLeft: 8 }}>
                Repeating this up to {MAX_WARNINGS} times will automatically terminate the exam.
              </span>
            )}
          </div>
        </div>
      )}

      {/* Info Banner (mis. angkat tangan) */}
      {infoNotice && !terminatedViolation && (
        <div role="status" style={{ background: "#ebf8ff", borderBottom: "2px solid #90cdf4", padding: "8px 24px", fontSize: 14, color: "#2c5282", flexShrink: 0 }}>
          ✋ {infoNotice}
        </div>
      )}

      {/* Main */}
      <div style={{ flex: 1, display: "flex", overflow: "hidden" }}>
        {/* Question Navigator Sidebar */}
        <aside style={{ width: 220, background: "#fff", borderRight: "1px solid #e2e8f0", display: "flex", flexDirection: "column", flexShrink: 0 }}>
          <div style={{ padding: "16px 16px 10px", borderBottom: "1px solid #e2e8f0" }}>
            <p style={{ margin: 0, fontSize: 12, fontWeight: 600, color: "#718096", textTransform: "uppercase", letterSpacing: 0.5 }}>Question Navigator</p>
          </div>
          <div style={{ flex: 1, overflowY: "auto", padding: 12 }}>
            <div style={{ display: "grid", gridTemplateColumns: "repeat(5, 1fr)", gap: 6 }}>
              {questions.map((q2, idx) => {
                const isCurrent = idx === currentIndex;
                const isAns = answers[q2.id] !== undefined;
                return (
                  <button
                    key={q2.id}
                    type="button"
                    disabled={Boolean(terminatedViolation)}
                    onClick={() => setCurrentIndex(idx)}
                    style={{
                      height: 36, borderRadius: 4, fontSize: 12, fontWeight: 600, border: "none",
                      cursor: terminatedViolation ? "not-allowed" : "pointer",
                      background: isCurrent ? "#2b6cb0" : isAns ? "#c6f6d5" : "#f7fafc",
                      color: isCurrent ? "#fff" : isAns ? "#276749" : "#4a5568",
                      outline: isCurrent ? "2px solid #90cdf4" : "none",
                    }}
                  >
                    {idx + 1}
                  </button>
                );
              })}
            </div>
          </div>
          <div style={{ padding: "12px 16px", borderTop: "1px solid #e2e8f0", fontSize: 11, color: "#a0aec0" }}>
            <div style={{ display: "flex", justifyContent: "space-between", marginBottom: 4 }}>
              <span style={{ display: "flex", alignItems: "center", gap: 4 }}>
                <span style={{ width: 10, height: 10, background: "#c6f6d5", borderRadius: 2, display: "inline-block" }} /> Answered
              </span>
              <span style={{ display: "flex", alignItems: "center", gap: 4 }}>
                <span style={{ width: 10, height: 10, background: "#f7fafc", border: "1px solid #cbd5e0", borderRadius: 2, display: "inline-block" }} /> Unanswered
              </span>
            </div>
            <div style={{ display: "flex", justifyContent: "space-between" }}>
              <span>⚠ Warning: <strong style={{ color: warningCount >= MAX_WARNINGS - 1 ? "#c53030" : "#744210" }}>{warningCount}/{MAX_WARNINGS}</strong></span>
            </div>
          </div>
        </aside>

        {/* Question Content */}
        <main style={{ flex: 1, overflowY: "auto", padding: "32px 48px" }}>
          {q && (
            <div style={{ maxWidth: 740 }}>
              {/* Question Header */}
              <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", marginBottom: 20 }}>
                <span style={{ fontSize: 13, fontWeight: 600, color: "#718096" }}>Question {currentIndex + 1} of {questions.length}</span>
                <span style={{ fontSize: 12, background: "#e2e8f0", color: "#4a5568", padding: "3px 10px", borderRadius: 20 }}>Multiple Choice</span>
              </div>

              {/* Question text */}
              <div style={{ background: "#fff", border: "1px solid #e2e8f0", borderRadius: 8, padding: "24px 28px", marginBottom: 24 }}>
                <p style={{ margin: 0, fontSize: 16, lineHeight: 1.75, color: "#1a202c", fontWeight: 400 }}>{q.question}</p>
              </div>

              {/* Options */}
              <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                {OPTION_KEYS.map(key => {
                  const isSelected = answers[q.id] === key;
                  return (
                    <button
                      key={key}
                      type="button"
                      disabled={Boolean(terminatedViolation)}
                      onClick={() => setAnswers(prev => ({ ...prev, [q.id]: key }))}
                      style={{
                        display: "flex", alignItems: "flex-start", gap: 14, padding: "16px 20px",
                        border: `2px solid ${isSelected ? "#2b6cb0" : "#e2e8f0"}`,
                        borderRadius: 8, background: isSelected ? "#ebf8ff" : "#fff",
                        cursor: terminatedViolation ? "not-allowed" : "pointer", textAlign: "left",
                        transition: "border-color 0.1s, background 0.1s",
                      }}
                    >
                      <span style={{
                        width: 28, height: 28, borderRadius: "50%", flexShrink: 0,
                        display: "flex", alignItems: "center", justifyContent: "center",
                        fontSize: 13, fontWeight: 700,
                        background: isSelected ? "#2b6cb0" : "#edf2f7",
                        color: isSelected ? "#fff" : "#4a5568",
                        border: isSelected ? "none" : "2px solid #cbd5e0",
                      }}>{key}</span>
                      <span style={{ fontSize: 15, color: "#2d3748", lineHeight: 1.65, paddingTop: 2 }}>
                        {q.options[key]}
                      </span>
                    </button>
                  );
                })}
              </div>

              {/* Navigation */}
              <div style={{ display: "flex", justifyContent: "space-between", marginTop: 32, paddingTop: 24, borderTop: "1px solid #e2e8f0" }}>
                <button
                  type="button"
                  disabled={currentIndex === 0 || Boolean(terminatedViolation)}
                  onClick={() => setCurrentIndex(i => Math.max(0, i - 1))}
                  style={{
                    padding: "10px 20px", borderRadius: 6, border: "1px solid #cbd5e0",
                    background: "#fff", color: "#4a5568", fontSize: 14, fontWeight: 500,
                    cursor: (currentIndex === 0 || terminatedViolation) ? "not-allowed" : "pointer",
                    opacity: currentIndex === 0 ? 0.4 : 1,
                  }}
                >← Previous</button>

                <button
                  type="button"
                  disabled={currentIndex === questions.length - 1 || Boolean(terminatedViolation)}
                  onClick={() => setCurrentIndex(i => Math.min(questions.length - 1, i + 1))}
                  style={{
                    padding: "10px 20px", borderRadius: 6, border: "none",
                    background: (currentIndex === questions.length - 1 || terminatedViolation) ? "#cbd5e0" : "#2b6cb0",
                    color: (currentIndex === questions.length - 1 || terminatedViolation) ? "#718096" : "#fff",
                    fontSize: 14, fontWeight: 500,
                    cursor: (currentIndex === questions.length - 1 || terminatedViolation) ? "not-allowed" : "pointer",
                  }}
                >Next →</button>
              </div>
            </div>
          )}
        </main>

        {/* Right: AI Camera */}
        <aside style={{ width: 240, background: "#fff", borderLeft: "1px solid #e2e8f0", display: "flex", flexDirection: "column", flexShrink: 0 }}>
          <div style={{ padding: "14px 16px", borderBottom: "1px solid #e2e8f0" }}>
            <p style={{ margin: 0, fontSize: 12, fontWeight: 600, color: "#718096", textTransform: "uppercase", letterSpacing: 0.5 }}>Proctor Camera</p>
          </div>
          <div style={{ position: "relative", aspectRatio: "4/3", background: "#1a202c" }}>
            <video ref={videoRef} muted playsInline style={{ width: "100%", height: "100%", objectFit: "cover", transform: "scaleX(-1)" }} />
            <div style={{
              position: "absolute", bottom: 6, left: 6, right: 6, background: "rgba(0,0,0,0.7)",
              borderRadius: 4, padding: "4px 8px", display: "flex", alignItems: "center", justifyContent: "space-between",
            }}>
              <span style={{ fontSize: 10, color: "#fff" }}>AI Proctoring</span>
              <span style={{
                fontSize: 10, fontWeight: 700,
                color: (proctoring.activeHits.length === 0) ? "#68d391" : "#fbd38d",
              }}>
                {(proctoring.activeHits.length === 0) ? "● NORMAL" : "● ATTENTION"}
              </span>
            </div>
          </div>
          <div style={{ padding: "12px 16px", borderTop: "1px solid #e2e8f0" }}>
            <div style={{ fontSize: 12, color: "#4a5568", marginBottom: 6 }}>Microphone:</div>
            <div style={{ height: 4, background: "#e2e8f0", borderRadius: 2, overflow: "hidden", marginBottom: 10 }}>
              <div style={{ height: "100%", width: `${Math.round(proctoring.audioLevel * 100)}%`, background: proctoring.isSpeaking ? "#e53e3e" : "#48bb78", transition: "width 80ms" }} />
            </div>
            {proctoring.isSpeaking && (
              <div style={{ fontSize: 12, color: "#c53030", fontWeight: 600 }}>⚠ Speech detected</div>
            )}
            {proctoring.activeHits.filter((h) => h !== "SPEAKING").map((h) => (
              <div key={h} style={{ fontSize: 11, color: "#b7791f", fontWeight: 600, marginTop: 4 }}>● {HIT_LABELS[h] ?? h}</div>
            ))}
            {!proctoring.poseReady && (
              <div style={{ fontSize: 11, color: "#a0aec0", marginTop: 6 }}>Pose detection inactive</div>
            )}
          </div>
        </aside>
      </div>

      {/* Violation Dialog */}
      <dialog
        ref={violationDialogRef}
        aria-labelledby="vdlg-title"
        onCancel={e => e.preventDefault()}
        style={{ width: "100%", maxWidth: 520, borderRadius: 10, border: "none", padding: 0, boxShadow: "0 20px 60px rgba(0,0,0,0.3)" }}
      >
        <div style={{ padding: "32px 36px" }}>
          <div style={{ display: "flex", flexDirection: "column", alignItems: "center", textAlign: "center" }}>
            <div style={{ width: 60, height: 60, background: "#fff5f5", border: "1px solid #fed7d7", borderRadius: "50%", display: "flex", alignItems: "center", justifyContent: "center", marginBottom: 16, fontSize: 28 }}>🚫</div>
            <h2 id="vdlg-title" style={{ margin: "0 0 8px", fontSize: 20, fontWeight: 700, color: "#c53030" }}>Exam Terminated</h2>
            <p style={{ margin: "0 0 20px", fontSize: 14, color: "#4a5568", lineHeight: 1.6 }}>
              The system detected an exam integrity violation. You cannot continue this session.
            </p>
            {terminatedViolation && (
              <div style={{ width: "100%", background: "#fff5f5", border: "1px solid #fed7d7", borderRadius: 6, padding: "14px 16px", marginBottom: 20, textAlign: "left" }}>
                <div style={{ fontSize: 11, fontWeight: 600, color: "#a0aec0", marginBottom: 4, fontFamily: "monospace" }}>VIOLATION CODE</div>
                <div style={{ fontSize: 13, fontWeight: 700, color: "#c53030", marginBottom: 6 }}>{terminatedViolation.type}</div>
                <div style={{ fontSize: 13, color: "#4a5568", lineHeight: 1.5 }}>{terminatedViolation.reason}</div>
              </div>
            )}
            <p style={{ margin: "0 0 24px", fontSize: 13, color: "#718096" }}>
              Your exam result will be marked as <strong style={{ color: "#c53030" }}>FAIL</strong>. Please contact the proctor for further assistance.
            </p>
            <button
              type="button"
              disabled={submitting}
              onClick={() => {
                violationDialogRef.current?.close();
                void handleFinalizeExam("FAIL", terminatedViolation?.reason ?? "Proctoring violation detected.");
              }}
              style={{
                width: "100%", padding: "12px", borderRadius: 6, border: "none",
                background: "#c53030", color: "#fff", fontSize: 15, fontWeight: 600,
                cursor: submitting ? "not-allowed" : "pointer",
              }}
            >
              {submitting ? "Processing..." : "View Exam Results"}
            </button>
          </div>
        </div>
      </dialog>
    </div>
  );
}
