"""Server proctoring lokal: verifikasi ID peserta, soal, event pelanggaran + foto, heartbeat, penilaian, dashboard.

Jalankan dari folder server/:
    python main.py
"""

import csv
import json
import secrets
import shutil
import threading
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, Optional

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Query, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, RedirectResponse
from pydantic import BaseModel, Field

import config
import db
import policy
import sanitizer
import verifier

MAX_PHOTO_BYTES = 5 * 1024 * 1024


# ==================== Startup: DB, peserta, soal, worker ====================
def _heartbeat_monitor() -> None:
    """Mark session DISCONNECTED when heartbeat exceeds configured baseline timeout (never fails exam)."""
    while True:
        cfg = config.get_proctoring_config()
        interval = max(1, int(cfg.get("heartbeat_interval_seconds", config.HEARTBEAT_INTERVAL_SECONDS)))
        timeout = max(10, int(cfg.get("heartbeat_timeout_seconds", config.HEARTBEAT_TIMEOUT_SECONDS)))
        time.sleep(interval)
        cutoff = time.time() - timeout
        for s in db.stale_active_sessions(cutoff):
            db.update_session(s["session_id"], status="DISCONNECTED")
            _store_event(
                s,
                "DISCONNECTED",
                f"No heartbeat received for {timeout}s — possible network issue or high latency (exam remains valid).",
                action=policy.ACTION_CONTINUE,
            )


@asynccontextmanager
async def lifespan(_: FastAPI):
    for d in (config.EVIDENCE_DIR, config.LOGS_DIR, config.QUESTIONS_DIR, config.ARCHIVE_DIR):
        d.mkdir(parents=True, exist_ok=True)
    db.init_db()
    imported = db.import_participants_csv()
    bank_count = len(list(config.QUESTIONS_DIR.glob("*.json")))
    verifier.start()
    threading.Thread(target=_heartbeat_monitor, name="heartbeat-monitor", daemon=True).start()
    print(f"[proctor-server] {imported} participants loaded, {bank_count} question bank files, dashboard: http://localhost:{config.PORT}/dashboard")
    yield


app = FastAPI(title="Trainocate Proctoring Server", lifespan=lifespan)

# CORS terbuka untuk dev: webview Tauri (tauri://localhost / http://tauri.localhost) & Vite dev server
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])


@app.middleware("http")
async def add_security_headers(request, call_next):
    response = await call_next(request)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "no-referrer"
    return response


# ==================== Helper ====================
def _store_event(
    session: Dict[str, Any],
    event_type: str,
    reason: str,
    action: str,
    severity: Optional[str] = None,
    confidence: Optional[float] = None,
    details: Optional[Dict[str, Any]] = None,
    client_event_id: Optional[str] = None,
    client_timestamp: Optional[str] = None,
    evidence_path: Optional[str] = None,
) -> int:
    """Simpan event ke SQLite + append ke stream log per peserta (logs/<PARTICIPANT_ID>.jsonl)."""
    rec = {
        "session_id": session["session_id"],
        "participant_id": session["participant_id"],
        "client_event_id": client_event_id,
        "received_at": db.now_iso(),
        "client_timestamp": client_timestamp,
        "event_type": event_type,
        "severity": severity or policy.severity_of(event_type),
        "action": action,
        "reason": reason,
        "confidence": confidence,
        "details_json": json.dumps(details or {}),
        "evidence_path": evidence_path,
        "verify_status": "N/A",
    }
    event_id = db.insert_event(rec)
    log_path = config.participant_log_path(session["participant_id"])
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(json.dumps({"id": event_id, **rec}, ensure_ascii=False) + "\n")
    return event_id


def _require_latest_client(x_client_version: str = "", fallback: str = "") -> str:
    ver = sanitizer.sanitize_text(x_client_version or fallback, max_len=32)
    if ver != config.REQUIRED_CLIENT_VERSION:
        shown = f"v{ver}" if ver else "unknown"
        raise HTTPException(
            426,
            f"Outdated client build ({shown}). Latest required version is v{config.REQUIRED_CLIENT_VERSION}. Please update your application.",
        )
    return ver


