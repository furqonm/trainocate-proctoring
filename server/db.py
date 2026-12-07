"""Penyimpanan SQLite: peserta, sesi ujian, dan event pelanggaran."""

from contextlib import contextmanager
import csv
import json
import sqlite3
import threading
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional

import config

_lock = threading.RLock()

SCHEMA = """
CREATE TABLE IF NOT EXISTS participants (
    participant_id TEXT PRIMARY KEY,
    name TEXT NOT NULL DEFAULT '',
    exam_code TEXT NOT NULL DEFAULT '',
    enabled INTEGER NOT NULL DEFAULT 1,
    archived INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS sessions (
    session_id TEXT PRIMARY KEY,
    token TEXT NOT NULL UNIQUE,
    participant_id TEXT NOT NULL,
    status TEXT NOT NULL,              -- ACTIVE | DISCONNECTED | COMPLETED | TERMINATED | RESET
    started_at TEXT NOT NULL,
    last_heartbeat REAL NOT NULL,
    ended_at TEXT,
    warnings_count INTEGER NOT NULL DEFAULT 0,
    termination_type TEXT,
    termination_reason TEXT,
    client_info TEXT,
    questions_json TEXT,
    answers_json TEXT,
    result_json TEXT,
    archived INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL,
    participant_id TEXT NOT NULL,
    client_event_id TEXT,
    received_at TEXT NOT NULL,
    client_timestamp TEXT,
    event_type TEXT NOT NULL,
    severity TEXT NOT NULL,
    action TEXT NOT NULL,
    reason TEXT,
    confidence REAL,
    details_json TEXT,
    evidence_path TEXT,
    verify_status TEXT NOT NULL DEFAULT 'N/A',  -- N/A | PENDING | CONFIRMED | NOT_CONFIRMED | UNAVAILABLE | ERROR
    verify_json TEXT,
    UNIQUE (session_id, client_event_id)
);
"""


def now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")


