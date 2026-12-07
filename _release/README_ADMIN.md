# Trainocate Secure Exam — Administrator & Proctor Guide (`README_ADMIN.md`)

Operational and setup guide for **IT Administrators** and **Exam Proctors** running the local proctoring server and distributing the candidate desktop client.

---

## 1. System Overview

```text
[Candidate Laptops: SecureExam-Proctor.exe]  <--- HTTP (LAN / Localhost :8000) --->  [Proctor Server: FastAPI + SQLite + YOLO11s]
  - OS Kiosk Lockdown (Fullscreen + Keyboard Hook)                                    - Candidate Auth & Session Control
  - MediaPipe AI (Face, Object, Pose) + Audio RMS                                     - Live Proctor Dashboard (/dashboard)
  - Exponential Backoff & Offline Event Queue                                         - Live Detection Sensitivity Customization
                                                                                      - Background YOLO11s Photo Verification
```

---

## 2. Starting the Proctoring Server

### Prerequisites
- Windows / Linux / macOS host on the same LAN as candidate laptops
- **Python 3.10+** (tested up to Python 3.14)

### Automated One-Step Setup (Standalone — Recommended)

Both installers inside `_release/` are **self-extracting standalone installers**: even if you copy **only** `install_server.bat` (or `install_server.sh`) or **only the `_release/` folder** to a fresh server machine, it will automatically extract the complete server package into `./server/` (or use `../server` when run inside the full repo).

- **Windows**: Copy `install_server.bat` (or `_release/`) to the server machine and double-click `install_server.bat` (or run from Command Prompt / PowerShell):
  ```powershell
  .\install_server.bat
  ```
- **Linux (Ubuntu / Debian / RHEL)**: Copy `install_server.sh` (or `_release/`) to the server machine and run:
  ```bash
  chmod +x install_server.sh
  ./install_server.sh          # add --service with sudo to install systemd service
  ```

Both installers automatically verify Python 3.10+, extract server source if standalone, create `server/.venv`, install all dependencies, download `models/yolo11s.pt`, run the server test suite, configure firewall port `8000` (when run with elevated privileges), and generate `start_server.bat` / `start_server.sh`.

### Manual Setup (Optional)
```powershell
cd server
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt httpx
```

*(Note: `server/models/yolo11s.pt` is pre-installed for automated server-side photo re-verification. If omitted, the server still runs normally and marks YOLO verification as `UNAVAILABLE`.)*

### Running the Server
```powershell
cd server
.\.venv\Scripts\python.exe main.py
```

- **Server Listen Address**: `0.0.0.0:8000` (override with `PROCTOR_HOST` and `PROCTOR_PORT` env vars).
- **Proctor Dashboard URL**: `http://localhost:8000/dashboard`
- **Default Admin Token**: `admin-dev` *(For production exams, set a strong token before starting: `$env:PROCTOR_ADMIN_TOKEN = "your-secret-token"`).*
- **Windows Firewall (LAN Exams)**: Allow inbound TCP port `8000` so candidate laptops on the same Wi-Fi/LAN can connect.

---

## 3. Managing Participants & Exam Questions

### Participants (`server/data/participants.csv`)
Edit `server/data/participants.csv` with columns `participant_id,name,exam_code`:
```csv
participant_id,name,exam_code
DEMO1234,Peserta Demo,GCP-DE
TRN0001,Budi Santoso,GCP-DE
```
- If the server is already running, click **`Reload participants.csv`** on the Proctor Dashboard to import changes immediately without restarting.
- Each `participant_id` can only be used for **one active/completed session** at a time. To let a candidate re-login (after completion, cancellation, disconnection, or termination), click **`Reset`** next to their ID on the dashboard.

### Exam Questions (`server/data/questions/<EXAM-CODE>-<SERIAL>.json`)
- Question banks are split into files of **10 questions each** named `<EXAM-CODE>-<NN>.json` (included: `GCP-DE-01.json`–`GCP-DE-10.json` for Google Cloud Data Engineering, and `GCP-AAI-01.json`–`GCP-AAI-10.json` for Agentic AI on Google Cloud).
- On each login, the server reads the candidate's `exam_code` from `participants.csv` and randomly samples **5 files (50 questions)** for that session. The client shuffles both question order and A–B–C–D option order per attempt.
- **Security Note**: Answer keys are **never** sent to the client `.exe`, and the post-exam screen only displays total score, correct count, and wrong count (no per-question answer breakdown).
- Exam metadata (`EXAM_TOPICS`, `QUESTION_FILES_PER_EXAM`, `EXAM_DURATION_SECONDS`, `PASSING_GRADE`) can be configured in `server/config.py`.

