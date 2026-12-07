import type { EventType, ProctoringConfig, Severity } from "../proctoring/rules";

export type OptionKey = "A" | "B" | "C" | "D";

/** Question from server — without answer key; optionMap maps shuffled display key -> server key. */
export interface ExamQuestion {
  id: number;
  question: string;
  options: Record<OptionKey, string>;
  optionMap?: Record<OptionKey, OptionKey>;
}

export type ExamStage = "login" | "exam" | "summary";

export interface SelectedDevices {
  videoDeviceId: string;
  audioDeviceId: string;
}

export interface ExamPolicy {
  max_warnings: number;
  severity_by_type: Partial<Record<EventType, Severity>>;
}

/** Respons POST /api/auth/verify */
export interface ExamSession {
  session_id: string;
  token: string;
  participant: { participant_id: string; name: string; exam_code: string };
  exam: { topic: string; duration_seconds: number; total_questions: number; passing_grade: number };
  policy: ExamPolicy;
  proctoring_config?: ProctoringConfig;
  heartbeat_interval_seconds: number;
}

/** Event pelanggaran yang tercatat di client (untuk UI & cadangan lokal). */
export interface ProctoringEventRecord {
  client_event_id: string;
  client_timestamp: string;
  type: EventType;
  severity: Severity;
  reason: string;
  confidence: number | null;
  details?: Record<string, unknown>;
}

/** POST /api/session/submit response — score summary only (answer breakdown hidden). */
export interface ExamResult {
  session_id: string;
  participant_id: string;
  exam_topic: string;
  exam_status: "COMPLETED" | "FAIL";
  passed: boolean;
  termination_type: string | null;
  termination_reason: string | null;
  warnings_count: number;
  event_count: number;
  submitted_at: string;
  summary: {
    total_questions: number;
    correct_count: number;
    wrong_count: number;
    score_percentage: number;
    passing_grade: number;
  };
}

/** Disimpan lokal jika submit ke server gagal, agar bisa dikirim ulang pengawas. */
export interface PendingSubmission {
  session_id: string;
  participant_id: string;
  answers: Record<string, OptionKey | null>;
  termination_type: string | null;
  termination_reason: string | null;
  warnings_count: number;
  events: ProctoringEventRecord[];
  saved_at: string;
}

export type ExamOutcome =
  | { kind: "result"; result: ExamResult }
  | { kind: "pending"; submission: PendingSubmission; savedPath: string | null; error: string };
