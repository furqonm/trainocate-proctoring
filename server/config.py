"""Konfigurasi terpusat server proctoring lokal (dev environment)."""

import copy
import json
import os
import re
import threading
from pathlib import Path
from typing import Any, Dict

# Lokasi folder & file
BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "data"
EVIDENCE_DIR = BASE_DIR / "evidence"
LOGS_DIR = BASE_DIR / "logs"
ARCHIVE_DIR = BASE_DIR / "archive"
DB_PATH = DATA_DIR / "proctoring.db"
QUESTIONS_DIR = DATA_DIR / "questions"
PARTICIPANTS_CSV_PATH = DATA_DIR / "participants.csv"
PROCTORING_CONFIG_PATH = DATA_DIR / "proctoring_config.json"
STATIC_DIR = BASE_DIR / "static"


def safe_participant_key(participant_id: str) -> str:
    """Return a filesystem-safe participant identifier for logs, evidence, and archive."""
    cleaned = re.sub(r"[^A-Za-z0-9_-]", "_", (participant_id or "").strip())
    return cleaned or "UNKNOWN"


def participant_log_path(participant_id: str) -> Path:
    """Return the per-participant JSONL event stream path."""
    return LOGS_DIR / f"{safe_participant_key(participant_id)}.jsonl"


def participant_evidence_dir(participant_id: str) -> Path:
    """Return the per-participant evidence directory path."""
    return EVIDENCE_DIR / safe_participant_key(participant_id)

# Jaringan: 0.0.0.0 agar laptop peserta di LAN yang sama bisa terhubung
HOST = os.getenv("PROCTOR_HOST", "0.0.0.0")
PORT = int(os.getenv("PROCTOR_PORT", "8000"))

# Token admin untuk dashboard pengawas (ganti lewat env var di luar dev)
ADMIN_TOKEN = os.getenv("PROCTOR_ADMIN_TOKEN", "admin-dev")

# Versi build client minimum/terbaru yang wajib dipakai peserta
REQUIRED_CLIENT_VERSION = os.getenv("PROCTOR_REQUIRED_CLIENT_VERSION", "0.2.0")

# Info ujian yang dikirim ke client setelah ID valid
EXAM_TOPIC = "Google Cloud Data Engineering"
EXAM_TOPICS = {
    "GCP-DE": "Google Cloud Data Engineering",
    "GCP-AAI": "Agentic AI on Google Cloud",
}
QUESTION_FILES_PER_EXAM = int(os.getenv("PROCTOR_QUESTION_FILES", "5"))
EXAM_DURATION_SECONDS = 45 * 60
PASSING_GRADE = 70.0
# Kunci jawaban tidak pernah dikirim ke client; set True hanya jika ingin ditampilkan setelah ujian
SHOW_ANSWER_KEY_AFTER_EXAM = False

# Heartbeat: client sends every 5s; generous 45s baseline avoids false disconnect on high latency
HEARTBEAT_INTERVAL_SECONDS = int(os.getenv("PROCTOR_HEARTBEAT_INTERVAL", "5"))
HEARTBEAT_TIMEOUT_SECONDS = int(os.getenv("PROCTOR_HEARTBEAT_TIMEOUT", "45"))

# ==================== Kebijakan Pelanggaran Bertingkat ====================
SEVERITY_SEVERE = "SEVERE"    # langsung hentikan ujian
SEVERITY_WARNING = "WARNING"  # diakumulasi sampai MAX_WARNINGS
SEVERITY_INFO = "INFO"        # hanya dicatat (mis. angkat tangan minta bantuan)

MAX_WARNINGS = 3

# Server yang menentukan severity (tidak percaya label severity dari client)
EVENT_SEVERITY = {
    # Berat
    "MULTIPLE_PEOPLE": SEVERITY_SEVERE,
    "NO_PERSON": SEVERITY_SEVERE,
    "CELL_PHONE": SEVERITY_SEVERE,
    "BOOK": SEVERITY_SEVERE,
    "WINDOW_FOCUS_LOST": SEVERITY_SEVERE,
    "MULTIPLE_DISPLAYS": SEVERITY_SEVERE,
    "PROCTOR_TERMINATED": SEVERITY_SEVERE,
    # Ringan (akumulasi)
    "EXTRA_SCREEN": SEVERITY_WARNING,
    "HEAD_TURN": SEVERITY_WARNING,
    "HEAD_TILT": SEVERITY_WARNING,
    "EYE_GLANCE": SEVERITY_WARNING,
    "HAND_NEAR_FACE": SEVERITY_WARNING,
    "SPEAKING": SEVERITY_WARNING,
    "STANDING": SEVERITY_WARNING,
    # Info
    "HAND_RAISED": SEVERITY_INFO,
    "DISCONNECTED": SEVERITY_INFO,
    "RECONNECTED": SEVERITY_INFO,
    "EXAM_CANCELLED": SEVERITY_INFO,
}
DEFAULT_SEVERITY = SEVERITY_WARNING

