"""Unit test logika server tanpa FastAPI: kebijakan bertingkat, penilaian, dan SQLite.

Jalankan dari folder server/:  python -m unittest discover -s tests
"""

import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import config  # noqa: E402
import db  # noqa: E402
import policy  # noqa: E402
import verifier  # noqa: E402

QUESTIONS = [
    {"id": 1, "question": "q1", "options": {"A": "a", "B": "b"}, "correct_answer": "A"},
    {"id": 2, "question": "q2", "options": {"A": "a", "B": "b"}, "correct_answer": "B"},
]


class PolicyTest(unittest.TestCase):
    def test_severe_terminates_immediately(self):
        d = policy.decide("CELL_PHONE", 0)
        self.assertEqual(d["action"], policy.ACTION_TERMINATE)
        self.assertEqual(d["termination_type"], "CELL_PHONE")
        self.assertEqual(d["warnings_count"], 0)

    def test_warnings_accumulate_until_limit(self):
        d1 = policy.decide("HEAD_TURN", 0, max_warnings=3)
        d2 = policy.decide("HAND_NEAR_FACE", d1["warnings_count"], max_warnings=3)
        d3 = policy.decide("SPEAKING", d2["warnings_count"], max_warnings=3)
        self.assertEqual([d1["action"], d2["action"]], [policy.ACTION_WARN, policy.ACTION_WARN])
        self.assertEqual(d3["action"], policy.ACTION_TERMINATE)
        self.assertEqual(d3["termination_type"], "REPEATED_WARNINGS")

    def test_info_only_logged(self):
        d = policy.decide("HAND_RAISED", 2)
        self.assertEqual(d["action"], policy.ACTION_CONTINUE)
        self.assertEqual(d["warnings_count"], 2)

    def test_unknown_type_is_warning(self):
        self.assertEqual(policy.decide("SOMETHING_NEW", 0)["action"], policy.ACTION_WARN)

    def test_questions_strip_answer_key(self):
        for q in policy.questions_for_client(QUESTIONS):
            self.assertNotIn("correct_answer", q)

    def test_scoring(self):
        res = policy.score_answers(QUESTIONS, {"1": "A", "2": "A"}, include_key=False)
        self.assertEqual(res["summary"]["correct_count"], 1)
        self.assertEqual(res["summary"]["score_percentage"], 50.0)
        self.assertNotIn("correct_option", res["answers_detail"][0])
        res_key = policy.score_answers(QUESTIONS, {}, include_key=True)
        self.assertEqual(res_key["answers_detail"][1]["correct_option"], "B")
        self.assertEqual(res_key["summary"]["wrong_count"], 2)


class VerifierJudgeTest(unittest.TestCase):
    def test_judge(self):
        base = {"person": 1, "tv": 0, "laptop": 0, "cell phone": 0, "book": 0}
        self.assertTrue(verifier.judge("CELL_PHONE", {**base, "cell phone": 1}))
        self.assertFalse(verifier.judge("CELL_PHONE", base))
        self.assertTrue(verifier.judge("MULTIPLE_PEOPLE", {**base, "person": 2}))
        self.assertTrue(verifier.judge("NO_PERSON", {**base, "person": 0}))
        self.assertTrue(verifier.judge("EXTRA_SCREEN", {**base, "laptop": 1}))
        self.assertFalse(verifier.should_verify("HEAD_TURN", True))


class DbTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        tmp = Path(self.tmp.name)
        self._orig = (config.DB_PATH, config.DATA_DIR)
        config.DB_PATH = tmp / "test.db"
        config.DATA_DIR = tmp
        csv_path = tmp / "participants.csv"
        csv_path.write_text("participant_id,name,exam_code\ndemo1234,Demo,GCP\n,kosong,\n", encoding="utf-8")
        db.init_db()
        self.assertEqual(db.import_participants_csv(csv_path), 1)

    def tearDown(self):
        config.DB_PATH, config.DATA_DIR = self._orig
        self.tmp.cleanup()

    def test_session_lifecycle_and_idempotent_events(self):
        self.assertIsNotNone(db.get_participant("DEMO1234"))
        db.create_session("s1", "tok", "DEMO1234", {"os": "win"}, time.time() - 100)
        self.assertEqual(db.get_session_by_token("tok")["session_id"], "s1")
        self.assertEqual(db.latest_session_for("DEMO1234")["status"], "ACTIVE")

        # Heartbeat basi terdeteksi
        self.assertEqual(len(db.stale_active_sessions(time.time() - 20)), 1)

        rec = {"session_id": "s1", "participant_id": "DEMO1234", "client_event_id": "e1",
               "received_at": db.now_iso(), "event_type": "CELL_PHONE", "severity": "SEVERE", "action": "terminate"}
        eid = db.insert_event(rec)
        self.assertEqual(db.find_event("s1", "e1")["id"], eid)
        with self.assertRaises(Exception):
            db.insert_event(rec)  # client_event_id unik per sesi

        db.update_event_verification(eid, "CONFIRMED", {"counts": {}})
        self.assertEqual(db.list_events("s1")[0]["verify_status"], "CONFIRMED")

        # Reset pengawas: sesi lama tidak lagi menghalangi login
        db.reset_participant("DEMO1234")
        self.assertIsNone(db.latest_session_for("DEMO1234"))
        self.assertEqual(db.list_participants()[0]["last_status"], "RESET")


if __name__ == "__main__":
    unittest.main()