---

## 4. Using the Proctor Dashboard (`/dashboard`)

1. Open `http://localhost:8000/dashboard` and sign in with your admin token.
2. **Exam Sessions**:
   - Monitor live candidate `STATUS` (`ACTIVE`, `DISCONNECTED`, `COMPLETED`, `TERMINATED`, `CANCELLED`), warning count, event count, last heartbeat age, and final score.
   - Click any session row to filter the **Violation Log** to that candidate.
   - Click **`Terminate`** on an active session to remotely stop a candidate's exam (delivered to the client on the next heartbeat within ~5 seconds).
3. **Violation Log**:
   - Displays real-time annotated JPEG snapshots (click any photo to zoom), event type, severity (`SEVERE`, `WARNING`, `INFO`), candidate cancellation reasons (`EXAM_CANCELLED`), and **YOLO11s verification status** (`CONFIRMED` / `NOT_CONFIRMED`).
4. **Archiving Completed / Terminated Participants**:
   - Click **`Archive Completed/Terminated`** in the top-right header to archive all candidates whose latest session is `COMPLETED` or `TERMINATED`.
   - Each archive run creates a timestamped folder `server/archive/<YYYYMMDD_HHMMSS>/` containing:
     - `participants.csv` (extracted candidate info for archived participants)
     - `sessions_summary.json` (archived session & score summary)
     - `evidence/<PARTICIPANT_ID>/` (moved evidence photos for archived participants)
     - `logs/<PARTICIPANT_ID>.jsonl` (moved per-participant event log streams)
   - Candidates who have **not logged in**, or whose session is `ACTIVE`, `DISCONNECTED`, or `CANCELLED`, are **not archived** and remain visible on the dashboard.
5. **Detection Settings (Customizing AI Sensitivity & Network Baseline)**:
   - Click **`Detection Settings`** in the top-right header to tune all parameters live:
     - **Policy & Network Baseline**: `Max Warnings` (default `3`), `Heartbeat Interval` (`5s`), `Heartbeat Timeout` (`45s` — prevents false disconnects on high-latency Wi-Fi; `DISCONNECTED` never fails a candidate), `Sliding Window` (`5000ms`), `Cooldown` (`10000ms`).
     - **AI Detection Thresholds**: `Eye Glance Threshold` (default `0.62`), `Head Yaw`, `Head Pitch Up/Down`, `Speech RMS`, `Hand Near Face Ratio`, `Standing Aspect Ratio`, etc.
     - **Object Confidence & Per-Rule Min Occurrences / Severity**: Adjust minimum hits required inside the sliding window and change any rule between `SEVERE`, `WARNING`, or `INFO`.
   - Click **`Save Settings`**. Settings persist in `server/data/proctoring_config.json` and are automatically fetched by clients before starting an exam.

---

## 5. Configuring & Rebuilding the Client for LAN Deployment

The pre-built `_release\SecureExam-Proctor.exe` points to `http://127.0.0.1:8000` (same-machine testing). To point clients to a dedicated proctor server IP on your LAN (e.g., `http://192.168.1.10:8000`):

1. Edit `.env` in the project root:
   ```ini
   VITE_PROCTOR_SERVER_URL=http://192.168.1.10:8000
   ```
2. Rebuild the portable executable (or let `_release\install_server.bat --rebuild-client` do it automatically):
   ```powershell
   npm install
   npm run tauri build -- --no-bundle
   Copy-Item "src-tauri\target\release\secure-exam-proctor.exe" -Destination "_release\SecureExam-Proctor.exe" -Force
   ```
3. Distribute `_release\SecureExam-Proctor.exe` to candidate Windows laptops (no installation required; WebView2 is built into Windows 10/11).

---

## 6. Offline Fallback Recovery

If the network completely fails when a candidate finishes their exam and exponential-backoff retries cannot reach the server, the client writes a local backup JSON file at:
`%LOCALAPPDATA%\com.secureexam.proctor\exam_report_<PARTICIPANT_ID>.json`
containing the candidate's answers, warnings count, termination state, and proctoring event log.
