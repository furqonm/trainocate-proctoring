import type { ExamOutcome } from "../types/exam";

interface ResultSummaryScreenProps {
  outcome: ExamOutcome;
  onEndAndUnlock: () => Promise<void>;
}

const card: React.CSSProperties = { background: "#fff", border: "1px solid #e2e8f0", borderRadius: 8 };
const cardHead: React.CSSProperties = { padding: "16px 20px", borderBottom: "1px solid #e2e8f0" };
const h3: React.CSSProperties = { margin: 0, fontSize: 14, fontWeight: 700, color: "#2d3748" };

function Row({ label, value, color }: { label: string; value: React.ReactNode; color?: string }) {
  return (
    <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", paddingBottom: 12, borderBottom: "1px solid #f7fafc" }}>
      <span style={{ fontSize: 14, color: "#4a5568" }}>{label}</span>
      <span style={{ fontSize: 16, fontWeight: 700, color: color ?? "#2d3748" }}>{value}</span>
    </div>
  );
}

function Shell({ children }: { children: React.ReactNode }) {
  return (
    <div style={{ minHeight: "100vh", background: "#f4f6f9", fontFamily: "Inter, system-ui, sans-serif", display: "flex", flexDirection: "column" }}>
      <header style={{ background: "#1a365d", color: "#fff", padding: "0 40px", height: 56, display: "flex", alignItems: "center", justifyContent: "space-between" }}>
        <div style={{ display: "flex", alignItems: "center", gap: 12 }}>
          <div style={{ width: 28, height: 28, background: "#fff", borderRadius: 4, display: "flex", alignItems: "center", justifyContent: "center" }}>
            <span style={{ color: "#1a365d", fontWeight: 700, fontSize: 13 }}>T</span>
          </div>
          <span style={{ fontWeight: 600, fontSize: 15 }}>Trainocate Secure Exam</span>
        </div>
        <span style={{ fontSize: 13, color: "#90cdf4" }}>Exam Results</span>
      </header>
      <main style={{ flex: 1, padding: "32px 40px", maxWidth: 980, margin: "0 auto", width: "100%", boxSizing: "border-box" }}>{children}</main>
      <footer style={{ padding: "12px 40px", borderTop: "1px solid #e2e8f0", background: "#fff", display: "flex", justifyContent: "space-between", fontSize: 12, color: "#a0aec0" }}>
        <span>© Trainocate. All rights reserved.</span>
        <span>SecureExam Proctor v0.2.0</span>
      </footer>
    </div>
  );
}

function CloseButton({ onClick }: { onClick: () => Promise<void> }) {
  return (
    <div style={{ display: "flex", justifyContent: "flex-end" }}>
      <button
        type="button"
        onClick={() => void onClick()}
        style={{ padding: "12px 32px", borderRadius: 6, border: "none", background: "#2d3748", color: "#fff", fontSize: 15, fontWeight: 600, cursor: "pointer" }}
      >
        Close Exam
      </button>
    </div>
  );
}

