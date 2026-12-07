/**
 * HTTP client for the local proctoring server (server/main.py).
 * - Violation events are sent real-time (multipart JSON + JPEG) with exponential backoff.
 * - Unreachable requests queue into localStorage and flush with exponential backoff + jitter.
 */
import type { ProctoringConfig } from "../proctoring/rules";
import type { ExamQuestion, ExamResult, ExamSession, OptionKey, ProctoringEventRecord } from "../types/exam";
import { APP_VERSION } from "../version";

export const SERVER_URL = (import.meta.env.VITE_PROCTOR_SERVER_URL ?? "http://127.0.0.1:8000").replace(/\/$/, "");

const QUEUE_KEY = "proctor_event_queue";
let authToken: string | null = null;

export interface EventResponse {
  event_id: number;
  duplicate: boolean;
  action: "continue" | "warn" | "terminate";
  status: string;
  warnings_count: number;
  max_warnings: number;
  termination_reason: string | null;
}

export interface HeartbeatResponse {
  status: string;
  action: "continue" | "terminate";
  termination_reason: string | null;
  warnings_count: number;
}

interface QueuedEvent {
  record: ProctoringEventRecord;
  photo: string; // data URL
}

const queueBackoff = {
  attempts: 0,
  nextRetryAt: 0,
};

/** Server error (4xx/5xx), distinct from network/timeout failure. */
export class ServerError extends Error {
  constructor(message: string, public status: number) {
    super(message);
  }
}

function isRetryableError(err: unknown): boolean {
  if (err instanceof ServerError) {
    return err.status >= 500 || err.status === 429;
  }
  return true;
}

function backoffDelayMs(attemptIndex: number, baseMs: number, maxMs: number): number {
  const exp = Math.min(maxMs, baseMs * Math.pow(2, attemptIndex));
  const jitter = Math.floor(Math.random() * Math.min(500, exp * 0.25));
  return exp + jitter;
}

async function retryWithBackoff<T>(
  fn: () => Promise<T>,
  opts: { maxAttempts?: number; baseDelayMs?: number; maxDelayMs?: number } = {},
): Promise<T> {
  const maxAttempts = opts.maxAttempts ?? 3;
  const baseDelayMs = opts.baseDelayMs ?? 1000;
  const maxDelayMs = opts.maxDelayMs ?? 15000;

  let lastErr: unknown;
  for (let attempt = 0; attempt < maxAttempts; attempt++) {
    try {
      return await fn();
    } catch (err) {
      lastErr = err;
      if (!isRetryableError(err) || attempt === maxAttempts - 1) throw err;
      await new Promise((r) => window.setTimeout(r, backoffDelayMs(attempt, baseDelayMs, maxDelayMs)));
    }
  }
  throw lastErr;
}

async function request<T>(path: string, init: RequestInit = {}, timeoutMs = 10000): Promise<T> {
  const ctrl = new AbortController();
  const timer = window.setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const headers = new Headers(init.headers);
    headers.set("X-Client-Version", APP_VERSION);
    if (authToken) headers.set("Authorization", `Bearer ${authToken}`);
    const res = await fetch(`${SERVER_URL}${path}`, { ...init, headers, signal: ctrl.signal });
    if (!res.ok) {
      let detail = `HTTP ${res.status}`;
      try {
        const body = await res.json();
        if (typeof body?.detail === "string") detail = body.detail;
      } catch {
        // response is not JSON
      }
      throw new ServerError(detail, res.status);
    }
    return (await res.json()) as T;
  } finally {
    window.clearTimeout(timer);
  }
}

export function setAuthToken(token: string | null) {
  authToken = token;
  if (!token) {
    queueBackoff.attempts = 0;
    queueBackoff.nextRetryAt = 0;
  }
}

export async function checkServerHealth(): Promise<{ online: boolean; requiredClientVersion: string | null }> {
  try {
    const res = await request<{ ok: boolean; required_client_version?: string }>("/api/health", {}, 4000);
    return { online: Boolean(res?.ok), requiredClientVersion: res?.required_client_version ?? null };
  } catch {
    return { online: false, requiredClientVersion: null };
  }
}

export async function checkServer(): Promise<boolean> {
  const { online } = await checkServerHealth();
  return online;
}

export function fetchProctoringConfig(): Promise<ProctoringConfig> {
  return retryWithBackoff(
    () => request<ProctoringConfig>("/api/proctoring/config", {}, 5000),
    { maxAttempts: 2, baseDelayMs: 500, maxDelayMs: 2000 },
  );
}

export async function verifyParticipant(participantId: string): Promise<ExamSession> {
  try {
    return await retryWithBackoff(
      () =>
        request<ExamSession>(
          "/api/auth/verify",
          {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              participant_id: participantId,
              client_info: {
                client_version: APP_VERSION,
                user_agent: navigator.userAgent,
                screen: `${window.screen.width}x${window.screen.height}`,
                language: navigator.language,
              },
            }),
          },
          10000,
        ),
      { maxAttempts: 2, baseDelayMs: 800, maxDelayMs: 3000 },
    );
  } catch (err) {
    if (err instanceof ServerError) throw err;
    throw new Error(`Unable to reach proctoring server (${SERVER_URL}). Please contact the proctor.`);
  }
}

