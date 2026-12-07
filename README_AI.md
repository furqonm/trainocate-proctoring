# AI Assistant Onboarding Guide (`README_AI.md`)

Quick-start architectural reference for **Antigravity**, **Claude**, or other AI coding agents inspecting `trainocate-proctoring` on a new machine.
*(Companion docs: `_release/README_USER.md` for exam candidates, `_release/README_ADMIN.md` for IT admins & proctors.)*

---

## 1. What This Project Does

**Trainocate SecureExam Proctor** is a two-part Windows exam proctoring system:
1. **Desktop Client (`src/` + `src-tauri/` + `_release/`)**: A Tauri v2 (Rust + React/TypeScript) lockdown exam app with client-side MediaPipe AI (`FaceLandmarker`, `ObjectDetector`, `PoseLandmarker`) and Web Audio speech detection.
2. **Local Proctoring Server (`server/`)**: A FastAPI + SQLite + optional YOLO11s verification server with a live Proctor Dashboard (`/dashboard`).

---

## 2. Directory Map

| Path | Role |
|---|---|
| `src/App.tsx` | Top-level exam state machine (`login` -> `exam` -> `summary`). |
| `src/components/LoginCheckScreen.tsx` | Candidate ID check, webcam/mic selector, 4-row System Check (`Participant Detection`, `Clean Desk Area`, `Proctoring Server`, `Monitor / Display`), and Exam Info Confirmation popup (`Yes` starts exam; `Cancel` submits a cancellation reason to `POST /api/session/cancel`). |
| `src/components/ExamInterface.tsx` | 20-question exam UI, timer, question navigator, 2-miss-tolerant heartbeat, tiered warning banners, and termination modal. |
| `src/components/ResultSummaryScreen.tsx` | Displays server-graded score/breakdown or local fallback status (`PendingSubmission`). |
| `src/hooks/useProctoring.ts` | Loads `FaceLandmarker` + `ObjectDetector` immediately on startup; loads `PoseLandmarker` only during active exam (`detectViolations = true`). Runs 2 FPS inference + Web Audio RMS speech detection. |
| `src/proctoring/rules.ts` | Pure proctoring logic: dynamic `ProctoringConfig`, `filterObjects`, pose heuristics (`checkHandNearFace`, `checkHandRaised`, `checkStanding`), and `createTemporalTracker` (sliding window + cooldown). |
| `src/services/proctorApi.ts` | HTTP client with `retryWithBackoff` (exponential backoff + jitter) and offline `localStorage` event queue (`flushEventQueue`). |
| `src/services/tauriBridge.ts` | Wrapper around Tauri v2 Rust commands (falls back cleanly in browser dev mode). |
| `src-tauri/src/main.rs` | Tauri window lockdown (`fullscreen`, `always_on_top`, `DisableTaskMgr` registry), monitor count, focus-loss events, and guaranteed OS unlock on `unlock_and_exit` / `RunEvent::Exit`. |
| `src-tauri/src/keyboard_hook.rs` | Windows `WH_KEYBOARD_LL` hook blocking all keystrokes during active exam. |
| `src-tauri/src/storage.rs` | Local fallback report writer (`exam_report_<ID>.json`) if server submit fails offline. |
| `public/mediapipe/` | Local offline MediaPipe WASM runtime + `.task` / `.tflite` models (no CDN needed at runtime). |
| `_release/` | Release package containing `SecureExam-Proctor.exe` (candidate client) plus `install_server.bat` (Windows) and `install_server.sh` (Linux) all-in-one setup installers. |
| `server/main.py` | FastAPI endpoints for auth, questions (no answer keys), events + JPEG upload, heartbeat, cancel, submit, and admin dashboard APIs. |
| `server/config.py` | Server settings, tiered `EVENT_SEVERITY`, generous `HEARTBEAT_TIMEOUT_SECONDS = 45` baseline, and persisted `proctoring_config.json` management (`get/update/reset_proctoring_config`). |
| `server/sanitizer.py` | Strict sanitization & validation of all client payloads (IDs, event types, metadata size, confidence bounds, answers `A-D`, JPEG magic bytes `\xff\xd8`, control-char stripping). |
| `server/db.py` | Thread-safe SQLite wrapper (`@contextmanager` closing connections cleanly on Windows + column allowlists). |
| `server/policy.py` | Pure policy decision logic (`SEVERE` -> terminate, `WARNING` -> accumulate up to `max_warnings`, `INFO` -> log) and answer scoring. |
| `server/verifier.py` | Background `YOLO11s` worker (`server/models/yolo11s.pt`) re-verifying uploaded JPEG evidence photos (`CONFIRMED` / `NOT_CONFIRMED`). |
| `server/static/dashboard.html` | English Proctor Dashboard (`/dashboard`) with live sessions, participant reset, evidence zoom, and **Detection Settings** modal. |

