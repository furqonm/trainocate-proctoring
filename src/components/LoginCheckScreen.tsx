import { useEffect, useRef, useState, type FormEvent } from "react";
import { useProctoring } from "../hooks/useProctoring";
import {
  SERVER_URL,
  ServerError,
  cancelSession,
  checkServerHealth,
  fetchProctoringConfig,
  setAuthToken,
  verifyParticipant,
} from "../services/proctorApi";
import type { ProctoringConfig } from "../proctoring/rules";
import { APP_VERSION } from "../version";
import { getMonitorCount } from "../services/tauriBridge";
import type { ExamSession, SelectedDevices } from "../types/exam";

interface LoginCheckScreenProps {
  onStartExam: (session: ExamSession, devices: SelectedDevices) => Promise<void>;
}

/** Basic format check; full validation happens on the local proctoring server. */
const ID_PATTERN = /^[A-Z0-9_-]{3,64}$/;

function StatusRow({
  label,
  ok,
  okText,
  failText,
  pending = false,
  pendingText,
}: {
  label: string;
  ok: boolean;
  okText: string;
  failText: string;
  pending?: boolean;
  pendingText?: string;
}) {
  return (
    <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", padding: "10px 0", borderBottom: "1px solid #e8ecf0" }}>
      <span style={{ fontSize: 14, color: "#4a5568" }}>{label}</span>
      {pending ? (
        <span style={{ fontSize: 13, color: "#b7791f", fontWeight: 500 }}>⏳ {pendingText ?? "Checking..."}</span>
      ) : ok ? (
        <span style={{ fontSize: 13, color: "#276749", fontWeight: 500 }}>✓ {okText}</span>
      ) : (
        <span style={{ fontSize: 13, color: "#c53030", fontWeight: 500 }}>✗ {failText}</span>
      )}
    </div>
  );
}