def _session_from_token(
    authorization: str = Header(default=""),
    x_client_version: str = Header(default=""),
) -> Dict[str, Any]:
    _require_latest_client(x_client_version)
    token = authorization.removeprefix("Bearer ").strip()
    session = db.get_session_by_token(token) if token else None
    if session is None or session["status"] == "RESET":
        raise HTTPException(401, "Sesi tidak valid. Silakan login ulang.")
    return session


def _require_admin(x_admin_token: str = Header(default=""), token: str = Query(default="")) -> None:
    if not secrets.compare_digest(x_admin_token or token, config.ADMIN_TOKEN):
        raise HTTPException(401, "Invalid admin token.")


def _terminate(session: Dict[str, Any], termination_type: str, reason: str) -> None:
    db.update_session(session["session_id"], status="TERMINATED", termination_type=termination_type,
                      termination_reason=reason, ended_at=db.now_iso())


# ==================== API Client ====================
@app.get("/api/health")
def health() -> Dict[str, Any]:
    return {
        "ok": True,
        "server_time": db.now_iso(),
        "exam_topic": config.EXAM_TOPIC,
        "required_client_version": config.REQUIRED_CLIENT_VERSION,
    }


@app.get("/api/proctoring/config")
def public_proctoring_config() -> Dict[str, Any]:
    """Latest detection sensitivity & network baseline fetched by client before exam starts."""
    cfg = config.get_proctoring_config()
    cfg["required_client_version"] = config.REQUIRED_CLIENT_VERSION
    return cfg


class VerifyRequest(BaseModel):
    participant_id: str = Field(min_length=1, max_length=64)
    client_info: Dict[str, Any] = Field(default_factory=dict)


@app.post("/api/auth/verify")
def verify_participant(
    body: VerifyRequest,
    x_client_version: str = Header(default=""),
) -> Dict[str, Any]:
    try:
        pid = sanitizer.sanitize_participant_id(body.participant_id)
        safe_client_info = sanitizer.sanitize_shallow_dict(
            body.client_info, max_keys=sanitizer.MAX_CLIENT_INFO_KEYS, max_val_len=200
        )
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    _require_latest_client(x_client_version, str(safe_client_info.get("client_version") or ""))
    participant = db.get_participant(pid)

    # 1. ID harus terdaftar dan aktif
    if participant is None or not participant["enabled"]:
        raise HTTPException(404, "ID Peserta tidak terdaftar. Hubungi pengawas.")
    if participant.get("archived"):
        raise HTTPException(403, "Participant record has been archived.")

    # 2. Satu ID hanya untuk satu sesi; sesi putus/selesai harus di-reset pengawas dari dashboard
    last = db.latest_session_for(pid)
    if last is not None:
        messages = {
            "COMPLETED": "Peserta ini sudah menyelesaikan ujian.",
            "TERMINATED": "Ujian peserta ini sudah dihentikan karena pelanggaran.",
            "DISCONNECTED": "Sesi sebelumnya terputus.",
            "ACTIVE": "ID ini sedang dipakai di sesi aktif lain.",
            "CANCELLED": "Sesi sebelumnya dibatalkan oleh peserta.",
        }
        msg = messages.get(last["status"], "ID ini sudah memiliki sesi.")
        raise HTTPException(409, f"{msg} Hubungi pengawas untuk reset.")

    # 3. Sample 5 random question bank files matching participant's exam_code -> new session + token
    exam_code = (participant.get("exam_code") or "GCP-DE").strip().upper()
    try:
        session_questions = policy.load_exam_questions(exam_code)
    except (FileNotFoundError, ValueError) as exc:
        raise HTTPException(500, f"Question bank unavailable for exam '{exam_code}': {exc}") from exc

    session_id = uuid.uuid4().hex[:12]
    token = secrets.token_urlsafe(32)
    db.create_session(
        session_id,
        token,
        pid,
        safe_client_info,
        time.time(),
        questions_json=json.dumps(session_questions, ensure_ascii=False),
    )

    cfg = config.get_proctoring_config()
    return {
        "session_id": session_id,
        "token": token,
        "participant": {"participant_id": pid, "name": participant["name"], "exam_code": exam_code},
        "exam": {
            "topic": policy.exam_topic_for(exam_code),
            "duration_seconds": config.EXAM_DURATION_SECONDS,
            "total_questions": len(session_questions),
            "passing_grade": config.PASSING_GRADE,
        },
        "policy": policy.public_policy(),
        "proctoring_config": cfg,
        "heartbeat_interval_seconds": int(cfg.get("heartbeat_interval_seconds", config.HEARTBEAT_INTERVAL_SECONDS)),
    }


