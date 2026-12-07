/**
 * Aturan proctoring yang diport dari AI-Proctoring (Python) ke client:
 * - threshold objek per kelas + filter luas person (config.py / detector.py)
 * - heuristik pose: tangan dekat wajah, angkat tangan, berdiri (pose_rules.py)
 * - sliding window + minimal kemunculan + konfirmasi instan + cooldown (tracker.py)
 *
 * File ini murni (tanpa React / MediaPipe) agar mudah dites.
 */

// ==================== Jenis event & severity default ====================
export type EventType =
  | "MULTIPLE_PEOPLE"
  | "NO_PERSON"
  | "CELL_PHONE"
  | "BOOK"
  | "EXTRA_SCREEN"
  | "HEAD_TURN"
  | "HEAD_TILT"
  | "EYE_GLANCE"
  | "HAND_NEAR_FACE"
  | "SPEAKING"
  | "STANDING"
  | "HAND_RAISED"
  | "WINDOW_FOCUS_LOST"
  | "MULTIPLE_DISPLAYS"
  | "REPEATED_WARNINGS"
  | "PROCTOR_TERMINATED";

export type Severity = "SEVERE" | "WARNING" | "INFO";

/** Cadangan jika server belum mengirim kebijakan. Server tetap sumber kebenaran. */
export const DEFAULT_SEVERITY: Partial<Record<EventType, Severity>> = {
  MULTIPLE_PEOPLE: "SEVERE",
  NO_PERSON: "SEVERE",
  CELL_PHONE: "SEVERE",
  BOOK: "SEVERE",
  WINDOW_FOCUS_LOST: "SEVERE",
  MULTIPLE_DISPLAYS: "SEVERE",
  PROCTOR_TERMINATED: "SEVERE",
  EXTRA_SCREEN: "WARNING",
  HEAD_TURN: "WARNING",
  HEAD_TILT: "WARNING",
  EYE_GLANCE: "WARNING",
  HAND_NEAR_FACE: "WARNING",
  SPEAKING: "WARNING",
  STANDING: "WARNING",
  HAND_RAISED: "INFO",
};

// ==================== Parameter (sama dengan AI-Proctoring/config.py) ====================
/** Inferensi & tracker dikunci di 2 FPS seperti AI-Proctoring. */
export const SAMPLE_INTERVAL_MS = 500;
export const SLIDING_WINDOW_MS = 5000;
export const COOLDOWN_MS = 10_000;
export const MIN_OCCURRENCES_DEFAULT = 3;

export const MIN_OCCURRENCES_BY_TYPE: Partial<Record<EventType, number>> = {
  CELL_PHONE: 2, // HP lebih sensitif: 2x dalam 5 detik
  HAND_RAISED: 2,
  HAND_NEAR_FACE: 4, // menopang dagu sebentar tidak langsung dihitung
  NO_PERSON: 6, // ~3 detik tidak terlihat
};

export const INSTANT_CONFIDENCE_BY_TYPE: Partial<Record<EventType, number>> = {
  CELL_PHONE: 0.65, // langsung valid 1 frame jika confidence tinggi
};

/** Threshold confidence per kelas COCO (nama label EfficientDet-Lite0). */
export const OBJECT_CONFIDENCE: Record<string, number> = {
  person: 0.45,
  "cell phone": 0.35,
  book: 0.5,
  tv: 0.55,
  laptop: 0.55,
};
export const OBJECT_CATEGORIES = Object.keys(OBJECT_CONFIDENCE);

/** Person < 5% luas frame diabaikan (poster/foto di dinding). */
export const PERSON_MIN_AREA_RATIO = 0.05;
/** Wajah < 1% luas frame diabaikan (wajah di poster / layar kecil di belakang). */
export const FACE_MIN_AREA_RATIO = 0.01;

/** Arah kepala & lirikan (dari trainocate-proctoring). */
export const HEAD_YAW_THRESHOLD = 0.16;
export const HEAD_PITCH_UP = -0.18;
export const HEAD_PITCH_DOWN = 0.2;
export const EYE_GLANCE_THRESHOLD = 0.62;
export const SPEECH_RMS_THRESHOLD = 0.055;