export function LoginCheckScreen({ onStartExam }: LoginCheckScreenProps) {
  const [participantId, setParticipantId] = useState("");
  const [idTouched, setIdTouched] = useState(false);
  const [selectedVideoId, setSelectedVideoId] = useState("");
  const [selectedAudioId, setSelectedAudioId] = useState("");
  const [monitorCount, setMonitorCount] = useState(1);
  const [starting, setStarting] = useState(false);
  const [startError, setStartError] = useState<string | null>(null);
  const [cancelNotice, setCancelNotice] = useState<string | null>(null);
  const [idError, setIdError] = useState<string | null>(null);
  const [serverOnline, setServerOnline] = useState<boolean | null>(null);
  const [requiredVersion, setRequiredVersion] = useState<string | null>(null);
  const [serverConfig, setServerConfig] = useState<ProctoringConfig | undefined>(undefined);

  const [pendingSession, setPendingSession] = useState<ExamSession | null>(null);
  const [cancellingMode, setCancellingMode] = useState(false);
  const [cancelReason, setCancelReason] = useState("");
  const [cancelError, setCancelError] = useState<string | null>(null);
  const [modalBusy, setModalBusy] = useState(false);

  const videoRef = useRef<HTMLVideoElement | null>(null);
  const confirmDialogRef = useRef<HTMLDialogElement | null>(null);

  const proctoring = useProctoring({
    videoRef,
    videoDeviceId: selectedVideoId || undefined,
    audioDeviceId: selectedAudioId || undefined,
    active: true,
    detectViolations: false,
    proctoringConfig: serverConfig,
  });

  useEffect(() => {
    if (!selectedVideoId && proctoring.videoDevices.length > 0)
      setSelectedVideoId(proctoring.videoDevices[0].deviceId);
  }, [proctoring.videoDevices, selectedVideoId]);

  useEffect(() => {
    if (!selectedAudioId && proctoring.audioDevices.length > 0)
      setSelectedAudioId(proctoring.audioDevices[0].deviceId);
  }, [proctoring.audioDevices, selectedAudioId]);

  useEffect(() => {
    let alive = true;
    const check = async () => {
      try { const c = await getMonitorCount(); if (alive) setMonitorCount(c); } catch { /* skip */ }
    };
    void check();
    const t = window.setInterval(() => void check(), 2000);
    return () => { alive = false; window.clearInterval(t); };
  }, []);

  useEffect(() => {
    let alive = true;
    const check = async () => {
      const health = await checkServerHealth();
      if (!alive) return;
      setServerOnline(health.online);
      setRequiredVersion(health.requiredClientVersion);
      if (health.online) {
        try {
          const cfg = await fetchProctoringConfig();
          if (alive) setServerConfig(cfg);
        } catch {
          // keep previous config on transient glitch
        }
      }
    };
    void check();
    const t = window.setInterval(() => void check(), 3000);
    return () => { alive = false; window.clearInterval(t); };
  }, []);

  useEffect(() => {
    const dialog = confirmDialogRef.current;
    if (!dialog) return;
    if (pendingSession && !dialog.open) dialog.showModal();
    if (!pendingSession && dialog.open) dialog.close();
  }, [pendingSession]);

  const normalizedId = participantId.trim().toUpperCase();
  const isIdValid = ID_PATTERN.test(normalizedId);
  const showIdError = (idTouched && !isIdValid) || idError !== null;
  const idErrorText = idError ?? "Invalid Participant ID format.";

  const isSingleDisplay = monitorCount <= 1;
  const isVersionOutdated = serverOnline === true && requiredVersion !== null && requiredVersion !== APP_VERSION;
  const isFaceValid = proctoring.cameraReady && proctoring.micReady && proctoring.modelReady
    && proctoring.faceCount === 1 && proctoring.personCount <= 1;
  const isAreaClean = proctoring.modelReady && proctoring.phoneCount === 0 && proctoring.bookCount === 0 && proctoring.screenCount === 0;

  const canStart = isIdValid && isFaceValid && isAreaClean && isSingleDisplay && serverOnline === true && !isVersionOutdated && !starting && !pendingSession;

  // Step 1: Verify ID on server -> open exam info confirmation popup
  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setIdTouched(true);
    setStartError(null);
    setCancelNotice(null);
    setIdError(null);
    if (!canStart) return;
    setStarting(true);

    try {
      const [latestConfig, verified] = await Promise.all([
        fetchProctoringConfig().catch(() => serverConfig),
        verifyParticipant(normalizedId),
      ]);
      const mergedSession: ExamSession = {
        ...verified,
        proctoring_config: verified.proctoring_config ?? latestConfig,
      };
      if (mergedSession.proctoring_config) setServerConfig(mergedSession.proctoring_config);
      setAuthToken(mergedSession.token);
      setCancellingMode(false);
      setCancelReason("");
      setCancelError(null);
      setPendingSession(mergedSession);
    } catch (err) {
      if (err instanceof ServerError && err.status !== 426) setIdError(err.message);
      else setStartError(err instanceof Error ? err.message : "Failed to reach proctoring server.");
    } finally {
      setStarting(false);
    }
  };

  // Step 2a: User confirmed Yes -> fetch questions, lock OS, enter exam mode
  const handleConfirmYes = async () => {
    if (!pendingSession || modalBusy) return;
    setModalBusy(true);
    setCancelError(null);
    try {
      const sessionToStart = pendingSession;
      setPendingSession(null);
      await onStartExam(sessionToStart, { videoDeviceId: selectedVideoId, audioDeviceId: selectedAudioId });
    } catch (err) {
      setAuthToken(null);
      setPendingSession(null);
      setStartError(err instanceof Error ? err.message : "Failed to start the exam.");
    } finally {
      setModalBusy(false);
    }
  };

  // Step 2b: User cancelled and submitted a reason -> record on server without starting exam
  const handleConfirmCancel = async () => {
    if (!pendingSession || modalBusy) return;
    const trimmed = cancelReason.trim();
    if (!trimmed) {
      setCancelError("Please enter a reason for cancelling the exam.");
      return;
    }
    setModalBusy(true);
    setCancelError(null);
    try {
      await cancelSession(trimmed);
      setAuthToken(null);
      setPendingSession(null);
      setCancellingMode(false);
      setCancelReason("");
      setCancelNotice("Exam cancelled. Your cancellation reason has been saved to the server.");
    } catch (err) {
      setCancelError(err instanceof Error ? err.message : "Failed to save cancellation reason to server.");
    } finally {
      setModalBusy(false);
    }
  };

  const selectStyle: React.CSSProperties = {
    width: "100%", padding: "8px 12px", fontSize: 14,
    border: "1px solid #cbd5e0", borderRadius: 6, background: "#fff",
    color: "#2d3748", outline: "none",
  };

  const inputStyle: React.CSSProperties = {
    width: "100%", padding: "10px 14px", fontSize: 15,
    border: `1.5px solid ${showIdError ? "#e53e3e" : isIdValid ? "#38a169" : "#cbd5e0"}`,
    borderRadius: 6, outline: "none", fontFamily: "monospace", letterSpacing: 2,
    textTransform: "uppercase", boxSizing: "border-box", background: "#fff",
  };

  return (
    <div style={{ minHeight: "100vh", background: "#f4f6f9", display: "flex", flexDirection: "column" }}>
      {/* Header */}
      <header style={{ background: "#1a365d", color: "#fff", padding: "0 40px", height: 60, display: "flex", alignItems: "center", justifyContent: "space-between" }}>
        <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
          <div style={{ width: 32, height: 32, background: "#fff", borderRadius: 4, display: "flex", alignItems: "center", justifyContent: "center" }}>
            <span style={{ color: "#1a365d", fontWeight: 700, fontSize: 14 }}>T</span>
          </div>
          <span style={{ fontWeight: 600, fontSize: 16 }}>Trainocate Secure Exam</span>
        </div>
        <span style={{ fontSize: 13, color: "#90cdf4" }}>Candidate &amp; Environment Check</span>
      </header>

      {/* Body */}
      <div style={{ flex: 1, display: "flex", alignItems: "center", justifyContent: "center", padding: "32px 20px" }}>
        <div style={{ width: "100%", maxWidth: 980, display: "grid", gridTemplateColumns: "1fr 1fr", gap: 24 }}>

          {/* Left Panel */}
          <div style={{ background: "#fff", borderRadius: 8, border: "1px solid #e2e8f0", overflow: "hidden" }}>
            <div style={{ padding: "20px 24px", borderBottom: "1px solid #e2e8f0", background: "#f7fafc" }}>
              <h2 style={{ margin: 0, fontSize: 17, fontWeight: 700, color: "#1a365d" }}>Candidate Verification</h2>
              <p style={{ margin: "4px 0 0", fontSize: 13, color: "#718096" }}>Enter your Participant ID and verify your environment before starting.</p>
            </div>
            <div style={{ padding: "20px 24px" }}>
              <form onSubmit={handleSubmit} noValidate>
                {/* ID Input */}
                <div style={{ marginBottom: 16 }}>
                  <label htmlFor="pid" style={{ display: "block", fontSize: 13, fontWeight: 600, color: "#4a5568", marginBottom: 6 }}>
                    Participant ID <span style={{ color: "#c53030" }}>*</span>
                  </label>
                  <input
                    id="pid" type="text" required
                    value={participantId}
                    onChange={e => { setParticipantId(e.target.value); setIdError(null); setCancelNotice(null); }}
                    onBlur={() => setIdTouched(true)}
                    placeholder="Enter Participant ID from proctor"
                    aria-invalid={showIdError ? "true" : "false"}
                    style={inputStyle}
                  />
                  {showIdError && (
                    <p style={{ margin: "6px 0 0", fontSize: 12, color: "#c53030" }}>
                      {idErrorText}
                    </p>
                  )}
                </div>

                {/* Device Dropdowns */}
                <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 12, marginBottom: 20 }}>
                  <div>
                    <label htmlFor="cam-sel" style={{ display: "block", fontSize: 13, fontWeight: 600, color: "#4a5568", marginBottom: 6 }}>Webcam</label>
                    <select id="cam-sel" value={selectedVideoId} onChange={e => setSelectedVideoId(e.target.value)} style={selectStyle}>
                      {proctoring.videoDevices.length === 0
                        ? <option value="">No webcam detected</option>
                        : proctoring.videoDevices.map(d => <option key={d.deviceId} value={d.deviceId}>{d.label}</option>)}
                    </select>
                  </div>
                  <div>
                    <label htmlFor="mic-sel" style={{ display: "block", fontSize: 13, fontWeight: 600, color: "#4a5568", marginBottom: 6 }}>Microphone</label>
                    <select id="mic-sel" value={selectedAudioId} onChange={e => setSelectedAudioId(e.target.value)} style={selectStyle}>
                      {proctoring.audioDevices.length === 0
                        ? <option value="">No microphone detected</option>
                        : proctoring.audioDevices.map(d => <option key={d.deviceId} value={d.deviceId}>{d.label}</option>)}
                    </select>
                  </div>
                </div>

                {/* System Check (only Participant Detection, Clean Desk Area, Proctoring Server, Monitor / Display) */}
                <div style={{ marginBottom: 20 }}>
                  <p style={{ margin: "0 0 4px", fontSize: 13, fontWeight: 600, color: "#4a5568" }}>System Check</p>
                  <div style={{ border: "1px solid #e2e8f0", borderRadius: 6, padding: "0 12px" }}>
                    <StatusRow
                      label="Participant Detection"
                      ok={proctoring.faceCount === 1 && proctoring.personCount <= 1}
                      okText="1 Participant Detected"
                      failText={proctoring.faceCount > 1 || proctoring.personCount > 1 ? "Multiple people detected" : "Face not detected yet"}
                      pending={!proctoring.modelReady || (proctoring.cameraReady && proctoring.faceCount === 0 && proctoring.personCount === 0)}
                      pendingText={!proctoring.modelReady ? "Initializing..." : "Detecting face..."}
                    />
                    <StatusRow
                      label="Clean Desk Area"
                      ok={isAreaClean}
                      okText="No phone / book / extra screen"
                      failText={[
                        proctoring.phoneCount > 0 && "phone",
                        proctoring.bookCount > 0 && "book",
                        proctoring.screenCount > 0 && "extra screen",
                      ].filter(Boolean).join(", ") + " visible — remove from view"}
                      pending={!proctoring.modelReady && !proctoring.modelError}
                      pendingText="Checking..."
                    />
                    <StatusRow
                      label="Proctoring Server"
                      ok={serverOnline === true}
                      okText="Connected"
                      failText={`Disconnected (${SERVER_URL})`}
                      pending={serverOnline === null}
                      pendingText="Connecting..."
                    />
                    <StatusRow
                      label="Monitor / Display"
                      ok={isSingleDisplay}
                      okText="1 Display (Compliant)"
                      failText={`${monitorCount} displays detected — disconnect extra monitor`}
                    />
                  </div>
                </div>

                {isVersionOutdated && (
                  <div role="alert" style={{ background: "#fff5f5", border: "1px solid #feb2b2", borderRadius: 6, padding: "10px 14px", marginBottom: 16, fontSize: 13, color: "#c53030" }}>
                    <strong>Outdated Client Version:</strong> This app build (<code>v{APP_VERSION}</code>) is rejected by the server. Latest required build is <code>v{requiredVersion}</code>. Please update to the latest <code>SecureExam-Proctor.exe</code>.
                  </div>
                )}

                {cancelNotice && (
                  <div style={{ background: "#ebf8ff", border: "1px solid #bee3f8", borderRadius: 6, padding: "10px 14px", marginBottom: 16, fontSize: 13, color: "#2c5282" }}>
                    {cancelNotice}
                  </div>
                )}

                {startError && (
                  <div style={{ background: "#fff5f5", border: "1px solid #fed7d7", borderRadius: 6, padding: "10px 14px", marginBottom: 16, fontSize: 13, color: "#c53030" }}>
                    {startError}
                  </div>
                )}

                <button
                  type="submit"
                  disabled={!canStart}
                  style={{
                    width: "100%", padding: "12px", borderRadius: 6, border: "none",
                    background: canStart ? "#2b6cb0" : "#cbd5e0",
                    color: canStart ? "#fff" : "#718096",
                    fontSize: 15, fontWeight: 600, cursor: canStart ? "pointer" : "not-allowed",
                    transition: "background 0.15s",
                  }}
                >
                  {starting ? "Verifying ID..." : "Start Exam →"}
                </button>
              </form>
            </div>
          </div>

          {/* Right Panel — Webcam */}
          <div style={{ display: "flex", flexDirection: "column", gap: 16 }}>
            <div style={{ background: "#fff", borderRadius: 8, border: "1px solid #e2e8f0", overflow: "hidden", flex: 1 }}>
              <div style={{ padding: "14px 20px", borderBottom: "1px solid #e2e8f0", background: "#f7fafc", display: "flex", alignItems: "center", justifyContent: "space-between" }}>
                <span style={{ fontSize: 14, fontWeight: 600, color: "#4a5568" }}>Camera Preview</span>
                <span style={{
                  fontSize: 12, fontWeight: 600, padding: "3px 10px", borderRadius: 20,
                  background: isFaceValid ? "#c6f6d5" : "#fefcbf",
                  color: isFaceValid ? "#276749" : "#744210",
                }}>
                  {isFaceValid ? "● Ready" : "● Waiting"}
                </span>
              </div>
              <div style={{ position: "relative", aspectRatio: "4/3", background: "#1a202c", display: "flex", alignItems: "center", justifyContent: "center" }}>
                <video ref={videoRef} muted playsInline style={{ width: "100%", height: "100%", objectFit: "cover", transform: "scaleX(-1)" }} />
                {!proctoring.cameraReady && (
                  <div style={{ position: "absolute", inset: 0, display: "flex", flexDirection: "column", alignItems: "center", justifyContent: "center", color: "#a0aec0" }}>
                    <span style={{ fontSize: 36, marginBottom: 8 }}>📷</span>
                    <span style={{ fontSize: 13 }}>{proctoring.cameraError ?? "Requesting camera permission..."}</span>
                  </div>
                )}
              </div>
              {/* Mic level */}
              <div style={{ padding: "12px 16px", borderTop: "1px solid #e2e8f0" }}>
                <div style={{ display: "flex", justifyContent: "space-between", fontSize: 12, color: "#718096", marginBottom: 6 }}>
                  <span>🎙 Microphone Level</span>
                  <span style={{ color: proctoring.micReady ? "#276749" : "#c53030" }}>
                    {proctoring.micReady ? "Active" : "Inactive"}
                  </span>
                </div>
                <div style={{ height: 6, background: "#e2e8f0", borderRadius: 4, overflow: "hidden" }}>
                  <div style={{ height: "100%", width: `${Math.round(proctoring.audioLevel * 100)}%`, background: "#38a169", transition: "width 80ms linear", borderRadius: 4 }} />
                </div>
              </div>
            </div>

            <div style={{ background: "#fffbeb", border: "1px solid #f6e05e", borderRadius: 8, padding: "14px 16px", fontSize: 13, color: "#744210", lineHeight: 1.6 }}>
              <strong>Notice:</strong> Ensure your room is well-lit and your face is clearly visible on camera. Only one participant is permitted in view. Use your <strong>mouse</strong> to answer questions, as the keyboard will be fully locked during the exam.
            </div>
          </div>
        </div>
      </div>

      <footer style={{ padding: "12px 40px", borderTop: "1px solid #e2e8f0", background: "#fff", display: "flex", justifyContent: "space-between", fontSize: 12, color: "#a0aec0" }}>
        <span>© 2024 Trainocate. All rights reserved.</span>
        <span>SecureExam Proctor v{APP_VERSION} — Powered by Tauri &amp; MediaPipe AI</span>
      </footer>

      {/* Exam Information & Confirmation Popup */}
      <dialog
        ref={confirmDialogRef}
        aria-labelledby="exam-confirm-title"
        onCancel={e => e.preventDefault()}
        style={{ width: "100%", maxWidth: 500, borderRadius: 10, border: "none", padding: 0, boxShadow: "0 20px 60px rgba(0,0,0,0.3)" }}
      >
        {pendingSession && (
          <div style={{ overflow: "hidden" }}>
            <div style={{ padding: "20px 24px", background: "#1a365d", color: "#fff" }}>
              <h2 id="exam-confirm-title" style={{ margin: 0, fontSize: 18, fontWeight: 700 }}>
                {cancellingMode ? "Cancel Exam" : "Exam Information & Confirmation"}
              </h2>
              <p style={{ margin: "4px 0 0", fontSize: 13, color: "#90cdf4" }}>
                {pendingSession.exam.topic}
              </p>
            </div>

            <div style={{ padding: "24px" }}>
              {!cancellingMode ? (
                <>
                  <div style={{ background: "#ebf8ff", border: "1px solid #bee3f8", borderRadius: 8, padding: "14px 16px", marginBottom: 16 }}>
                    <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: "10px 16px", fontSize: 13 }}>
                      <div>
                        <span style={{ color: "#718096" }}>Participant:</span>{" "}
                        <strong style={{ color: "#2d3748" }}>
                          {pendingSession.participant.participant_id}
                          {pendingSession.participant.name ? ` (${pendingSession.participant.name})` : ""}
                        </strong>
                      </div>
                      <div>
                        <span style={{ color: "#718096" }}>Duration:</span>{" "}
                        <strong style={{ color: "#2d3748" }}>{Math.round(pendingSession.exam.duration_seconds / 60)} Minutes</strong>
                      </div>
                      <div>
                        <span style={{ color: "#718096" }}>Questions:</span>{" "}
                        <strong style={{ color: "#2d3748" }}>{pendingSession.exam.total_questions} Questions</strong>
                      </div>
                      <div>
                        <span style={{ color: "#718096" }}>Type:</span>{" "}
                        <strong style={{ color: "#2d3748" }}>Multiple Choice</strong>
                      </div>
                      <div>
                        <span style={{ color: "#718096" }}>Passing Grade:</span>{" "}
                        <strong style={{ color: "#2d3748" }}>{pendingSession.exam.passing_grade}%</strong>
                      </div>
                      <div>
                        <span style={{ color: "#718096" }}>Keyboard:</span>{" "}
                        <strong style={{ color: "#c53030" }}>Fully Locked</strong>
                      </div>
                    </div>
                  </div>

                  <p style={{ margin: "0 0 20px", fontSize: 13, color: "#4a5568", lineHeight: 1.6 }}>
                    Once you click <strong>Yes</strong>, the exam timer will start immediately and your system will enter fullscreen lockdown mode. Do you want to proceed?
                  </p>

                  <div style={{ display: "flex", justifyContent: "flex-end", gap: 10 }}>
                    <button
                      type="button"
                      disabled={modalBusy}
                      onClick={() => { setCancellingMode(true); setCancelError(null); }}
                      style={{
                        padding: "10px 20px", borderRadius: 6, border: "1px solid #cbd5e0",
                        background: "#fff", color: "#4a5568", fontSize: 14, fontWeight: 600,
                        cursor: modalBusy ? "not-allowed" : "pointer",
                      }}
                    >
                      Cancel
                    </button>
                    <button
                      type="button"
                      disabled={modalBusy}
                      onClick={() => void handleConfirmYes()}
                      style={{
                        padding: "10px 24px", borderRadius: 6, border: "none",
                        background: "#2b6cb0", color: "#fff", fontSize: 14, fontWeight: 600,
                        cursor: modalBusy ? "not-allowed" : "pointer",
                      }}
                    >
                      {modalBusy ? "Starting..." : "Yes"}
                    </button>
                  </div>
                </>
              ) : (
                <>
                  <p style={{ margin: "0 0 12px", fontSize: 13, color: "#4a5568", lineHeight: 1.5 }}>
                    Please provide your reason for cancelling the exam. This information will be recorded on the proctoring server.
                  </p>
                  <label htmlFor="cancel-reason" style={{ display: "block", fontSize: 13, fontWeight: 600, color: "#4a5568", marginBottom: 6 }}>
                    Cancellation Reason <span style={{ color: "#c53030" }}>*</span>
                  </label>
                  <textarea
                    id="cancel-reason"
                    rows={3}
                    value={cancelReason}
                    onChange={e => { setCancelReason(e.target.value); setCancelError(null); }}
                    placeholder="Enter your reason for cancelling..."
                    style={{
                      width: "100%", padding: "10px 12px", fontSize: 14, borderRadius: 6,
                      border: "1px solid #cbd5e0", boxSizing: "border-box", resize: "vertical",
                      fontFamily: "inherit", marginBottom: 10,
                    }}
                  />
                  {cancelError && (
                    <div style={{ background: "#fff5f5", border: "1px solid #fed7d7", borderRadius: 6, padding: "8px 12px", marginBottom: 14, fontSize: 12, color: "#c53030" }}>
                      {cancelError}
                    </div>
                  )}
                  <div style={{ display: "flex", justifyContent: "flex-end", gap: 10, marginTop: 6 }}>
                    <button
                      type="button"
                      disabled={modalBusy}
                      onClick={() => { setCancellingMode(false); setCancelError(null); }}
                      style={{
                        padding: "10px 18px", borderRadius: 6, border: "1px solid #cbd5e0",
                        background: "#fff", color: "#4a5568", fontSize: 14, fontWeight: 500,
                        cursor: modalBusy ? "not-allowed" : "pointer",
                      }}
                    >
                      Back
                    </button>
                    <button
                      type="button"
                      disabled={modalBusy}
                      onClick={() => void handleConfirmCancel()}
                      style={{
                        padding: "10px 20px", borderRadius: 6, border: "none",
                        background: "#c53030", color: "#fff", fontSize: 14, fontWeight: 600,
                        cursor: modalBusy ? "not-allowed" : "pointer",
                      }}
                    >
                      {modalBusy ? "Submitting..." : "Submit Cancellation"}
                    </button>
                  </div>
                </>
              )}
            </div>
          </div>
        )}
      </dialog>
    </div>
  );
}
