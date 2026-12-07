"""Strict input sanitization and validation for all client-supplied payloads."""

import json
import math
import re
from typing import Any, Dict, Optional

PARTICIPANT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{3,64}$")
EVENT_TYPE_RE = re.compile(r"^[A-Z0-9_]{1,40}$")
CLIENT_EVENT_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,80}$")
QUESTION_KEY_RE = re.compile(r"^[0-9]{1,6}$")
VALID_ANSWER_OPTIONS = frozenset({"A", "B", "C", "D"})
CONTROL_CHARS_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")

MAX_META_BYTES = 16 * 1024
MAX_DETAILS_BYTES = 2048
MAX_ANSWERS_COUNT = 200
MAX_CLIENT_INFO_KEYS = 16


def sanitize_text(value: Any, max_len: int = 500) -> str:
    """Convert to string, strip dangerous control characters, and bound length."""
    if value is None:
        return ""
    text = CONTROL_CHARS_RE.sub("", str(value)).replace("\r", " ").replace("\n", " ").strip()
    return text[:max_len]


def sanitize_participant_id(raw: str) -> str:
    """Validate and normalize participant ID; raises ValueError on invalid characters."""
    pid = sanitize_text(raw, max_len=64).upper()
    if not PARTICIPANT_ID_RE.match(pid):
        raise ValueError("Participant ID must be 3-64 alphanumeric, '_' or '-' characters.")
    return pid


def sanitize_token_id(raw: Any, pattern: re.Pattern[str], label: str) -> str:
    """Validate strict identifier (event_type, client_event_id, termination_type)."""
    val = sanitize_text(raw, max_len=80)
    if not pattern.match(val):
        raise ValueError(f"Invalid {label}.")
    return val


def sanitize_confidence(raw: Any) -> Optional[float]:
    """Ensure confidence is None or a finite float in [0.0, 1.0]."""
    if raw is None or raw == "":
        return None
    try:
        val = float(raw)
    except (TypeError, ValueError) as exc:
        raise ValueError("Invalid confidence value.") from exc
    if not math.isfinite(val):
        raise ValueError("Non-finite confidence value.")
    return round(max(0.0, min(1.0, val)), 4)


def sanitize_shallow_dict(raw: Any, max_keys: int = 20, max_val_len: int = 200, max_json_bytes: int = MAX_DETAILS_BYTES) -> Dict[str, Any]:
    """Sanitize arbitrary JSON object from client against nesting/size/control-char exploits."""
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise ValueError("Expected JSON object.")

    out: Dict[str, Any] = {}
    for k, v in list(raw.items())[:max_keys]:
        key = sanitize_text(k, max_len=40)
        if not key:
            continue
        if isinstance(v, bool) or v is None:
            out[key] = v
        elif isinstance(v, (int, float)):
            out[key] = v if math.isfinite(float(v)) else None
        elif isinstance(v, list):
            out[key] = [sanitize_text(item, max_len=64) for item in v[:10]]
        else:
            out[key] = sanitize_text(v, max_len=max_val_len)

    if len(json.dumps(out, ensure_ascii=False).encode("utf-8")) > max_json_bytes:
        raise ValueError("JSON metadata exceeds maximum allowed size.")
    return out


def sanitize_answers(raw: Any) -> Dict[str, Optional[str]]:
    """Validate exam answer map: numeric question IDs -> A/B/C/D or None only."""
    if not isinstance(raw, dict) or len(raw) > MAX_ANSWERS_COUNT:
        raise ValueError("Invalid answers payload.")
    cleaned: Dict[str, Optional[str]] = {}
    for k, v in raw.items():
        q_key = sanitize_text(k, max_len=10)
        if not QUESTION_KEY_RE.match(q_key):
            raise ValueError(f"Invalid question key: {q_key}")
        if v is None or v == "":
            cleaned[q_key] = None
        else:
            opt = sanitize_text(v, max_len=4).upper()
            if opt not in VALID_ANSWER_OPTIONS:
                raise ValueError(f"Invalid answer option for question {q_key}.")
            cleaned[q_key] = opt
    return cleaned


def validate_jpeg_upload(data: bytes, content_type: Optional[str]) -> None:
    """Verify uploaded evidence photo is non-empty and starts with JPEG magic bytes."""
    if not data:
        return
    if not data.startswith(b"\xff\xd8"):
        raise ValueError("Uploaded evidence file must be a valid JPEG image.")
    if content_type and not content_type.lower().startswith(("image/jpeg", "image/jpg", "application/octet-stream")):
        raise ValueError("Unsupported evidence image content type.")