/** Threshold pose (AI-Proctoring/config.py). */
export const KEYPOINT_MIN_CONFIDENCE = 0.35;
export const HAND_NEAR_FACE_RATIO = 0.45;
export const HAND_RAISE_EYE_OFFSET = 0.12;
export const STANDING_ASPECT_RATIO = 2.05;

// ==================== Filter objek ====================
export interface BoxDetection {
  category: string;
  score: number;
  /** Koordinat piksel pada frame video. */
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ObjectSummary {
  persons: BoxDetection[];
  phones: BoxDetection[];
  books: BoxDetection[];
  screens: BoxDetection[];
  kept: BoxDetection[];
}

export interface ProctoringConfig {
  version: number;
  max_warnings: number;
  heartbeat_interval_seconds: number;
  heartbeat_timeout_seconds: number;
  sample_interval_ms: number;
  sliding_window_ms: number;
  cooldown_ms: number;
  min_occurrences_default: number;
  min_occurrences_by_type: Partial<Record<EventType, number>>;
  instant_confidence_by_type: Partial<Record<EventType, number>>;
  thresholds: {
    head_yaw: number;
    head_pitch_up: number;
    head_pitch_down: number;
    eye_glance: number;
    speech_rms: number;
    hand_near_face_ratio: number;
    hand_raise_eye_offset: number;
    standing_aspect_ratio: number;
    person_min_area_ratio: number;
    face_min_area_ratio: number;
  };
  object_confidence: Record<string, number>;
  severity_by_type: Partial<Record<EventType, Severity>>;
}

export const DEFAULT_PROCTORING_CONFIG: ProctoringConfig = {
  version: 1,
  max_warnings: 3,
  heartbeat_interval_seconds: 5,
  heartbeat_timeout_seconds: 45,
  sample_interval_ms: SAMPLE_INTERVAL_MS,
  sliding_window_ms: SLIDING_WINDOW_MS,
  cooldown_ms: COOLDOWN_MS,
  min_occurrences_default: MIN_OCCURRENCES_DEFAULT,
  min_occurrences_by_type: {
    ...MIN_OCCURRENCES_BY_TYPE,
    HEAD_TURN: 4,
    HEAD_TILT: 4,
    EYE_GLANCE: 5,
  },
  instant_confidence_by_type: { ...INSTANT_CONFIDENCE_BY_TYPE },
  thresholds: {
    head_yaw: 0.18,
    head_pitch_up: -0.20,
    head_pitch_down: 0.22,
    eye_glance: EYE_GLANCE_THRESHOLD,
    speech_rms: SPEECH_RMS_THRESHOLD,
    hand_near_face_ratio: HAND_NEAR_FACE_RATIO,
    hand_raise_eye_offset: HAND_RAISE_EYE_OFFSET,
    standing_aspect_ratio: STANDING_ASPECT_RATIO,
    person_min_area_ratio: PERSON_MIN_AREA_RATIO,
    face_min_area_ratio: FACE_MIN_AREA_RATIO,
  },
  object_confidence: { ...OBJECT_CONFIDENCE },
  severity_by_type: { ...DEFAULT_SEVERITY },
};

/** Terapkan threshold per kelas dan filter luas person (detector.py::_filter_objects/_extract_persons). */
export function filterObjects(
  detections: BoxDetection[],
  frameW: number,
  frameH: number,
  objectConfidence: Record<string, number> = OBJECT_CONFIDENCE,
  personMinAreaRatio: number = PERSON_MIN_AREA_RATIO,
): ObjectSummary {
  const frameArea = Math.max(1, frameW * frameH);
  const kept = detections.filter((d) => {
    const minConf = objectConfidence[d.category];
    if (minConf === undefined || d.score < minConf) return false;
    if (d.category === "person" && (d.width * d.height) / frameArea < personMinAreaRatio) return false;
    return true;
  });
  return {
    persons: kept.filter((d) => d.category === "person"),
    phones: kept.filter((d) => d.category === "cell phone"),
    books: kept.filter((d) => d.category === "book"),
    screens: kept.filter((d) => d.category === "tv" || d.category === "laptop"),
    kept,
  };
}

export function maxScore(list: BoxDetection[]): number | null {
  return list.length ? Math.max(...list.map((d) => d.score)) : null;
}

// ==================== Pose (MediaPipe 33 landmark -> subset COCO) ====================
export interface Kp {
  x: number;
  y: number;
  conf: number;
}

/** Indeks MediaPipe Pose untuk titik yang dipakai aturan AI-Proctoring. */
export const MP = {
  NOSE: 0,
  LEFT_EYE: 2,
  RIGHT_EYE: 5,
  LEFT_EAR: 7,
  RIGHT_EAR: 8,
  LEFT_SHOULDER: 11,
  RIGHT_SHOULDER: 12,
  LEFT_ELBOW: 13,
  RIGHT_ELBOW: 14,
  LEFT_WRIST: 15,
  RIGHT_WRIST: 16,
  LEFT_HIP: 23,
  RIGHT_HIP: 24,
  LEFT_KNEE: 25,
  RIGHT_KNEE: 26,
  LEFT_ANKLE: 27,
  RIGHT_ANKLE: 28,
} as const;

/** Ubah landmark ternormalisasi menjadi piksel; visibility dipakai sebagai confidence. */
export function toPixelKeypoints(
  landmarks: { x: number; y: number; visibility?: number }[],
  frameW: number,
  frameH: number,
): Kp[] {
  return landmarks.map((l) => ({ x: l.x * frameW, y: l.y * frameH, conf: l.visibility ?? 1 }));
}

function kp(kps: Kp[], idx: number, minConf = KEYPOINT_MIN_CONFIDENCE): Kp | null {
  const p = kps[idx];
  if (!p || p.conf < minConf) return null;
  return p;
}

function poseBBox(kps: Kp[]): { x1: number; y1: number; x2: number; y2: number } | null {
  const pts = kps.filter((p) => p.conf >= KEYPOINT_MIN_CONFIDENCE);
  if (pts.length < 3) return null;
  return {
    x1: Math.min(...pts.map((p) => p.x)),
    y1: Math.min(...pts.map((p) => p.y)),
    x2: Math.max(...pts.map((p) => p.x)),
    y2: Math.max(...pts.map((p) => p.y)),
  };
}

/** Lebar bahu dalam piksel (fallback proporsional terhadap bbox) — pose_rules._shoulder_scale. */
export function shoulderScale(kps: Kp[]): number {
  const ls = kp(kps, MP.LEFT_SHOULDER);
  const rs = kp(kps, MP.RIGHT_SHOULDER);
  if (ls && rs) {
    const dist = Math.hypot(ls.x - rs.x, ls.y - rs.y);
    if (dist >= 16) return dist;
  }
  const box = poseBBox(kps);
  const w = box ? Math.max(20, box.x2 - box.x1) : 20;
  return Math.max(20, w * 0.45);
}

/** Tinggi bahu-ke-pinggul (fallback proporsional) — pose_rules._torso_height. */
export function torsoHeight(kps: Kp[]): number {
  const shoulders = [kp(kps, MP.LEFT_SHOULDER), kp(kps, MP.RIGHT_SHOULDER)].filter((p): p is Kp => p !== null);
  const hips = [kp(kps, MP.LEFT_HIP), kp(kps, MP.RIGHT_HIP)].filter((p): p is Kp => p !== null);
  if (shoulders.length && hips.length) {
    const sy = shoulders.reduce((s, p) => s + p.y, 0) / shoulders.length;
    const hy = hips.reduce((s, p) => s + p.y, 0) / hips.length;
    if (hy > sy + 12) return hy - sy;
  }
  const box = poseBBox(kps);
  const h = box ? Math.max(30, box.y2 - box.y1) : 30;
  return Math.max(30, h * 0.48);
}

/** Tangan menempel ke mulut/hidung/telinga (menutup mulut, earpiece, HP di telinga). */
export function checkHandNearFace(kps: Kp[], ratio = HAND_NEAR_FACE_RATIO): { side: string; normDistance: number } | null {
  const targets = [kp(kps, MP.NOSE), kp(kps, MP.LEFT_EAR), kp(kps, MP.RIGHT_EAR)].filter((p): p is Kp => p !== null);
  if (!targets.length) return null;
  const scale = shoulderScale(kps);
  let best: { side: string; normDistance: number } | null = null;

  for (const [side, idx] of [["LEFT", MP.LEFT_WRIST], ["RIGHT", MP.RIGHT_WRIST]] as const) {
    const wrist = kp(kps, idx);
    if (!wrist) continue;
    for (const t of targets) {
      const d = Math.hypot(wrist.x - t.x, wrist.y - t.y) / scale;
      if (d <= ratio && (best === null || d < best.normDistance)) {
        best = { side, normDistance: Math.round(d * 1000) / 1000 };
      }
    }
  }
  return best;
}

/** Tangan diangkat di atas mata (minta bantuan pengawas) — event INFO. */
export function checkHandRaised(kps: Kp[], eyeOffset = HAND_RAISE_EYE_OFFSET): { side: string } | null {
  const refs = [kp(kps, MP.LEFT_EYE), kp(kps, MP.RIGHT_EYE), kp(kps, MP.NOSE)].filter((p): p is Kp => p !== null);
  if (!refs.length) return null;
  const refY = Math.min(...refs.map((p) => p.y));
  const torso = torsoHeight(kps);
  const shoulders = [kp(kps, MP.LEFT_SHOULDER), kp(kps, MP.RIGHT_SHOULDER)].filter((p): p is Kp => p !== null);
  const shoulderY = shoulders.length ? shoulders.reduce((s, p) => s + p.y, 0) / shoulders.length : refY + torso * 0.3;

  for (const [side, w, e] of [
    ["LEFT", MP.LEFT_WRIST, MP.LEFT_ELBOW],
    ["RIGHT", MP.RIGHT_WRIST, MP.RIGHT_ELBOW],
  ] as const) {
    const wrist = kp(kps, w);
    const elbow = kp(kps, e);
    if (!wrist) continue;
    const elbowLifted = elbow === null || elbow.y <= shoulderY + 0.25 * torso;
    if (wrist.y < refY - eyeOffset * torso && elbowLifted) return { side };
  }
  return null;
}

/**
 * Peserta berdiri. Dua sinyal:
 * 1. Port AI-Proctoring: tubuh bawah terlihat + rasio tinggi/lebar besar.
 * 2. Khusus webcam laptop: wajah keluar dari atas frame tapi bahu & pinggul masih terlihat.
 */
export function checkStanding(
  kps: Kp[],
  frameH: number,
  faceVisible: boolean,
  standingAspectRatio: number = STANDING_ASPECT_RATIO,
): { reason: string; aspectRatio?: number } | null {
  const box = poseBBox(kps);
  if (box) {
    const lowerVisible = [MP.LEFT_KNEE, MP.RIGHT_KNEE, MP.LEFT_ANKLE, MP.RIGHT_ANKLE].some((i) => kp(kps, i) !== null);
    const aspect = (box.y2 - box.y1) / Math.max(1, box.x2 - box.x1);
    if (lowerVisible && aspect >= standingAspectRatio) {
      return { reason: "standing_aspect_ratio", aspectRatio: Math.round(aspect * 100) / 100 };
    }
  }

  const hips = [kp(kps, MP.LEFT_HIP), kp(kps, MP.RIGHT_HIP)].filter((p): p is Kp => p !== null);
  const shoulders = [kp(kps, MP.LEFT_SHOULDER), kp(kps, MP.RIGHT_SHOULDER)].filter((p): p is Kp => p !== null);
  if (!faceVisible && hips.length && shoulders.length) {
    const shoulderY = shoulders.reduce((s, p) => s + p.y, 0) / shoulders.length;
    if (shoulderY < frameH * 0.2) return { reason: "torso_visible_head_out_of_frame" };
  }
  return null;
}

// ==================== Wajah (FaceLandmarker) ====================
export interface FacePoint {
  x: number;
  y: number;
}

/** Luas bbox wajah relatif terhadap frame (koordinat ternormalisasi). */
export function faceAreaRatio(landmarks: FacePoint[]): number {
  if (!landmarks.length) return 0;
  const xs = landmarks.map((p) => p.x);
  const ys = landmarks.map((p) => p.y);
  return (Math.max(...xs) - Math.min(...xs)) * (Math.max(...ys) - Math.min(...ys));
}

export function estimateHeadPose(landmarks: FacePoint[]): { yaw: number; pitch: number } {
  const nose = landmarks[1];
  const leftEye = landmarks[33];
  const rightEye = landmarks[263];
  const forehead = landmarks[10];
  const chin = landmarks[152];
  if (!nose || !leftEye || !rightEye || !forehead || !chin) return { yaw: 0, pitch: 0 };

  const eyeMidX = (leftEye.x + rightEye.x) / 2;
  const eyeDist = Math.max(Math.hypot(rightEye.x - leftEye.x, rightEye.y - leftEye.y), 0.001);
  const yaw = (nose.x - eyeMidX) / eyeDist;

  const faceHeight = Math.max(Math.hypot(chin.x - forehead.x, chin.y - forehead.y), 0.001);
  const faceMidY = (forehead.y + chin.y) / 2;
  const pitch = (nose.y - faceMidY) / faceHeight;
  return { yaw, pitch };
}

export function eyeGlanceScore(categories: { categoryName: string; score: number }[]): number {
  const get = (name: string) => categories.find((c) => c.categoryName === name)?.score ?? 0;
  const lookLeft = Math.max(get("eyeLookOutLeft"), get("eyeLookInRight"));
  const lookRight = Math.max(get("eyeLookInLeft"), get("eyeLookOutRight"));
  return Math.max(lookLeft, lookRight);
}

// ==================== Temporal tracker (port tracker.py) ====================
export interface RuleHit {
  confidence: number | null;
  reason: string;
  details?: Record<string, unknown>;
}

export interface ConfirmedEvent extends RuleHit {
  type: EventType;
  occurrences: number;
}

export interface TemporalTracker {
  /** Masukkan hasil satu sampel (2 FPS); kembalikan event yang terkonfirmasi. */
  update(hits: Partial<Record<EventType, RuleHit>>, nowMs: number): ConfirmedEvent[];
  /** Jumlah kemunculan aktif per jenis (untuk UI/debug). */
  counts(): Partial<Record<EventType, number>>;
  reset(): void;
}

export function createTemporalTracker(opts?: {
  windowMs?: number;
  cooldownMs?: number;
  minOccurrences?: number;
  minOccurrencesByType?: Partial<Record<EventType, number>>;
  instantConfidenceByType?: Partial<Record<EventType, number>>;
}): TemporalTracker {
  const windowMs = opts?.windowMs ?? SLIDING_WINDOW_MS;
  const cooldownMs = opts?.cooldownMs ?? COOLDOWN_MS;
  const minDefault = opts?.minOccurrences ?? MIN_OCCURRENCES_DEFAULT;
  const minByType = opts?.minOccurrencesByType ?? MIN_OCCURRENCES_BY_TYPE;
  const instantByType = opts?.instantConfidenceByType ?? INSTANT_CONFIDENCE_BY_TYPE;

  const windows = new Map<EventType, { t: number; hit: boolean }[]>();
  const lastLogged = new Map<EventType, number>();

  const cooldownElapsed = (type: EventType, now: number) => {
    const last = lastLogged.get(type);
    return last === undefined || now - last >= cooldownMs;
  };

  return {
    update(hits, now) {
      // Buat window baru untuk jenis yang baru muncul
      for (const type of Object.keys(hits) as EventType[]) {
        if (!windows.has(type)) windows.set(type, []);
      }

      const confirmed: ConfirmedEvent[] = [];
      for (const [type, win] of windows) {
        const hit = hits[type];
        win.push({ t: now, hit: hit !== undefined });

        // Pangkas sampel yang lebih tua dari sliding window
        while (win.length && now - win[0].t > windowMs) win.shift();

        const occurrences = win.filter((s) => s.hit).length;
        if (occurrences === 0 && cooldownElapsed(type, now)) {
          windows.delete(type);
          continue;
        }
        if (!hit) continue;

        // Konfirmasi: cukup kemunculan ATAU confidence melewati batas instan, lalu cek cooldown
        const required = minByType[type] ?? minDefault;
        const instant = instantByType[type];
        const isInstant = hit.confidence !== null && instant !== undefined && hit.confidence >= instant;
        if (occurrences < required && !isInstant) continue;
        if (!cooldownElapsed(type, now)) continue;

        lastLogged.set(type, now);
        confirmed.push({ type, occurrences, ...hit });
      }
      return confirmed;
    },
    counts() {
      const out: Partial<Record<EventType, number>> = {};
      for (const [type, win] of windows) out[type] = win.filter((s) => s.hit).length;
      return out;
    },
    reset() {
      windows.clear();
      lastLogged.clear();
    },
  };
}