@app.get("/api/session/questions")
def get_questions(session: Dict[str, Any] = Depends(_session_from_token)) -> list:
    session_questions = json.loads(session.get("questions_json") or "[]")
    return policy.questions_for_client(session_questions)


@app.post("/api/session/events")
async def report_event(
    meta: str = Form(...),
    photo: Optional[UploadFile] = File(default=None),
    session: Dict[str, Any] = Depends(_session_from_token),
) -> Dict[str, Any]:
    if len(meta.encode("utf-8", errors="ignore")) > sanitizer.MAX_META_BYTES:
        raise HTTPException(413, "Event metadata too large.")
    try:
        m = json.loads(meta)
        if not isinstance(m, dict):
            raise ValueError("meta must be a JSON object")
        event_type = sanitizer.sanitize_token_id(str(m["type"]).upper(), sanitizer.EVENT_TYPE_RE, "event type")
        raw_cid = m.get("client_event_id")
        client_event_id = (
            sanitizer.sanitize_token_id(raw_cid, sanitizer.CLIENT_EVENT_ID_RE, "client_event_id")
            if raw_cid is not None and raw_cid != ""
            else None
        )
        safe_reason = sanitizer.sanitize_text(m.get("reason") or "", max_len=500)
        safe_confidence = sanitizer.sanitize_confidence(m.get("confidence"))
        safe_details = sanitizer.sanitize_shallow_dict(m.get("details"))
        raw_ts = m.get("client_timestamp")
        safe_ts = sanitizer.sanitize_text(raw_ts, max_len=40) if raw_ts is not None else None
    except (ValueError, KeyError, TypeError) as exc:
        raise HTTPException(400, f"Invalid meta: {exc}") from exc

    max_warnings = int(config.get_proctoring_config().get("max_warnings", config.MAX_WARNINGS))

    # 1. Idempoten: event yang dikirim ulang dari antrean offline tidak dihitung dua kali
    if client_event_id:
        existing = db.find_event(session["session_id"], client_event_id)
        if existing is not None:
            current = db.get_session(session["session_id"]) or session
            return {"event_id": existing["id"], "duplicate": True, "action": existing["action"],
                    "status": current["status"], "warnings_count": current["warnings_count"],
                    "max_warnings": max_warnings, "termination_reason": current["termination_reason"]}

    # 2. Simpan foto bukti (validasi ukuran + magic bytes JPEG)
    evidence_rel: Optional[str] = None
    evidence_abs: Optional[Path] = None
    if photo is not None:
        data = await photo.read(MAX_PHOTO_BYTES + 1)
        if len(data) > MAX_PHOTO_BYTES:
            raise HTTPException(413, "Evidence photo too large.")
        if data:
            try:
                sanitizer.validate_jpeg_upload(data, photo.content_type)
            except ValueError as exc:
                raise HTTPException(400, str(exc)) from exc
            folder = config.participant_evidence_dir(session["participant_id"]).resolve()
            folder.mkdir(parents=True, exist_ok=True)
            ts = datetime.now().strftime("%Y%m%d_%H%M%S_%f")
            evidence_abs = (folder / f"{ts}_{session['session_id']}_{event_type.lower()}.jpg").resolve()
            if folder not in evidence_abs.parents:
                raise HTTPException(400, "Invalid evidence path.")
            evidence_abs.write_bytes(data)
            try:
                evidence_rel = evidence_abs.relative_to(config.BASE_DIR.resolve()).as_posix()
            except ValueError:
                evidence_rel = evidence_abs.relative_to(config.EVIDENCE_DIR.resolve()).as_posix()

    # 3. Terapkan kebijakan bertingkat (hanya untuk sesi yang masih berjalan)
    status = session["status"]
    warnings_count = session["warnings_count"]
    if status in ("ACTIVE", "DISCONNECTED"):
        d = policy.decide(event_type, warnings_count, max_warnings=max_warnings)
        action, warnings_count = d["action"], d["warnings_count"]
        db.update_session(session["session_id"], warnings_count=warnings_count)
        if action == policy.ACTION_TERMINATE:
            term_reason = safe_reason or event_type
            if d["termination_type"] == "REPEATED_WARNINGS":
                term_reason = f"Reached {max_warnings} warnings. Latest: {term_reason}"
            _terminate(session, d["termination_type"], term_reason)
            status = "TERMINATED"
    else:
        action = policy.ACTION_TERMINATE if status == "TERMINATED" else policy.ACTION_CONTINUE

    # 4. Catat event, lalu antre verifikasi YOLO di background
    event_id = _store_event(
        session, event_type, safe_reason, action,
        confidence=safe_confidence, details=safe_details,
        client_event_id=client_event_id, client_timestamp=safe_ts,
        evidence_path=evidence_rel,
    )
    if evidence_abs is not None and verifier.should_verify(event_type, True):
        db.update_event_verification(event_id, "PENDING", {})
        verifier.enqueue(event_id, event_type, evidence_abs)

    current = db.get_session(session["session_id"]) or session
    return {"event_id": event_id, "duplicate": False, "action": action, "status": status,
            "warnings_count": warnings_count, "max_warnings": max_warnings,
            "termination_reason": current["termination_reason"]}