---

## 3. Running Locally on a New Machine

### A. Start the Server (`server/`)
Use the all-in-one installer (`_release\install_server.bat` on Windows or `_release/install_server.sh` on Linux), or run manually:
```powershell
cd server
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt httpx
.\.venv\Scripts\python.exe main.py
```
- **Proctor Dashboard**: `http://localhost:8000/dashboard` (default token: `admin-dev`, override via `PROCTOR_ADMIN_TOKEN`).
- **Participants**: Edit `server/data/participants.csv` (`DEMO1234`, `TRN0001`, `TRN0002`, `TRN0003` included).
- **Questions & Answer Keys**: Stored strictly on the server as 10-question files in `server/data/questions/<EXAM-CODE>-<NN>.json` (`GCP-DE-01..10.json` and `GCP-AAI-01..10.json`). On login, the server samples 5 files (50 questions) matching `exam_code` and persists them to `sessions.questions_json`; the client (`src/App.tsx`) shuffles question order + A-B-C-D options while mapping back to original keys on submit. `ResultSummaryScreen.tsx` displays score + correct/wrong counts only (no answer breakdown).

### B. Run the Client
- **Portable Desktop App (recommended for demo/exam)**:
  Run `_release\SecureExam-Proctor.exe` (baked with `.env` -> `VITE_PROCTOR_SERVER_URL=http://127.0.0.1:8000`).
  *If running the server on another LAN IP, update `.env` and rebuild via `npm run tauri build -- --no-bundle`.*
- **Browser Dev Mode (no OS/keyboard lock)**:
  Run `npm install` (if `node_modules/` is absent) then `npm run dev` -> open `http://localhost:1420/`.

---

## 4. Key Behavioral & Security Guarantees

1. **Network Tolerance & Exponential Backoff**:
   - `DISCONNECTED` sessions (no heartbeat for `45s` by default) **never** automatically fail or terminate an exam; reconnecting restores `ACTIVE`, and submitting while `DISCONNECTED` still scores normally.
   - Client API calls and offline queue flushing use exponential backoff with jitter (`src/services/proctorApi.ts`).
2. **Server-Controlled Detection Sensitivity**:
   - All thresholds (including `eye_glance = 0.62`, `min_occurrences_by_type`, `cooldown_ms`, `heartbeat_timeout_seconds`, `max_warnings`) can be tuned live from `/dashboard` -> **Detection Settings**.
   - Clients fetch `GET /api/proctoring/config` during pre-check and `POST /api/auth/verify` before starting the exam.
3. **Server-Side Exploit Sanitization**:
   - All client inputs are validated in `server/sanitizer.py` before reaching SQLite, disk, or logs: regex-checked identifiers (preventing path traversal in `evidence/` filenames), JPEG magic-byte verification (`\xff\xd8`), strict answer-map validation (`A-D` or `null`), size caps, control-character stripping, SQL column allowlists (`server/db.py`), and HTTP security headers (`X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`).
