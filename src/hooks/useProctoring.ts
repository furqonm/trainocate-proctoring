import { useCallback, useEffect, useRef, useState } from "react";
import {
  FaceLandmarker,
  FilesetResolver,
  ObjectDetector,
  PoseLandmarker,
  type NormalizedLandmark,
} from "@mediapipe/tasks-vision";
import {
  createTemporalTracker,
  checkHandNearFace,
  checkHandRaised,
  checkStanding,
  estimateHeadPose,
  eyeGlanceScore,
  faceAreaRatio,
  filterObjects,
  maxScore,
  toPixelKeypoints,
  EYE_GLANCE_THRESHOLD,
  FACE_MIN_AREA_RATIO,
  HEAD_PITCH_DOWN,
  HEAD_PITCH_UP,
  HEAD_YAW_THRESHOLD,
  OBJECT_CATEGORIES,
  SAMPLE_INTERVAL_MS,
  SPEECH_RMS_THRESHOLD,
  DEFAULT_PROCTORING_CONFIG,
  type BoxDetection,
  type ConfirmedEvent,
  type EventType,
  type ProctoringConfig,
  type RuleHit,
} from "../proctoring/rules";

export interface MediaDeviceOption {
  deviceId: string;
  label: string;
}

export interface ProctoringState {
  videoDevices: MediaDeviceOption[];
  audioDevices: MediaDeviceOption[];
  cameraReady: boolean;
  cameraError: string | null;
  micReady: boolean;
  micError: string | null;
  modelReady: boolean;
  modelError: string | null;
  poseReady: boolean;
  poseError: string | null;
  faceCount: number;
  personCount: number;
  phoneCount: number;
  bookCount: number;
  screenCount: number;
  isLookingAway: boolean;
  isGlancing: boolean;
  isSpeaking: boolean;
  audioLevel: number;
  /** Jenis aturan yang terpicu pada sampel terakhir (belum tentu terkonfirmasi). */
  activeHits: EventType[];
}

interface UseProctoringOptions {
  videoRef: React.RefObject<HTMLVideoElement | null>;
  videoDeviceId?: string;
  audioDeviceId?: string;
  active: boolean;
  detectViolations: boolean;
  proctoringConfig?: ProctoringConfig;
  /** Dipanggil untuk setiap event yang lolos sliding window + cooldown, beserta foto bukti (JPEG data URL). */
  onEvent?: (event: ConfirmedEvent, snapshotDataUrl: string) => void;
}

const WASM_PATH = "/mediapipe/wasm";
const FACE_LANDMARKER_MODEL = "/mediapipe/models/face_landmarker.task";
const OBJECT_DETECTOR_MODEL = "/mediapipe/models/efficientdet_lite0.tflite";
const POSE_LANDMARKER_MODEL = "/mediapipe/models/pose_landmarker_lite.task";

const BOX_COLORS: Record<string, string> = {
  person: "#38a169",
  "cell phone": "#e53e3e",
  book: "#dd6b20",
  tv: "#3182ce",
  laptop: "#3182ce",
};

/** Coba GPU dulu, fallback ke CPU (laptop tanpa WebGL2 yang memadai). */
async function withDelegateFallback<T>(create: (delegate: "GPU" | "CPU") => Promise<T>): Promise<T> {
  try {
    return await create("GPU");
  } catch {
    return create("CPU");
  }
}