@app.post("/api/session/heartbeat")
def heartbeat(session: Dict[str, Any] = Depends(_session_from_token)) -> Dict[str, Any]:
    updates: Dict[str, Any] = {"last_heartbeat": time.time()}
    # Client yang tadinya putus kembali terhubung
    if session["status"] == "DISCONNECTED":
        updates["status"] = "ACTIVE"
        _store_event(session, "RECONNECTED", "Client resumed sending heartbeats.", action=policy.ACTION_CONTINUE)
    db.update_session(session["session_id"], **updates)
    current = db.get_session(session["session_id"]) or session
    return {
        "status": current["status"],
        "action": policy.ACTION_TERMINATE if current["status"] == "TERMINATED" else policy.ACTION_CONTINUE,
        "termination_reason": current["termination_reason"],
        "warnings_count": current["warnings_count"],
    }


class CancelRequest(BaseModel):
    reason: str = Field(min_length=1, max_length=500)


@app.post("/api/session/cancel")
def cancel_session(body: CancelRequest, session: Dict[str, Any] = Depends(_session_from_token)) -> Dict[str, Any]:
    reason = sanitizer.sanitize_text(body.reason, max_len=500)
    if not reason:
        raise HTTPException(400, "Cancellation reason is required.")
    if session["status"] in ("ACTIVE", "DISCONNECTED"):
        db.update_session(
            session["session_id"],
            status="CANCELLED",
            termination_type="EXAM_CANCELLED",
            termination_reason=reason,
            ended_at=db.now_iso(),
        )
        _store_event(
            session,
            "EXAM_CANCELLED",
            reason,
            action=policy.ACTION_CONTINUE,
            severity=config.SEVERITY_INFO,
        )
    return {"ok": True, "status": "CANCELLED"}


class SubmitRequest(BaseModel):
    answers: Dict[str, Optional[str]] = Field(default_factory=dict)
    client_termination_type: Optional[str] = None
    client_termination_reason: Optional[str] = None


@app.post("/api/session/submit")
def submit(body: SubmitRequest, session: Dict[str, Any] = Depends(_session_from_token)) -> Dict[str, Any]:
    # Submit kedua (retry) mengembalikan hasil yang sama (tanpa breakdown)
    if session["result_json"]:
        saved = json.loads(session["result_json"])
        saved.pop("answers_detail", None)
        return saved

    try:
        safe_answers = sanitizer.sanitize_answers(body.answers)
        safe_term_type = (
            sanitizer.sanitize_token_id(str(body.client_termination_type).upper(), sanitizer.EVENT_TYPE_RE, "termination type")
            if body.client_termination_type
            else None
        )
        safe_term_reason = sanitizer.sanitize_text(body.client_termination_reason or "", max_len=500)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc

    # Client menghentikan ujian sendiri (mis. saat offline) -> tetap dicatat sebagai TERMINATED
    if session["status"] != "TERMINATED" and safe_term_type:
        _terminate(session, safe_term_type, safe_term_reason or safe_term_type)
    current = db.get_session(session["session_id"]) or session

    session_questions = json.loads(current.get("questions_json") or "[]")
    participant = db.get_participant(current["participant_id"]) or {}
    exam_topic = policy.exam_topic_for(participant.get("exam_code") or "")

    scored = policy.score_answers(session_questions, safe_answers)
    terminated = current["status"] == "TERMINATED"
    passed = not terminated and scored["summary"]["score_percentage"] >= config.PASSING_GRADE
    result_for_client = {
        "session_id": current["session_id"],
        "participant_id": current["participant_id"],
        "exam_topic": exam_topic,
        "exam_status": "FAIL" if terminated else "COMPLETED",
        "passed": passed,
        "termination_type": current["termination_type"],
        "termination_reason": current["termination_reason"],
        "warnings_count": current["warnings_count"],
        "event_count": len(db.list_events(current["session_id"], limit=10000)),
        "submitted_at": db.now_iso(),
        "summary": scored["summary"],
    }
    full_result = {**result_for_client, "answers_detail": scored["answers_detail"]}
    db.update_session(
        current["session_id"],
        status="TERMINATED" if terminated else "COMPLETED",
        ended_at=current["ended_at"] or db.now_iso(),
        answers_json=json.dumps(safe_answers),
        result_json=json.dumps(full_result),
    )
    return result_for_client


