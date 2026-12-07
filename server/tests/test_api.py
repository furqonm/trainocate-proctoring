"""Smoke test alur API end-to-end (butuh fastapi + httpx terpasang; otomatis di-skip jika belum).

Jalankan dari folder server/:  python -m unittest discover -s tests
"""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

HAS_DEPS = all(importlib.util.find_spec(m) for m in ("fastapi", "httpx", "multipart"))


@unittest.skipUnless(HAS_DEPS, "fastapi/httpx/python-multipart belum terpasang")
class ApiFlowTest(unittest.TestCase):
    def setUp(self):
        import config

        self.tmp = tempfile.TemporaryDirectory()
        tmp = Path(self.tmp.name)
        self._orig = {k: getattr(config, k) for k in ("DB_PATH", "EVIDENCE_DIR", "LOGS_DIR", "ARCHIVE_DIR", "PROCTORING_CONFIG_PATH", "YOLO_VERIFY_ENABLED")}
        config.DB_PATH = tmp / "t.db"
        config.EVIDENCE_DIR = tmp / "evidence"
        config.LOGS_DIR = tmp / "logs"
        config.ARCHIVE_DIR = tmp / "archive"
        config.PROCTORING_CONFIG_PATH = tmp / "proctoring_config.json"
        config.YOLO_VERIFY_ENABLED = False

        from fastapi.testclient import TestClient
        import main

        self.client_cm = TestClient(main.app)
        self.client = self.client_cm.__enter__()
        self.admin = {"X-Admin-Token": config.ADMIN_TOKEN}
        self.ver_hdr = {"X-Client-Version": config.REQUIRED_CLIENT_VERSION}

    def tearDown(self):
        import config

        self.client_cm.__exit__(None, None, None)
        for k, v in self._orig.items():
            setattr(config, k, v)
        self.tmp.cleanup()

    def _login(self, pid="TRN0001"):
        r = self.client.post("/api/auth/verify", json={"participant_id": pid}, headers=self.ver_hdr)
        self.assertEqual(r.status_code, 200, r.text)
        return {"Authorization": f"Bearer {r.json()['token']}", **self.ver_hdr}

    def _event(self, auth, etype, eid, photo=True):
        files = {"photo": ("x.jpg", b"\xff\xd8fakejpeg", "image/jpeg")} if photo else None
        meta = json.dumps({"type": etype, "reason": etype, "client_event_id": eid})
        return self.client.post("/api/session/events", data={"meta": meta}, files=files, headers=auth).json()

    def test_full_flow(self):
        # ID tidak terdaftar ditolak
        self.assertEqual(self.client.post("/api/auth/verify", json={"participant_id": "NOPE"}, headers=self.ver_hdr).status_code, 404)

        auth = self._login()
        qs = self.client.get("/api/session/questions", headers=auth).json()
        self.assertTrue(qs and "correct_answer" not in qs[0])

        # Login ganda ditolak
        self.assertEqual(self.client.post("/api/auth/verify", json={"participant_id": "TRN0001"}, headers=self.ver_hdr).status_code, 409)

        # 2 peringatan -> warn, event duplikat tidak dihitung, ke-3 -> terminate
        self.assertEqual(self._event(auth, "HEAD_TURN", "a")["action"], "warn")
        self.assertTrue(self._event(auth, "HEAD_TURN", "a")["duplicate"])
        self.assertEqual(self._event(auth, "HAND_NEAR_FACE", "b")["warnings_count"], 2)
        r = self._event(auth, "SPEAKING", "c")
        self.assertEqual((r["action"], r["status"]), ("terminate", "TERMINATED"))

        hb = self.client.post("/api/session/heartbeat", headers=auth).json()
        self.assertEqual(hb["action"], "terminate")

        res = self.client.post("/api/session/submit", json={"answers": {"1": "A"}}, headers=auth).json()
        self.assertEqual(res["exam_status"], "FAIL")
        self.assertEqual(res["termination_type"], "REPEATED_WARNINGS")

        # Dashboard: foto bisa diambil, reset mengizinkan login ulang
        events = self.client.get("/api/admin/events", headers=self.admin).json()
        self.assertEqual(self.client.get(f"/api/admin/evidence/{events[-1]['id']}", headers=self.admin).status_code, 200)
        self.client.post("/api/admin/participants/TRN0001/reset", headers=self.admin)
        self.assertEqual(self.client.post("/api/session/heartbeat", headers=auth).status_code, 401)
        self._login()

    def test_proctor_terminate(self):
        auth = self._login("TRN0002")
        sid = self.client.get("/api/admin/sessions", headers=self.admin).json()[0]["session_id"]
        self.client.post(f"/api/admin/sessions/{sid}/terminate", json={"reason": "uji"}, headers=self.admin)
        hb = self.client.post("/api/session/heartbeat", headers=auth).json()
        self.assertEqual((hb["action"], hb["termination_reason"]), ("terminate", "uji"))

    def test_cancel_session_with_reason(self):
        auth = self._login("TRN0003")
        r = self.client.post("/api/session/cancel", json={"reason": "Not ready for exam"}, headers=auth)
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["status"], "CANCELLED")
        sessions = self.client.get("/api/admin/sessions", headers=self.admin).json()
        cancelled = next(s for s in sessions if s["participant_id"] == "TRN0003")
        self.assertEqual(cancelled["status"], "CANCELLED")
        self.assertEqual(cancelled["termination_reason"], "Not ready for exam")
        events = self.client.get("/api/admin/events", headers=self.admin).json()
        self.assertTrue(any(e["event_type"] == "EXAM_CANCELLED" and e["reason"] == "Not ready for exam" for e in events))

    def test_proctoring_config_update_and_disconnected_not_fail(self):
        # Admin customizes eye_glance threshold & heartbeat timeout baseline
        r = self.client.put(
            "/api/admin/proctoring-config",
            json={"heartbeat_timeout_seconds": 60, "thresholds": {"eye_glance": 0.72}},
            headers=self.admin,
        )
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["thresholds"]["eye_glance"], 0.72)
        self.assertEqual(r.json()["heartbeat_timeout_seconds"], 60)

        # Client pre-exam check gets latest config
        pub = self.client.get("/api/proctoring/config").json()
        self.assertEqual(pub["thresholds"]["eye_glance"], 0.72)

        # Login gets proctoring_config and DISCONNECTED session still submits as COMPLETED (not FAIL)
        auth = self._login("DEMO1234")
        sid = self.client.get("/api/admin/sessions", headers=self.admin).json()[0]["session_id"]
        import db
        db.update_session(sid, status="DISCONNECTED")
        res = self.client.post("/api/session/submit", json={"answers": {"1": "A"}}, headers=auth).json()
        self.assertEqual(res["exam_status"], "COMPLETED")

        # Reset config restores default eye_glance = 0.62
        rst = self.client.post("/api/admin/proctoring-config/reset", headers=self.admin).json()
        self.assertEqual(rst["thresholds"]["eye_glance"], 0.62)

    def test_exploit_and_input_sanitization(self):
        # Security headers present
        h = self.client.get("/api/health")
        self.assertEqual(h.headers.get("x-content-type-options"), "nosniff")
        self.assertEqual(h.headers.get("x-frame-options"), "DENY")

        # SQLi / invalid participant ID rejected with 400
        self.assertEqual(
            self.client.post("/api/auth/verify", json={"participant_id": "'; DROP TABLE sessions;--"}, headers=self.ver_hdr).status_code,
            400,
        )

        auth = self._login("TRN0001")
        # Path traversal in event type rejected
        bad_ev = self.client.post(
            "/api/session/events",
            data={"meta": json.dumps({"type": "../../EVIL", "client_event_id": "x1"})},
            headers=auth,
        )
        self.assertEqual(bad_ev.status_code, 400)

        # Fake non-JPEG upload (e.g. HTML/script payload) rejected
        bad_img = self.client.post(
            "/api/session/events",
            data={"meta": json.dumps({"type": "HEAD_TURN", "client_event_id": "x2"})},
            files={"photo": ("x.jpg", b"<script>alert(1)</script>", "image/jpeg")},
            headers=auth,
        )
        self.assertEqual(bad_img.status_code, 400)

        # Invalid answer key / option rejected
        bad_ans = self.client.post("/api/session/submit", json={"answers": {"__proto__": "A"}}, headers=auth)
        self.assertEqual(bad_ans.status_code, 400)
        bad_opt = self.client.post("/api/session/submit", json={"answers": {"1": "Z"}}, headers=auth)
        self.assertEqual(bad_opt.status_code, 400)

        # Control characters stripped from cancel reason
        c = self.client.post("/api/session/cancel", json={"reason": "Bad\x00\x07 reason\nline"}, headers=auth)
        self.assertEqual(c.status_code, 200)
        evs = self.client.get("/api/admin/events", headers=self.admin).json()
        self.assertEqual(evs[0]["reason"], "Bad reason line")

    def test_random_five_files_per_exam_code_and_no_answer_breakdown(self):
        # GCP-DE participant gets 50 questions (5 random files x 10) from IDs 1..100
        auth_de = self._login("TRN0002")
        qs_de = self.client.get("/api/session/questions", headers=auth_de).json()
        self.assertEqual(len(qs_de), 50)
        self.assertTrue(all(1 <= q["id"] <= 100 and "correct_answer" not in q for q in qs_de))

        # GCP-AAI participant gets 50 questions from IDs 101..200 and topic Agentic AI on Google Cloud
        r_aai = self.client.post("/api/auth/verify", json={"participant_id": "DEMO5678"}, headers=self.ver_hdr)
        self.assertEqual(r_aai.status_code, 200, r_aai.text)
        self.assertEqual(r_aai.json()["exam"]["topic"], "Agentic AI on Google Cloud")
        self.assertEqual(r_aai.json()["exam"]["total_questions"], 50)
        auth_aai = {"Authorization": f"Bearer {r_aai.json()['token']}", **self.ver_hdr}
        qs_aai = self.client.get("/api/session/questions", headers=auth_aai).json()
        self.assertEqual(len(qs_aai), 50)
        self.assertTrue(all(101 <= q["id"] <= 200 for q in qs_aai))

        # Submit returns summary counts only (no answers_detail breakdown)
        sub = self.client.post("/api/session/submit", json={"answers": {}}, headers=auth_aai).json()
        self.assertEqual(sub["summary"]["total_questions"], 50)
        self.assertNotIn("answers_detail", sub)

    def test_rejects_outdated_or_missing_client_version(self):
        import config

        h = self.client.get("/api/health").json()
        self.assertEqual(h["required_client_version"], config.REQUIRED_CLIENT_VERSION)

        # Missing version rejected
        r_missing = self.client.post("/api/auth/verify", json={"participant_id": "DEMO1234"})
        self.assertEqual(r_missing.status_code, 426)

        # Outdated client build rejected
        r_old = self.client.post(
            "/api/auth/verify",
            json={"participant_id": "DEMO1234", "client_info": {"client_version": "0.1.0"}},
            headers={"X-Client-Version": "0.1.0"},
        )
        self.assertEqual(r_old.status_code, 426)
        self.assertIn("Outdated client build", r_old.json()["detail"])

        # Session call with old header also rejected
        auth = self._login("TRN0003")
        r_sess_old = self.client.post(
            "/api/session/heartbeat",
            headers={"Authorization": auth["Authorization"], "X-Client-Version": "0.1.0"},
        )
        self.assertEqual(r_sess_old.status_code, 426)

    def test_per_participant_logs_and_archive(self):
        import config

        # 1. COMPLETED participant (TRN0001)
        a1 = self._login("TRN0001")
        self._event(a1, "HEAD_TURN", "p1-e1", photo=True)
        self.client.post("/api/session/submit", json={"answers": {"1": "A"}}, headers=a1)

        # 2. TERMINATED participant (TRN0002)
        a2 = self._login("TRN0002")
        self._event(a2, "MULTIPLE_PEOPLE", "p2-e1", photo=True)

        # 3. CANCELLED participant (TRN0003) - must NOT be archived
        a3 = self._login("TRN0003")
        self._event(a3, "HEAD_TURN", "p3-e1", photo=True)
        self.client.post("/api/session/cancel", json={"reason": "Camera glitch"}, headers=a3)

        # Check per-participant logs and evidence directories
        for pid in ("TRN0001", "TRN0002", "TRN0003"):
            log_file = config.participant_log_path(pid)
            self.assertTrue(log_file.exists(), f"Missing log for {pid}")
            lines = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines() if line.strip()]
            self.assertTrue(len(lines) >= 1)
            self.assertTrue(all(rec["participant_id"] == pid for rec in lines))
            ev_dir = config.participant_evidence_dir(pid)
            self.assertTrue(any(ev_dir.glob("*.jpg")), f"Missing evidence photo for {pid}")

        # 4. Archive only COMPLETED / TERMINATED
        arch = self.client.post("/api/admin/archive", headers=self.admin)
        self.assertEqual(arch.status_code, 200, arch.text)
        body = arch.json()
        self.assertEqual(body["archived_count"], 2)
        self.assertEqual(set(body["participants"]), {"TRN0001", "TRN0002"})
        arch_dir = config.ARCHIVE_DIR / body["archive_folder"]
        self.assertTrue((arch_dir / "participants.csv").exists())
        self.assertTrue((arch_dir / "sessions_summary.json").exists())
        csv_text = (arch_dir / "participants.csv").read_text(encoding="utf-8")
        self.assertIn("TRN0001", csv_text)
        self.assertIn("TRN0002", csv_text)
        self.assertNotIn("TRN0003", csv_text)
        self.assertNotIn("DEMO1234", csv_text)

        for pid in ("TRN0001", "TRN0002"):
            self.assertTrue((arch_dir / "logs" / f"{pid}.jsonl").exists())
            self.assertTrue(any((arch_dir / "evidence" / pid).glob("*.jpg")))
            self.assertFalse(config.participant_log_path(pid).exists())
            self.assertFalse(config.participant_evidence_dir(pid).exists())

        # TRN0003 (CANCELLED) and DEMO1234 (not logged in) stay active
        self.assertTrue(config.participant_log_path("TRN0003").exists())
        active_pids = {p["participant_id"] for p in self.client.get("/api/admin/participants", headers=self.admin).json()}
        self.assertNotIn("TRN0001", active_pids)
        self.assertNotIn("TRN0002", active_pids)
        self.assertIn("TRN0003", active_pids)
        self.assertIn("DEMO1234", active_pids)

        sess_pids = {s["participant_id"] for s in self.client.get("/api/admin/sessions", headers=self.admin).json()}
        self.assertEqual(sess_pids, {"TRN0003"})
        ev_pids = {e["participant_id"] for e in self.client.get("/api/admin/events", headers=self.admin).json()}
        self.assertEqual(ev_pids, {"TRN0003"})

        # Second archive call finds nothing more to archive
        arch2 = self.client.post("/api/admin/archive", headers=self.admin).json()
        self.assertEqual(arch2["archived_count"], 0)


if __name__ == "__main__":
    unittest.main()