@contextmanager
def connect() -> Iterator[sqlite3.Connection]:
    conn = sqlite3.connect(config.DB_PATH, check_same_thread=False, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        with conn:
            yield conn
    finally:
        conn.close()


def init_db() -> None:
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    with _lock, connect() as conn:
        conn.executescript(SCHEMA)
        p_cols = {row["name"] for row in conn.execute("PRAGMA table_info(participants)").fetchall()}
        if "archived" not in p_cols:
            conn.execute("ALTER TABLE participants ADD COLUMN archived INTEGER NOT NULL DEFAULT 0")
        s_cols = {row["name"] for row in conn.execute("PRAGMA table_info(sessions)").fetchall()}
        if "questions_json" not in s_cols:
            conn.execute("ALTER TABLE sessions ADD COLUMN questions_json TEXT")
        if "archived" not in s_cols:
            conn.execute("ALTER TABLE sessions ADD COLUMN archived INTEGER NOT NULL DEFAULT 0")


def _row(r: Optional[sqlite3.Row]) -> Optional[Dict[str, Any]]:
    return dict(r) if r is not None else None


# ==================== Peserta ====================
def import_participants_csv(path: Path = config.PARTICIPANTS_CSV_PATH) -> int:
    """Upsert peserta dari CSV (kolom: participant_id,name,exam_code)."""
    if not path.exists():
        return 0
    count = 0
    with _lock, connect() as conn, open(path, newline="", encoding="utf-8-sig") as f:
        for rec in csv.DictReader(f):
            pid = (rec.get("participant_id") or "").strip().upper()
            if not pid:
                continue
            conn.execute(
                "INSERT INTO participants (participant_id, name, exam_code) VALUES (?, ?, ?) "
                "ON CONFLICT(participant_id) DO UPDATE SET name=excluded.name, exam_code=excluded.exam_code",
                (pid, (rec.get("name") or "").strip(), (rec.get("exam_code") or "").strip()),
            )
            count += 1
    return count


def get_participant(participant_id: str) -> Optional[Dict[str, Any]]:
    with _lock, connect() as conn:
        return _row(conn.execute("SELECT * FROM participants WHERE participant_id = ?", (participant_id,)).fetchone())


def list_participants() -> List[Dict[str, Any]]:
    with _lock, connect() as conn:
        rows = conn.execute(
            "SELECT p.*, (SELECT status FROM sessions s WHERE s.participant_id = p.participant_id "
            "AND s.archived = 0 ORDER BY started_at DESC LIMIT 1) AS last_status "
            "FROM participants p WHERE p.archived = 0 ORDER BY participant_id"
        ).fetchall()
        return [dict(r) for r in rows]


# ==================== Sesi ====================
def latest_session_for(participant_id: str) -> Optional[Dict[str, Any]]:
    with _lock, connect() as conn:
        return _row(conn.execute(
            "SELECT * FROM sessions WHERE participant_id = ? AND status != 'RESET' AND archived = 0 "
            "ORDER BY started_at DESC LIMIT 1",
            (participant_id,),
        ).fetchone())


def create_session(
    session_id: str,
    token: str,
    participant_id: str,
    client_info: Dict[str, Any],
    now_epoch: float,
    questions_json: str = "[]",
) -> None:
    with _lock, connect() as conn:
        conn.execute(
            "INSERT INTO sessions (session_id, token, participant_id, status, started_at, last_heartbeat, client_info, questions_json) "
            "VALUES (?, ?, ?, 'ACTIVE', ?, ?, ?, ?)",
            (session_id, token, participant_id, now_iso(), now_epoch, json.dumps(client_info), questions_json),
        )


def get_session_by_token(token: str) -> Optional[Dict[str, Any]]:
    with _lock, connect() as conn:
        return _row(conn.execute("SELECT * FROM sessions WHERE token = ?", (token,)).fetchone())


def get_session(session_id: str) -> Optional[Dict[str, Any]]:
    with _lock, connect() as conn:
        return _row(conn.execute("SELECT * FROM sessions WHERE session_id = ?", (session_id,)).fetchone())


SESSION_UPDATABLE_COLS = frozenset({
    "status", "last_heartbeat", "ended_at", "warnings_count",
    "termination_type", "termination_reason", "questions_json", "answers_json", "result_json", "archived",
})
EVENT_INSERTABLE_COLS = frozenset({
    "session_id", "participant_id", "client_event_id", "received_at",
    "client_timestamp", "event_type", "severity", "action", "reason",
    "confidence", "details_json", "evidence_path", "verify_status",
})


def update_session(session_id: str, **fields: Any) -> None:
    if not fields:
        return
    unknown = set(fields.keys()) - SESSION_UPDATABLE_COLS
    if unknown:
        raise ValueError(f"Disallowed session columns: {unknown}")
    cols = ", ".join(f"{k} = ?" for k in fields)
    with _lock, connect() as conn:
        conn.execute(f"UPDATE sessions SET {cols} WHERE session_id = ?", (*fields.values(), session_id))


def list_sessions() -> List[Dict[str, Any]]:
    with _lock, connect() as conn:
        rows = conn.execute(
            "SELECT s.session_id, s.participant_id, p.name, s.status, s.started_at, s.ended_at, s.last_heartbeat, "
            "s.warnings_count, s.termination_type, s.termination_reason, s.result_json, "
            "(SELECT COUNT(*) FROM events e WHERE e.session_id = s.session_id) AS event_count "
            "FROM sessions s LEFT JOIN participants p ON p.participant_id = s.participant_id "
            "WHERE s.archived = 0 ORDER BY s.started_at DESC"
        ).fetchall()
        return [dict(r) for r in rows]


def stale_active_sessions(cutoff_epoch: float) -> List[Dict[str, Any]]:
    with _lock, connect() as conn:
        rows = conn.execute(
            "SELECT * FROM sessions WHERE status = 'ACTIVE' AND archived = 0 AND last_heartbeat < ?",
            (cutoff_epoch,),
        ).fetchall()
        return [dict(r) for r in rows]


def reset_participant(participant_id: str) -> None:
    """Izinkan peserta login ulang (sesi lama ditandai RESET, event tetap tersimpan)."""
    with _lock, connect() as conn:
        conn.execute(
            "UPDATE sessions SET status = 'RESET', ended_at = COALESCE(ended_at, ?) WHERE participant_id = ?",
            (now_iso(), participant_id),
        )


# ==================== Event ====================
def find_event(session_id: str, client_event_id: str) -> Optional[Dict[str, Any]]:
    with _lock, connect() as conn:
        return _row(conn.execute(
            "SELECT * FROM events WHERE session_id = ? AND client_event_id = ?", (session_id, client_event_id)
        ).fetchone())


def insert_event(rec: Dict[str, Any]) -> int:
    unknown = set(rec.keys()) - EVENT_INSERTABLE_COLS
    if unknown:
        raise ValueError(f"Disallowed event columns: {unknown}")
    cols = ", ".join(rec.keys())
    marks = ", ".join("?" for _ in rec)
    with _lock, connect() as conn:
        cur = conn.execute(f"INSERT INTO events ({cols}) VALUES ({marks})", tuple(rec.values()))
        return int(cur.lastrowid)


def update_event_verification(event_id: int, status: str, result: Dict[str, Any]) -> None:
    with _lock, connect() as conn:
        conn.execute(
            "UPDATE events SET verify_status = ?, verify_json = ? WHERE id = ?", (status, json.dumps(result), event_id)
        )


def list_events(session_id: Optional[str] = None, since_id: int = 0, limit: int = 200) -> List[Dict[str, Any]]:
    with _lock, connect() as conn:
        if session_id:
            rows = conn.execute(
                "SELECT e.* FROM events e JOIN sessions s ON s.session_id = e.session_id "
                "WHERE e.session_id = ? AND s.archived = 0 AND e.id > ? ORDER BY e.id DESC LIMIT ?",
                (session_id, since_id, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT e.* FROM events e JOIN sessions s ON s.session_id = e.session_id "
                "WHERE s.archived = 0 AND e.id > ? ORDER BY e.id DESC LIMIT ?",
                (since_id, limit),
            ).fetchall()
        return [dict(r) for r in rows]


def get_archivable_records() -> Dict[str, Any]:
    """Return unarchived participants whose latest session is COMPLETED or TERMINATED, plus their sessions/events."""
    with _lock, connect() as conn:
        participants = [
            dict(r) for r in conn.execute(
                "SELECT p.*, ("
                "  SELECT s.status FROM sessions s WHERE s.participant_id = p.participant_id AND s.archived = 0 "
                "  ORDER BY s.started_at DESC, s.rowid DESC LIMIT 1"
                ") AS latest_status "
                "FROM participants p WHERE p.archived = 0 ORDER BY p.participant_id"
            ).fetchall()
        ]
        eligible = [p for p in participants if p.get("latest_status") in ("COMPLETED", "TERMINATED")]
        if not eligible:
            return {"participants": [], "sessions": [], "events": []}
        pids = [p["participant_id"] for p in eligible]
        placeholders = ", ".join("?" for _ in pids)
        sessions = [
            dict(r) for r in conn.execute(
                f"SELECT * FROM sessions WHERE participant_id IN ({placeholders}) AND archived = 0 "
                "ORDER BY started_at ASC",
                tuple(pids),
            ).fetchall()
        ]
        sids = [s["session_id"] for s in sessions]
        events: List[Dict[str, Any]] = []
        if sids:
            s_placeholders = ", ".join("?" for _ in sids)
            events = [
                dict(r) for r in conn.execute(
                    f"SELECT * FROM events WHERE session_id IN ({s_placeholders}) ORDER BY id ASC",
                    tuple(sids),
                ).fetchall()
            ]
        return {"participants": eligible, "sessions": sessions, "events": events}


def mark_archived(participant_ids: List[str]) -> None:
    """Mark participants and their unarchived sessions as archived."""
    if not participant_ids:
        return
    placeholders = ", ".join("?" for _ in participant_ids)
    with _lock, connect() as conn:
        conn.execute(
            f"UPDATE participants SET archived = 1 WHERE participant_id IN ({placeholders})",
            tuple(participant_ids),
        )
        conn.execute(
            f"UPDATE sessions SET archived = 1 WHERE participant_id IN ({placeholders}) AND archived = 0",
            tuple(participant_ids),
        )