4. **Per-Participant Storage & Archiving**:
   - Event logs are written per participant to `server/logs/<PARTICIPANT_ID>.jsonl` and evidence photos to `server/evidence/<PARTICIPANT_ID>/<ts>_<session_id>_<event_type>.jpg`.
   - `POST /api/admin/archive` (triggered via **Archive Completed/Terminated** on `/dashboard`) moves `COMPLETED`/`TERMINATED` participants' extracted `participants.csv`, `sessions_summary.json`, `evidence/<PARTICIPANT_ID>/`, and `logs/<PARTICIPANT_ID>.jsonl` into `server/archive/<TIMESTAMP>/` and marks them `archived = 1` in SQLite so the dashboard only shows unarchived participants.

---

## 5. Question Bank Generation Guide (For AI Assistants)

When asked to generate or expand exam questions, follow these **strict rules** so the server's randomizer, client shuffler, and server-side grader work without collisions:

1. **File Location & Naming Convention**:
   - Save files inside `server/data/questions/` using the exact pattern:
     `<EXAM-CODE>-<NN>.json` (e.g., `GCP-DE-01.json` .. `GCP-DE-10.json`, `GCP-AAI-01.json` .. `GCP-AAI-10.json`).
   - `<EXAM-CODE>` must match `^[A-Z0-9_-]{2,32}$` and match `exam_code` in `server/data/participants.csv`.
   - `<NN>` is a sequential zero-padded number (`01`, `02`, `03`, ...).
   - If introducing a **new** `<EXAM-CODE>`, register its human-readable title in `EXAM_TOPICS` inside `server/config.py`.

2. **Questions Per File & Sampling Rule**:
   - Every `.json` file must contain **exactly 10 questions** (a JSON array of 10 objects).
   - Provide **at least 5 files** per `<EXAM-CODE>` (recommended **10 files = 100 questions** per topic), because on login `policy.load_exam_questions()` randomly picks `QUESTION_FILES_PER_EXAM` (default `5`) `<EXAM-CODE>-*.json` files to assemble a **50-question** session.

3. **JSON Schema & Option-Shuffling Rules**:
   - Each question object must use this exact structure:
     ```json
     [
       {
         "id": 1,
         "question": "Scenario-based or technical question text...",
         "options": {
           "A": "First option text",
           "B": "Second option text",
           "C": "Third option text",
           "D": "Fourth option text"
         },
         "correct_answer": "A"
       }
     ]
     ```
   - **`id` (integer)**: Must be **unique across all files** for the same `<EXAM-CODE>` (and ideally globally unique across all topics, e.g., `1–100` for `GCP-DE`, `101–200` for `GCP-AAI`). Duplicate `id` values across sampled files will overwrite answers in `answers[str(q["id"])]`.
   - **`options`**: Must have exact keys `"A"`, `"B"`, `"C"`, `"D"`. **Never** write positional wording like `"Both A and B"` or `"All of the above"` because the client shuffles option order `A–D` on every attempt.
   - **`correct_answer`**: Must be `"A"`, `"B"`, `"C"`, or `"D"`, referencing the unshuffled key in `options`. The client maps shuffled selections back to the original key before submitting to `POST /api/session/submit`.
   - **Confidentiality**: Never send `correct_answer` to the client or re-enable per-question answer breakdown (`SHOW_ANSWER_KEY_AFTER_EXAM` remains `False`).

4. **Post-Generation Validation**:
   - Verify every generated file parses as valid UTF-8 JSON with 10 items, unique integer `id`s, exact `"A"`–`"D"` keys, and valid `correct_answer`.
   - Run the server test suite to confirm question loading and grading still pass.

---

## 6. Automated Verification Commands

```powershell
# Server unit, API, config, and exploit-sanitization tests
cd server
.\.venv\Scripts\python.exe -m unittest discover -s tests -v

# Client TypeScript + Vite build check
cd ..
npm run build
```