# ==================== API Dashboard Pengawas ====================
@app.get("/api/admin/sessions", dependencies=[Depends(_require_admin)])
def admin_sessions() -> list:
    now = time.time()
    rows = db.list_sessions()
    for r in rows:
        r["seconds_since_heartbeat"] = round(now - r.pop("last_heartbeat"), 1)
        result = json.loads(r.pop("result_json") or "null")
        r["score_percentage"] = result["summary"]["score_percentage"] if result else None
    return rows


@app.get("/api/admin/events", dependencies=[Depends(_require_admin)])
def admin_events(session_id: Optional[str] = None, since_id: int = 0, limit: int = 200) -> list:
    rows = db.list_events(session_id, since_id, min(limit, 1000))
    for r in rows:
        r["details"] = json.loads(r.pop("details_json") or "{}")
        r["verify"] = json.loads(r.pop("verify_json") or "{}")
        r["has_photo"] = bool(r.pop("evidence_path"))
    return rows


@app.get("/api/admin/evidence/{event_id}", dependencies=[Depends(_require_admin)])
def admin_evidence(event_id: int) -> FileResponse:
    with db.connect() as conn:
        row = conn.execute("SELECT evidence_path FROM events WHERE id = ?", (event_id,)).fetchone()
    if row is None or not row["evidence_path"]:
        raise HTTPException(404, "Photo not found.")
    rel = Path(row["evidence_path"])
    cand_base = (config.BASE_DIR / rel).resolve()
    ev_root = config.EVIDENCE_DIR.resolve()
    path = cand_base if ev_root in cand_base.parents else (config.EVIDENCE_DIR / rel).resolve()
    if ev_root not in path.parents or not path.exists():
        raise HTTPException(404, "Photo not found.")
    return FileResponse(path, media_type="image/jpeg")


@app.get("/api/admin/participants", dependencies=[Depends(_require_admin)])
def admin_participants() -> list:
    return db.list_participants()


@app.post("/api/admin/participants/import", dependencies=[Depends(_require_admin)])
def admin_import_participants() -> Dict[str, int]:
    return {"imported": db.import_participants_csv()}


@app.post("/api/admin/participants/{participant_id}/reset", dependencies=[Depends(_require_admin)])
def admin_reset(participant_id: str) -> Dict[str, bool]:
    db.reset_participant(participant_id.upper())
    return {"ok": True}


class TerminateRequest(BaseModel):
    reason: str = "Terminated by proctor."


@app.post("/api/admin/sessions/{session_id}/terminate", dependencies=[Depends(_require_admin)])
def admin_terminate(session_id: str, body: TerminateRequest) -> Dict[str, bool]:
    session = db.get_session(session_id)
    if session is None:
        raise HTTPException(404, "Session not found.")
    if session["status"] in ("ACTIVE", "DISCONNECTED"):
        _terminate(session, "PROCTOR_TERMINATED", body.reason)
        _store_event(session, "PROCTOR_TERMINATED", body.reason, action=policy.ACTION_TERMINATE)
    return {"ok": True}