export function fetchQuestions(): Promise<ExamQuestion[]> {
  return retryWithBackoff(() => request<ExamQuestion[]>("/api/session/questions", {}, 10000));
}

export function cancelSession(reason: string): Promise<{ ok: boolean; status: string }> {
  return retryWithBackoff(
    () =>
      request<{ ok: boolean; status: string }>(
        "/api/session/cancel",
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ reason }),
        },
        8000,
      ),
    { maxAttempts: 2, baseDelayMs: 600, maxDelayMs: 2000 },
  );
}

function dataUrlToBlob(dataUrl: string): Blob | null {
  const match = /^data:([^;]+);base64,(.*)$/.exec(dataUrl);
  if (!match) return null;
  const bytes = atob(match[2]);
  const arr = new Uint8Array(bytes.length);
  for (let i = 0; i < bytes.length; i++) arr[i] = bytes.charCodeAt(i);
  return new Blob([arr], { type: match[1] });
}

async function postEvent(record: ProctoringEventRecord, photo: string): Promise<EventResponse> {
  const form = new FormData();
  form.append("meta", JSON.stringify(record));
  const blob = photo ? dataUrlToBlob(photo) : null;
  if (blob) form.append("photo", blob, `${record.type.toLowerCase()}.jpg`);
  return request<EventResponse>("/api/session/events", { method: "POST", body: form }, 20000);
}

function readQueue(): QueuedEvent[] {
  try {
    return JSON.parse(localStorage.getItem(QUEUE_KEY) ?? "[]") as QueuedEvent[];
  } catch {
    return [];
  }
}

function writeQueue(queue: QueuedEvent[]) {
  try {
    localStorage.setItem(QUEUE_KEY, JSON.stringify(queue));
  } catch {
    localStorage.setItem(QUEUE_KEY, JSON.stringify(queue.map((q) => ({ ...q, photo: "" }))));
  }
}

/** Send event with short exponential backoff; queue to localStorage if server remains unreachable. */
export async function reportEvent(record: ProctoringEventRecord, photo: string): Promise<EventResponse | null> {
  try {
    const res = await retryWithBackoff(() => postEvent(record, photo), {
      maxAttempts: 2,
      baseDelayMs: 600,
      maxDelayMs: 2000,
    });
    queueBackoff.attempts = 0;
    queueBackoff.nextRetryAt = 0;
    return res;
  } catch (err) {
    if (err instanceof ServerError && err.status < 500) throw err;
    writeQueue([...readQueue(), { record, photo }]);
    return null;
  }
}

/** Flush queued offline events using exponential backoff + jitter so unreachable servers aren't flooded. */
export async function flushEventQueue(opts: { force?: boolean } = {}): Promise<EventResponse | null> {
  let queue = readQueue();
  if (!queue.length) {
    queueBackoff.attempts = 0;
    queueBackoff.nextRetryAt = 0;
    return null;
  }
  if (!opts.force && Date.now() < queueBackoff.nextRetryAt) {
    return null;
  }

  let last: EventResponse | null = null;
  while (queue.length) {
    try {
      last = await postEvent(queue[0].record, queue[0].photo);
      queueBackoff.attempts = 0;
      queueBackoff.nextRetryAt = 0;
    } catch (err) {
      if (isRetryableError(err)) {
        queueBackoff.attempts = Math.min(queueBackoff.attempts + 1, 6);
        queueBackoff.nextRetryAt = Date.now() + backoffDelayMs(queueBackoff.attempts - 1, 1000, 30000);
        break;
      }
      // Permanent 4xx rejection: drop malformed item so queue doesn't stall
    }
    queue = queue.slice(1);
    writeQueue(queue);
  }
  return last;
}

export function pendingEventCount(): number {
  return readQueue().length;
}

export function sendHeartbeat(): Promise<HeartbeatResponse> {
  return request<HeartbeatResponse>("/api/session/heartbeat", { method: "POST" }, 10000);
}

export function submitExam(
  answers: Record<string, OptionKey | null>,
  clientTermination: { type: string; reason: string } | null,
): Promise<ExamResult> {
  return retryWithBackoff(
    () =>
      request<ExamResult>(
        "/api/session/submit",
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            answers,
            client_termination_type: clientTermination?.type ?? null,
            client_termination_reason: clientTermination?.reason ?? null,
          }),
        },
        25000,
      ),
    { maxAttempts: 4, baseDelayMs: 1000, maxDelayMs: 12000 },
  );
}

export function newEventId(): string {
  return typeof crypto !== "undefined" && "randomUUID" in crypto
    ? crypto.randomUUID()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`;
}