export function ResultSummaryScreen({ outcome, onEndAndUnlock }: ResultSummaryScreenProps) {
  // Submit gagal: jawaban & log tersimpan lokal, hasil menunggu server
  if (outcome.kind === "pending") {
    const { submission, savedPath, error } = outcome;
    return (
      <Shell>
        <div style={{ background: "#fffbeb", border: "1px solid #f6e05e", borderLeft: "4px solid #d69e2e", borderRadius: 8, padding: "20px 24px", marginBottom: 24 }}>
          <div style={{ fontSize: 18, fontWeight: 700, color: "#7b6002" }}>Answers Not Yet Submitted to Server</div>
          <div style={{ fontSize: 14, color: "#744210", marginTop: 6, lineHeight: 1.6 }}>
            Unable to reach the proctoring server ({error}). Your answers and violation logs have been saved locally on this device.
            Do not close the application until the proctor arrives.
          </div>
          {submission.termination_reason && (
            <div style={{ fontSize: 13, color: "#c53030", marginTop: 8 }}>Exam terminated: {submission.termination_reason}</div>
          )}
        </div>
        {savedPath && (
          <div style={{ background: "#ebf8ff", border: "1px solid #bee3f8", borderRadius: 8, padding: "12px 16px", marginBottom: 24, fontSize: 13, color: "#2c5282" }}>
            📄 Local backup saved at: <code style={{ wordBreak: "break-all" }}>{savedPath}</code>
          </div>
        )}
        <CloseButton onClick={onEndAndUnlock} />
      </Shell>
    );
  }

  const { result } = outcome;
  const { summary } = result;
  const isFailed = result.exam_status === "FAIL";
  const passed = result.passed;
  const accent = isFailed ? "#e53e3e" : passed ? "#38a169" : "#d69e2e";

  return (
    <Shell>
      {/* Status */}
      <div style={{
        background: isFailed ? "#fff5f5" : passed ? "#f0fff4" : "#fffff0",
        border: `1px solid ${isFailed ? "#fed7d7" : passed ? "#c6f6d5" : "#fefcbf"}`,
        borderLeft: `4px solid ${accent}`, borderRadius: 8, padding: "20px 24px", marginBottom: 24,
        display: "flex", alignItems: "center", justifyContent: "space-between",
      }}>
        <div>
          <div style={{ fontSize: 18, fontWeight: 700, color: isFailed ? "#c53030" : passed ? "#276749" : "#7b6002" }}>
            {isFailed ? "FAIL — Exam Terminated Due to Violation" : passed ? "PASSED" : "FAIL — Score Below Passing Grade"}
          </div>
          <div style={{ fontSize: 14, color: "#718096", marginTop: 4 }}>
            {isFailed ? (result.termination_reason ?? "A proctoring violation occurred.") : `${result.exam_topic} · Participant: ${result.participant_id}`}
          </div>
        </div>
        <div style={{ textAlign: "right" }}>
          <div style={{ fontSize: 42, fontWeight: 800, color: accent }}>{isFailed ? "FAIL" : `${summary.score_percentage}%`}</div>
          {isFailed && <div style={{ fontSize: 12, color: "#a0aec0" }}>Score: {summary.score_percentage}%</div>}
        </div>
      </div>

      <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 20, marginBottom: 24 }}>
        {/* Nilai (dihitung server) */}
        <div style={card}>
          <div style={cardHead}><h3 style={h3}>Score Summary</h3></div>
          <div style={{ padding: 20, display: "grid", gridTemplateColumns: "1fr 1fr", gap: 16 }}>
            {[
              { label: "Total Questions", value: summary.total_questions, color: "#4a5568" },
              { label: "Correct Answers", value: summary.correct_count, color: "#276749" },
              { label: "Wrong / Blank", value: summary.wrong_count, color: "#c53030" },
              { label: "Passing Grade", value: `${summary.passing_grade}%`, color: "#2b6cb0" },
            ].map((item) => (
              <div key={item.label} style={{ textAlign: "center", padding: 12, background: "#f7fafc", borderRadius: 6 }}>
                <div style={{ fontSize: 24, fontWeight: 700, color: item.color }}>{item.value}</div>
                <div style={{ fontSize: 12, color: "#718096", marginTop: 4 }}>{item.label}</div>
              </div>
            ))}
          </div>
        </div>

        {/* Proctoring */}
        <div style={card}>
          <div style={cardHead}><h3 style={h3}>Proctoring Report</h3></div>
          <div style={{ padding: 20, display: "flex", flexDirection: "column", gap: 12 }}>
            <Row label="Total Warnings" value={result.warnings_count} color={result.warnings_count > 0 ? "#b7791f" : "#276749"} />
            <Row label="Events Recorded on Server" value={result.event_count} />
            <Row label="Exam Status" value={isFailed ? "TERMINATED" : passed ? "PASSED" : "FAILED"} color={isFailed || !passed ? "#c53030" : "#276749"} />
          </div>
        </div>
      </div>

      <CloseButton onClick={onEndAndUnlock} />
    </Shell>
  );
}
