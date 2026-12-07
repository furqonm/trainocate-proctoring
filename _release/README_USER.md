# Trainocate Secure Exam — Candidate Guide (`README_USER.md`)

Welcome to **Trainocate Secure Exam**. Please read this guide carefully before starting your proctored examination.

---

## 1. Before You Begin (Environment & Hardware Checklist)

Make sure your laptop and room meet all requirements below before opening the application:

- **Single Monitor Only**: Disconnect any external monitors, projectors, or wireless displays. Only **1 display** is permitted.
- **Working Webcam & Microphone**: Connect and enable your webcam and microphone.
- **Well-Lit, Quiet Room**: Sit facing a light source so your face is clearly visible. Keep the room quiet; speaking out loud during the exam is flagged.
- **Clean Desk Area**: Remove **all mobile phones, books, notebooks, papers, and secondary laptops/tablets** from your desk and camera view.
- **Mouse Required**: Once the exam begins, **your keyboard is completely locked**. All navigation and answer selection are performed using your **mouse / trackpad**.
- **Close Background Apps**: Close chat apps, browsers, screen recorders, and notification popups that could steal window focus during the exam.

---

## 2. Launching & Verifying Your System

1. Double-click **`SecureExam-Proctor.exe`** inside the `_release/` folder.
2. Enter the **Participant ID** given to you by the proctor (for example, `DEMO1234` or `TRN0001`).
3. Select your preferred **Webcam** and **Microphone** from the dropdown menus and confirm your face appears in **Camera Preview** (`● Ready`) and **Microphone Level** (`Active`).
4. Ensure all 4 items under **System Check** display a green checkmark (`✓`):
   - **Participant Detection**: `✓ 1 Participant Detected`
   - **Clean Desk Area**: `✓ No phone / book / extra screen`
   - **Proctoring Server**: `✓ Connected`
   - **Monitor / Display**: `✓ 1 Display (Compliant)`
5. Click **`Start Exam →`**.

---

## 3. Exam Information Confirmation & Cancellation

After clicking **`Start Exam →`**, an **Exam Information & Confirmation** popup appears showing:
- Exam Topic, Participant Name & ID, Duration, Total Questions, Question Type, Passing Grade, and Keyboard Lock notice.

You have two choices:
- **Click `Yes`**: Your exam timer starts immediately and your computer enters **fullscreen lockdown mode**.
- **Click `Cancel`**: If you are not ready or selected the wrong session, enter your **Cancellation Reason** and click **`Submit Cancellation`**. The exam will **not** start, your keyboard/screen will remain unlocked, and your reason will be recorded for the proctor.

---

## 4. Rules During the Exam

| Rule Category | Examples | Consequence |
|---|---|---|
| **Severe Violations** | Another person entering camera view, leaving your seat / disappearing from camera, mobile phone or book/notes detected, switching windows / losing app focus, connecting a second monitor | **Immediate exam termination (`FAIL`)** |
| **Warnings** | Repeatedly turning your head left/right, tilting up/down, sustained glancing away from the screen, holding your hand over your face/ear, speaking out loud, standing up, extra screen visible in background | **Warning banner (`1/3`, `2/3`)** — reaching the maximum warning limit automatically terminates the exam (`FAIL`) |
| **Need Assistance** | Raising one hand clearly above eye level | Sends an **Assistance Request** notification to the proctor (not counted as a violation) |

### Network Glitches or High Latency
- **Temporary Wi-Fi drops or high latency will NOT fail your exam.**
- Keep working normally; the top bar may briefly show `● Offline` while queuing proctoring logs locally, and will automatically re-sync when the connection recovers.
- If the server is still unreachable when you click **`Finish Exam`**, your answers are saved to a local encrypted/JSON backup on your device—**do not close the window until the proctor verifies it**.

---

## 5. Finishing & Unlocking Your Computer

1. Review your answers using the **Question Navigator** on the left sidebar (green = `Answered`, white = `Unanswered`).
2. Click **`Finish Exam`** in the top-right corner (or wait for the countdown timer to reach `00:00`).
3. View your **Exam Results** summary (`PASSED` / `FAIL`, percentage score, correct count, and wrong/blank count).
4. Click **`Close Exam`** at the bottom-right to exit fullscreen, restore full keyboard and Windows Task Manager functionality, and close the application cleanly.