export function useProctoring({
  videoRef,
  videoDeviceId,
  audioDeviceId,
  active,
  detectViolations,
  proctoringConfig,
  onEvent,
}: UseProctoringOptions) {
  const [state, setState] = useState<ProctoringState>({
    videoDevices: [],
    audioDevices: [],
    cameraReady: false,
    cameraError: null,
    micReady: false,
    micError: null,
    modelReady: false,
    modelError: null,
    poseReady: false,
    poseError: null,
    faceCount: 0,
    personCount: 0,
    phoneCount: 0,
    bookCount: 0,
    screenCount: 0,
    isLookingAway: false,
    isGlancing: false,
    isSpeaking: false,
    audioLevel: 0,
    activeHits: [],
  });

  const landmarkerRef = useRef<FaceLandmarker | null>(null);
  const objectDetectorRef = useRef<ObjectDetector | null>(null);
  const poseRef = useRef<PoseLandmarker | null>(null);
  const streamRef = useRef<MediaStream | null>(null);
  const audioContextRef = useRef<AudioContext | null>(null);
  const analyserRef = useRef<AnalyserNode | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const lastBoxesRef = useRef<BoxDetection[]>([]);
  const activeConfig = proctoringConfig ?? DEFAULT_PROCTORING_CONFIG;
  const cfgRef = useRef<ProctoringConfig>(activeConfig);
  cfgRef.current = activeConfig;

  const trackerRef = useRef(
    createTemporalTracker({
      windowMs: activeConfig.sliding_window_ms,
      cooldownMs: activeConfig.cooldown_ms,
      minOccurrences: activeConfig.min_occurrences_default,
      minOccurrencesByType: activeConfig.min_occurrences_by_type,
      instantConfidenceByType: activeConfig.instant_confidence_by_type,
    }),
  );

  useEffect(() => {
    trackerRef.current = createTemporalTracker({
      windowMs: activeConfig.sliding_window_ms,
      cooldownMs: activeConfig.cooldown_ms,
      minOccurrences: activeConfig.min_occurrences_default,
      minOccurrencesByType: activeConfig.min_occurrences_by_type,
      instantConfidenceByType: activeConfig.instant_confidence_by_type,
    });
  }, [activeConfig]);

  const onEventRef = useRef(onEvent);
  onEventRef.current = onEvent;

  /** Foto bukti 640px + kotak deteksi + label (setara evidence beranotasi di AI-Proctoring). */
  const captureSnapshot = useCallback(
    (label?: string): string => {
      const video = videoRef.current;
      if (!video || video.videoWidth === 0 || video.videoHeight === 0) return "";

      if (!canvasRef.current) canvasRef.current = document.createElement("canvas");
      const canvas = canvasRef.current;
      canvas.width = 640;
      canvas.height = Math.round((video.videoHeight / video.videoWidth) * 640) || 480;
      const ctx = canvas.getContext("2d");
      if (!ctx) return "";
      ctx.drawImage(video, 0, 0, canvas.width, canvas.height);

      // Gambar kotak objek dari sampel terakhir
      const sx = canvas.width / video.videoWidth;
      const sy = canvas.height / video.videoHeight;
      ctx.lineWidth = 2;
      ctx.font = "bold 12px sans-serif";
      for (const b of lastBoxesRef.current) {
        const color = BOX_COLORS[b.category] ?? "#ecc94b";
        ctx.strokeStyle = color;
        ctx.strokeRect(b.x * sx, b.y * sy, b.width * sx, b.height * sy);
        ctx.fillStyle = color;
        ctx.fillText(`${b.category} ${b.score.toFixed(2)}`, b.x * sx + 3, Math.max(12, b.y * sy - 4));
      }

      // Label pelanggaran + waktu
      if (label) {
        const text = `${label} · ${new Date().toLocaleString("en-GB")}`;
        ctx.fillStyle = "rgba(197,48,48,0.85)";
        ctx.fillRect(0, 0, canvas.width, 24);
        ctx.fillStyle = "#fff";
        ctx.fillText(text, 8, 16);
      }
      return canvas.toDataURL("image/jpeg", 0.8);
    },
    [videoRef],
  );

  const refreshDevices = useCallback(async () => {
    try {
      const devices = await navigator.mediaDevices.enumerateDevices();
      const videoDevices = devices
        .filter((d) => d.kind === "videoinput")
        .map((d, idx) => ({ deviceId: d.deviceId, label: d.label || `Camera ${idx + 1}` }));
      const audioDevices = devices
        .filter((d) => d.kind === "audioinput")
        .map((d, idx) => ({ deviceId: d.deviceId, label: d.label || `Microphone ${idx + 1}` }));
      setState((prev) => ({ ...prev, videoDevices, audioDevices }));
    } catch {
      // Abaikan error enumerasi sebelum izin diberikan
    }
  }, []);

  // Pantau perubahan perangkat keras
  useEffect(() => {
    if (!active) return;
    void refreshDevices();
    navigator.mediaDevices.addEventListener("devicechange", refreshDevices);
    return () => navigator.mediaDevices.removeEventListener("devicechange", refreshDevices);
  }, [active, refreshDevices]);

  // Kamera + mikrofon + Web Audio analyser
  useEffect(() => {
    if (!active) return;
    let cancelled = false;

    async function startMedia() {
      try {
        const videoConstraint: MediaTrackConstraints = videoDeviceId
          ? { deviceId: { exact: videoDeviceId }, width: { ideal: 640 }, height: { ideal: 480 } }
          : { width: { ideal: 640 }, height: { ideal: 480 }, facingMode: "user" };
        const audioConstraint: MediaTrackConstraints = audioDeviceId
          ? { deviceId: { exact: audioDeviceId }, echoCancellation: true, noiseSuppression: true }
          : { echoCancellation: true, noiseSuppression: true };

        const stream = await navigator.mediaDevices.getUserMedia({ video: videoConstraint, audio: audioConstraint });
        if (cancelled) {
          stream.getTracks().forEach((t) => t.stop());
          return;
        }

        streamRef.current = stream;
        const hasVideo = stream.getVideoTracks()[0]?.readyState === "live";
        const hasAudio = stream.getAudioTracks()[0]?.readyState === "live";

        if (videoRef.current && hasVideo) {
          videoRef.current.srcObject = stream;
          await videoRef.current.play();
        }

        if (hasAudio) {
          const audioCtx = new AudioContext();
          const source = audioCtx.createMediaStreamSource(stream);
          const analyser = audioCtx.createAnalyser();
          analyser.fftSize = 1024;
          analyser.smoothingTimeConstant = 0.5;
          source.connect(analyser);
          audioContextRef.current = audioCtx;
          analyserRef.current = analyser;
        }

        await refreshDevices();
        setState((prev) => ({
          ...prev,
          cameraReady: hasVideo,
          cameraError: hasVideo ? null : "Webcam not detected or inactive.",
          micReady: hasAudio,
          micError: hasAudio ? null : "Microphone not detected or inactive.",
        }));
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Webcam or microphone permission denied / device not found.";
        setState((prev) => ({ ...prev, cameraReady: false, micReady: false, cameraError: msg, micError: msg }));
      }
    }

    void startMedia();
    return () => {
      cancelled = true;
      streamRef.current?.getTracks().forEach((t) => t.stop());
      streamRef.current = null;
      if (audioContextRef.current) {
        void audioContextRef.current.close();
        audioContextRef.current = null;
        analyserRef.current = null;
      }
    };
  }, [active, videoDeviceId, audioDeviceId, videoRef, refreshDevices]);

  // Muat model: FaceLandmarker + ObjectDetector (wajib), PoseLandmarker (opsional)
  useEffect(() => {
    if (!active) return;
    let cancelled = false;

    async function initModels() {
      let vision: Awaited<ReturnType<typeof FilesetResolver.forVisionTasks>>;
      try {
        vision = await FilesetResolver.forVisionTasks(WASM_PATH);
        const [landmarker, detector] = await Promise.all([
          withDelegateFallback((delegate) =>
            FaceLandmarker.createFromOptions(vision, {
              baseOptions: { modelAssetPath: FACE_LANDMARKER_MODEL, delegate },
              runningMode: "VIDEO",
              numFaces: 3,
              outputFaceBlendshapes: true,
            }),
          ),
          // Allowlist diperluas: person + objek terlarang dari AI-Proctoring
          withDelegateFallback((delegate) =>
            ObjectDetector.createFromOptions(vision, {
              baseOptions: { modelAssetPath: OBJECT_DETECTOR_MODEL, delegate },
              runningMode: "VIDEO",
              categoryAllowlist: OBJECT_CATEGORIES,
              scoreThreshold: 0.3,
              maxResults: 10,
            }),
          ),
        ]);
        if (cancelled) {
          landmarker.close();
          detector.close();
          return;
        }
        landmarkerRef.current = landmarker;
        objectDetectorRef.current = detector;
        setState((prev) => ({ ...prev, modelReady: true, modelError: null }));
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Failed to load AI proctoring models.";
        setState((prev) => ({ ...prev, modelReady: false, modelError: msg }));
        return;
      }
    }

    void initModels();
    return () => {
      cancelled = true;
      landmarkerRef.current?.close();
      landmarkerRef.current = null;
      objectDetectorRef.current?.close();
      objectDetectorRef.current = null;
    };
  }, [active]);

  // Pose detection only loads & runs during active exam (detectViolations = true)
  useEffect(() => {
    if (!active || !detectViolations) return;
    let cancelled = false;

    async function initPose() {
      try {
        const vision = await FilesetResolver.forVisionTasks(WASM_PATH);
        const pose = await withDelegateFallback((delegate) =>
          PoseLandmarker.createFromOptions(vision, {
            baseOptions: { modelAssetPath: POSE_LANDMARKER_MODEL, delegate },
            runningMode: "VIDEO",
            numPoses: 1,
          }),
        );
        if (cancelled) {
          pose.close();
          return;
        }
        poseRef.current = pose;
        setState((prev) => ({ ...prev, poseReady: true, poseError: null }));
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Pose model unavailable.";
        setState((prev) => ({ ...prev, poseReady: false, poseError: msg }));
      }
    }

    void initPose();
    return () => {
      cancelled = true;
      poseRef.current?.close();
      poseRef.current = null;
      setState((prev) => ({ ...prev, poseReady: false }));
    };
  }, [active, detectViolations]);

  // Loop deteksi: audio tiap frame, inferensi visual + aturan di 2 FPS
  useEffect(() => {
    if (!active || !state.cameraReady || !state.modelReady) return;
    trackerRef.current.reset();

    let rafId = 0;
    let lastSample = 0;
    let speechPeak = 0;
    const audioData = new Float32Array(1024);

    const runSample = (video: HTMLVideoElement, now: number) => {
      const landmarker = landmarkerRef.current;
      const detector = objectDetectorRef.current;
      if (!landmarker || !detector) return;
      const w = video.videoWidth;
      const h = video.videoHeight;
      const hits: Partial<Record<EventType, RuleHit>> = {};

      // 1. Face: filter small faces (posters), then head pose & eye glance
      const cfg = cfgRef.current;
      const th = cfg.thresholds;
      const faceResult = landmarker.detectForVideo(video, now);
      const faceIdx = (faceResult.faceLandmarks ?? [])
        .map((lm, i) => ({ lm, i }))
        .filter(({ lm }) => faceAreaRatio(lm) >= (th.face_min_area_ratio ?? FACE_MIN_AREA_RATIO));
      const faceCount = faceIdx.length;

      // 2. Objects: person, phone, book, extra screens with server-configured thresholds
      const objResult = detector.detectForVideo(video, now);
      const boxes: BoxDetection[] = objResult.detections
        .filter((d) => d.boundingBox && d.categories[0])
        .map((d) => ({
          category: d.categories[0].categoryName,
          score: d.categories[0].score,
          x: d.boundingBox!.originX,
          y: d.boundingBox!.originY,
          width: d.boundingBox!.width,
          height: d.boundingBox!.height,
        }));
      const objects = filterObjects(
        boxes,
        w,
        h,
        cfg.object_confidence,
        th.person_min_area_ratio,
      );
      lastBoxesRef.current = objects.kept;
      const personCount = Math.max(faceCount, objects.persons.length);

      if (personCount > 1) {
        hits.MULTIPLE_PEOPLE = {
          confidence: maxScore(objects.persons),
          reason: `Detected ${personCount} people in camera view.`,
          details: { faces: faceCount, persons: objects.persons.length },
        };
      } else if (faceCount === 0 && objects.persons.length === 0) {
        hits.NO_PERSON = { confidence: null, reason: "Participant is not visible on camera." };
      }
      if (objects.phones.length) {
        hits.CELL_PHONE = { confidence: maxScore(objects.phones), reason: "Mobile phone detected in camera view." };
      }
      if (objects.books.length) {
        hits.BOOK = { confidence: maxScore(objects.books), reason: "Book / notes detected in camera view." };
      }
      if (objects.screens.length) {
        hits.EXTRA_SCREEN = {
          confidence: maxScore(objects.screens),
          reason: "Extra screen (monitor/TV/laptop) detected in camera view.",
          details: { categories: objects.screens.map((s) => s.category) },
        };
      }

      let isLookingAway = false;
      let isGlancing = false;
      if (faceCount === 1) {
        const { lm, i } = faceIdx[0];
        const { yaw, pitch } = estimateHeadPose(lm);
        const glance = eyeGlanceScore(faceResult.faceBlendshapes?.[i]?.categories ?? []);
        const turn = Math.abs(yaw) > (th.head_yaw ?? HEAD_YAW_THRESHOLD);
        const tilt = pitch > (th.head_pitch_down ?? HEAD_PITCH_DOWN) || pitch < (th.head_pitch_up ?? HEAD_PITCH_UP);
        isLookingAway = turn || tilt;
        isGlancing = glance > (th.eye_glance ?? EYE_GLANCE_THRESHOLD);
        const details = { yaw: Math.round(yaw * 1000) / 1000, pitch: Math.round(pitch * 1000) / 1000 };
        if (turn) hits.HEAD_TURN = { confidence: null, reason: "Detected turning head left/right.", details };
        else if (tilt) hits.HEAD_TILT = { confidence: null, reason: "Detected tilting head up/down.", details };
        else if (isGlancing) {
          hits.EYE_GLANCE = { confidence: glance, reason: "Detected glancing left/right.", details: { glance } };
        }
      }

      // 3. Pose (only active during exam): hand near face, hand raised, standing
      const pose = poseRef.current;
      if (detectViolations && pose && personCount <= 1) {
        const poseResult = pose.detectForVideo(video, now);
        const lm: NormalizedLandmark[] | undefined = poseResult.landmarks?.[0];
        if (lm) {
          const kps = toPixelKeypoints(lm, w, h);
          const near = checkHandNearFace(kps, th.hand_near_face_ratio);
          if (near) {
            hits.HAND_NEAR_FACE = {
              confidence: null,
              reason: `${near.side === "LEFT" ? "Left" : "Right"} hand near face/ear.`,
              details: near,
            };
          }
          const raised = checkHandRaised(kps, th.hand_raise_eye_offset);
          if (raised) hits.HAND_RAISED = { confidence: null, reason: "Participant raised hand (requesting assistance).", details: raised };
          const standing = checkStanding(kps, h, faceCount > 0, th.standing_aspect_ratio);
          if (standing) hits.STANDING = { confidence: null, reason: "Participant stood up / left seated position.", details: standing };
        }
      }

      // 4. Audio: peak RMS since previous sample
      const isSpeaking = speechPeak > (th.speech_rms ?? SPEECH_RMS_THRESHOLD);
      if (isSpeaking) hits.SPEAKING = { confidence: null, reason: "Participant detected speaking.", details: { rms: Math.round(speechPeak * 1000) / 1000 } };
      speechPeak = 0;

      setState((prev) => ({
        ...prev,
        faceCount,
        personCount,
        phoneCount: objects.phones.length,
        bookCount: objects.books.length,
        screenCount: objects.screens.length,
        isLookingAway,
        isGlancing,
        isSpeaking,
        activeHits: Object.keys(hits) as EventType[],
      }));

      // 5. Sliding window + cooldown, lalu kirim event terkonfirmasi beserta foto
      if (detectViolations) {
        for (const ev of trackerRef.current.update(hits, now)) {
          onEventRef.current?.(ev, captureSnapshot(ev.type));
        }
      }
    };

    const tick = () => {
      const video = videoRef.current;
      const now = performance.now();

      // Audio dibaca tiap frame agar ucapan pendek tidak terlewat
      const analyser = analyserRef.current;
      if (analyser) {
        analyser.getFloatTimeDomainData(audioData);
        let sumSq = 0;
        for (let i = 0; i < audioData.length; i++) sumSq += audioData[i] * audioData[i];
        const rms = Math.sqrt(sumSq / audioData.length);
        speechPeak = Math.max(speechPeak, rms);
        setState((prev) => (Math.abs(prev.audioLevel - Math.min(1, rms * 8)) > 0.02 ? { ...prev, audioLevel: Math.min(1, rms * 8) } : prev));
      }

      const sampleMs = cfgRef.current.sample_interval_ms || SAMPLE_INTERVAL_MS;
      if (video && video.readyState >= 2 && now - lastSample >= sampleMs) {
        lastSample = now;
        try {
          runSample(video, now);
        } catch (err) {
          console.error("[proctoring] sample error", err);
        }
      }
      rafId = requestAnimationFrame(tick);
    };

    rafId = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(rafId);
  }, [active, state.cameraReady, state.modelReady, detectViolations, videoRef, captureSnapshot]);

  return { ...state, captureSnapshot, refreshDevices };
}