# ==================== Verifikasi Ulang YOLO (dari AI-Proctoring) ====================
YOLO_VERIFY_ENABLED = os.getenv("PROCTOR_YOLO_VERIFY", "1") == "1"
# Salin yolo11s.pt dari folder AI-Proctoring ke server/models/, atau arahkan lewat env var
YOLO_MODEL_PATH = Path(os.getenv("PROCTOR_YOLO_MODEL", str(BASE_DIR / "models" / "yolo11s.pt")))
YOLO_IMGSZ = 640

# Threshold sama dengan AI-Proctoring/config.py (COCO class id -> confidence minimum)
YOLO_CLASS_NAMES = {0: "person", 62: "tv", 63: "laptop", 67: "cell phone", 73: "book"}
YOLO_CLASS_CONFIDENCE = {0: 0.55, 62: 0.55, 63: 0.55, 67: 0.35, 73: 0.50}
YOLO_PERSON_MIN_AREA_RATIO = 0.05

# Jenis event yang bisa dibuktikan dari satu foto
YOLO_VERIFIABLE_TYPES = ("CELL_PHONE", "BOOK", "MULTIPLE_PEOPLE", "NO_PERSON", "EXTRA_SCREEN")

# ==================== Customizable Client Detection & Network Baseline ====================
DEFAULT_PROCTORING_CONFIG: Dict[str, Any] = {
    "version": 1,
    "max_warnings": MAX_WARNINGS,
    "heartbeat_interval_seconds": HEARTBEAT_INTERVAL_SECONDS,
    "heartbeat_timeout_seconds": HEARTBEAT_TIMEOUT_SECONDS,
    "sample_interval_ms": 500,
    "sliding_window_ms": 5000,
    "cooldown_ms": 10000,
    "min_occurrences_default": 3,
    "min_occurrences_by_type": {
        "CELL_PHONE": 2,
        "BOOK": 3,
        "EXTRA_SCREEN": 3,
        "MULTIPLE_PEOPLE": 3,
        "NO_PERSON": 6,
        "HEAD_TURN": 4,
        "HEAD_TILT": 4,
        "EYE_GLANCE": 5,
        "HAND_NEAR_FACE": 4,
        "SPEAKING": 3,
        "STANDING": 3,
        "HAND_RAISED": 2,
    },
    "instant_confidence_by_type": {
        "CELL_PHONE": 0.65,
    },
    "thresholds": {
        "head_yaw": 0.18,
        "head_pitch_up": -0.20,
        "head_pitch_down": 0.22,
        "eye_glance": 0.62,
        "speech_rms": 0.055,
        "hand_near_face_ratio": 0.45,
        "hand_raise_eye_offset": 0.12,
        "standing_aspect_ratio": 2.05,
        "person_min_area_ratio": 0.05,
        "face_min_area_ratio": 0.01,
    },
    "object_confidence": {
        "person": 0.45,
        "cell phone": 0.35,
        "book": 0.50,
        "tv": 0.55,
        "laptop": 0.55,
    },
    "severity_by_type": dict(EVENT_SEVERITY),
}

_cfg_lock = threading.RLock()


def _deep_merge(base: Dict[str, Any], patch: Dict[str, Any]) -> Dict[str, Any]:
    out = copy.deepcopy(base)
    for k, v in patch.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = copy.deepcopy(v)
    return out


def get_proctoring_config() -> Dict[str, Any]:
    """Read persisted proctoring sensitivity & baseline config merged with defaults."""
    with _cfg_lock:
        if not PROCTORING_CONFIG_PATH.exists():
            return copy.deepcopy(DEFAULT_PROCTORING_CONFIG)
        try:
            raw = json.loads(PROCTORING_CONFIG_PATH.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                return _deep_merge(DEFAULT_PROCTORING_CONFIG, raw)
        except (OSError, ValueError):
            pass
        return copy.deepcopy(DEFAULT_PROCTORING_CONFIG)


def update_proctoring_config(patch: Dict[str, Any]) -> Dict[str, Any]:
    """Validate, merge, bump version, and persist updated proctoring config."""
    with _cfg_lock:
        current = get_proctoring_config()
        merged = _deep_merge(current, patch)
        merged["version"] = int(current.get("version", 1)) + 1
        DATA_DIR.mkdir(parents=True, exist_ok=True)
        tmp = PROCTORING_CONFIG_PATH.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(merged, indent=2), encoding="utf-8")
        tmp.replace(PROCTORING_CONFIG_PATH)
        return merged


def reset_proctoring_config() -> Dict[str, Any]:
    """Reset persisted proctoring config back to defaults."""
    with _cfg_lock:
        current = get_proctoring_config()
        reset = copy.deepcopy(DEFAULT_PROCTORING_CONFIG)
        reset["version"] = int(current.get("version", 1)) + 1
        DATA_DIR.mkdir(parents=True, exist_ok=True)
        tmp = PROCTORING_CONFIG_PATH.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(reset, indent=2), encoding="utf-8")
        tmp.replace(PROCTORING_CONFIG_PATH)
        return reset