def _extract_participants_csv_rows(archived_participants: list) -> list:
    """Extract matching participant rows from participants.csv, falling back to DB info."""
    csv_by_id: Dict[str, Dict[str, str]] = {}
    if config.PARTICIPANTS_CSV_PATH.exists():
        with open(config.PARTICIPANTS_CSV_PATH, newline="", encoding="utf-8-sig") as f:
            for rec in csv.DictReader(f):
                pid = (rec.get("participant_id") or "").strip().upper()
                if pid:
                    csv_by_id[pid] = {
                        "participant_id": pid,
                        "name": (rec.get("name") or "").strip(),
                        "exam_code": (rec.get("exam_code") or "").strip(),
                    }
    rows = []
    for p in archived_participants:
        pid = p["participant_id"]
        base = csv_by_id.get(pid, {
            "participant_id": pid,
            "name": p.get("name", ""),
            "exam_code": p.get("exam_code", ""),
        })
        rows.append({**base, "latest_status": p.get("latest_status", "")})
    return rows


@app.post("/api/admin/archive", dependencies=[Depends(_require_admin)])
def admin_archive() -> Dict[str, Any]:
    """Archive COMPLETED/TERMINATED participants, their evidence, and their per-participant logs."""
    data = db.get_archivable_records()
    eligible = data["participants"]
    if not eligible:
        return {"archived_count": 0, "archive_folder": None, "participants": []}

    config.ARCHIVE_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    dest = config.ARCHIVE_DIR / stamp
    suffix = 1
    while dest.exists():
        dest = config.ARCHIVE_DIR / f"{stamp}_{suffix}"
        suffix += 1
    ev_dest_root = dest / "evidence"
    logs_dest_root = dest / "logs"
    dest.mkdir(parents=True, exist_ok=True)
    ev_dest_root.mkdir(parents=True, exist_ok=True)
    logs_dest_root.mkdir(parents=True, exist_ok=True)

    csv_rows = _extract_participants_csv_rows(eligible)
    with open(dest / "participants.csv", "w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=["participant_id", "name", "exam_code", "latest_status"])
        writer.writeheader()
        writer.writerows(csv_rows)

    summary_payload = {
        "archived_at": db.now_iso(),
        "participants": csv_rows,
        "sessions": [
            {
                "session_id": s["session_id"],
                "participant_id": s["participant_id"],
                "status": s["status"],
                "started_at": s["started_at"],
                "ended_at": s["ended_at"],
                "warnings_count": s["warnings_count"],
                "termination_type": s["termination_type"],
                "termination_reason": s["termination_reason"],
                "result": json.loads(s["result_json"]) if s.get("result_json") else None,
            }
            for s in data["sessions"]
        ],
        "events_count": len(data["events"]),
    }
    (dest / "sessions_summary.json").write_text(
        json.dumps(summary_payload, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    archived_pids = []
    for p in eligible:
        pid = p["participant_id"]
        archived_pids.append(pid)
        ev_src = config.participant_evidence_dir(pid)
        if ev_src.exists() and ev_src.is_dir():
            shutil.move(str(ev_src), str(ev_dest_root / ev_src.name))
        log_src = config.participant_log_path(pid)
        if log_src.exists() and log_src.is_file():
            shutil.move(str(log_src), str(logs_dest_root / log_src.name))

    db.mark_archived(archived_pids)
    return {
        "archived_count": len(archived_pids),
        "archive_folder": dest.name,
        "participants": archived_pids,
    }


@app.get("/api/admin/proctoring-config", dependencies=[Depends(_require_admin)])
def admin_get_proctoring_config() -> Dict[str, Any]:
    return config.get_proctoring_config()


@app.put("/api/admin/proctoring-config", dependencies=[Depends(_require_admin)])
def admin_update_proctoring_config(patch: Dict[str, Any]) -> Dict[str, Any]:
    return config.update_proctoring_config(patch)


@app.post("/api/admin/proctoring-config/reset", dependencies=[Depends(_require_admin)])
def admin_reset_proctoring_config() -> Dict[str, Any]:
    return config.reset_proctoring_config()


@app.get("/")
def root() -> RedirectResponse:
    return RedirectResponse("/dashboard")


@app.get("/dashboard")
def dashboard() -> FileResponse:
    return FileResponse(config.STATIC_DIR / "dashboard.html")


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host=config.HOST, port=config.PORT)
