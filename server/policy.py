"""Kebijakan pelanggaran bertingkat dan penilaian ujian (logika murni, tanpa I/O)."""

import json
from pathlib import Path
import random
import re
from typing import Any, Dict, List, Optional

import config

ACTION_CONTINUE = "continue"
ACTION_WARN = "warn"
ACTION_TERMINATE = "terminate"


def severity_of(event_type: str) -> str:
    """Severity ditentukan server berdasarkan konfigurasi terbaru."""
    cfg = config.get_proctoring_config()
    sev_map = cfg.get("severity_by_type") or config.EVENT_SEVERITY
    return sev_map.get(event_type, config.DEFAULT_SEVERITY)


def decide(event_type: str, warnings_count: int, max_warnings: Optional[int] = None) -> Dict[str, Any]:
    """Hitung aksi untuk satu event terkonfirmasi: lanjut, peringatan, atau hentikan."""
    if max_warnings is None:
        max_warnings = int(config.get_proctoring_config().get("max_warnings", config.MAX_WARNINGS))
    severity = severity_of(event_type)

    # Pelanggaran berat -> langsung hentikan
    if severity == config.SEVERITY_SEVERE:
        return {
            "severity": severity,
            "warnings_count": warnings_count,
            "action": ACTION_TERMINATE,
            "termination_type": event_type,
        }

    # Pelanggaran ringan -> tambah hitungan, hentikan jika mencapai batas
    if severity == config.SEVERITY_WARNING:
        new_count = warnings_count + 1
        if new_count >= max_warnings:
            return {
                "severity": severity,
                "warnings_count": new_count,
                "action": ACTION_TERMINATE,
                "termination_type": "REPEATED_WARNINGS",
            }
        return {"severity": severity, "warnings_count": new_count, "action": ACTION_WARN, "termination_type": None}

    # Info -> hanya dicatat
    return {"severity": severity, "warnings_count": warnings_count, "action": ACTION_CONTINUE, "termination_type": None}


def public_policy() -> Dict[str, Any]:
    """Kebijakan yang dikirim ke client agar bisa ditegakkan juga saat server tidak terjangkau."""
    cfg = config.get_proctoring_config()
    return {
        "max_warnings": int(cfg.get("max_warnings", config.MAX_WARNINGS)),
        "severity_by_type": dict(cfg.get("severity_by_type") or config.EVENT_SEVERITY),
    }


def exam_topic_for(exam_code: str) -> str:
    """Resolve human-readable exam topic from participant's exam_code."""
    code = (exam_code or "").strip().upper()
    return config.EXAM_TOPICS.get(code, config.EXAM_TOPIC)


def load_exam_questions(
    exam_code: str,
    questions_dir: Path = config.QUESTIONS_DIR,
    files_count: int = config.QUESTION_FILES_PER_EXAM,
) -> List[Dict[str, Any]]:
    """Randomly pick `files_count` `<EXAM_CODE>-*.json` bank files and combine their questions."""
    code = (exam_code or "").strip().upper()
    if not re.match(r"^[A-Z0-9_-]{2,32}$", code):
        raise ValueError(f"Invalid exam code: {exam_code}")
    if not questions_dir.exists():
        raise FileNotFoundError(f"Questions directory not found: {questions_dir}")

    candidates = sorted(questions_dir.glob(f"{code}-*.json"))
    if not candidates:
        raise FileNotFoundError(f"No question files found for exam code '{code}' in {questions_dir}")

    picked = random.sample(candidates, min(max(1, files_count), len(candidates)))
    combined: List[Dict[str, Any]] = []
    for path in picked:
        items = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(items, list):
            combined.extend(items)
    return combined


def questions_for_client(questions: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Buang kunci jawaban sebelum soal dikirim ke laptop peserta."""
    return [{"id": q["id"], "question": q["question"], "options": q["options"]} for q in questions]


def score_answers(
    questions: List[Dict[str, Any]],
    answers: Dict[str, Optional[str]],
    include_key: bool = config.SHOW_ANSWER_KEY_AFTER_EXAM,
) -> Dict[str, Any]:
    """Nilai jawaban di server. answers: {"<question_id>": "A".."D" | None}."""
    details = []
    correct = 0
    for q in questions:
        selected = answers.get(str(q["id"]))
        is_correct = selected is not None and selected == q["correct_answer"]
        correct += 1 if is_correct else 0
        item = {"question_id": q["id"], "selected_option": selected, "is_correct": is_correct}
        if include_key:
            item["correct_option"] = q["correct_answer"]
        details.append(item)

    total = len(questions)
    score = round(correct / total * 100, 2) if total else 0.0
    return {
        "summary": {
            "total_questions": total,
            "correct_count": correct,
            "wrong_count": total - correct,
            "score_percentage": score,
            "passing_grade": config.PASSING_GRADE,
        },
        "answers_detail": details,
    }
