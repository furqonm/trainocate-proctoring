"""Verifikasi ulang foto pelanggaran dengan YOLO11s (model & threshold dari AI-Proctoring)."""

import queue
import threading
from pathlib import Path
from typing import Any, Dict, Optional, Tuple

import config
import db

_jobs: "queue.Queue[Tuple[int, str, Path]]" = queue.Queue()
_model = None
_model_error: Optional[str] = None
_worker: Optional[threading.Thread] = None


def _load_model():
    """Muat YOLO sekali saja; jika ultralytics / file model tidak ada, verifikasi dinonaktifkan."""
    global _model, _model_error
    if _model is not None or _model_error is not None:
        return _model
    try:
        from ultralytics import YOLO  # import lambat, hanya saat dibutuhkan

        if not config.YOLO_MODEL_PATH.exists():
            raise FileNotFoundError(f"Model tidak ditemukan: {config.YOLO_MODEL_PATH}")
        _model = YOLO(str(config.YOLO_MODEL_PATH))
    except Exception as exc:  # noqa: BLE001 - semua error berarti verifikasi tidak tersedia
        _model_error = str(exc)
    return _model


def count_objects(image_path: Path) -> Dict[str, Any]:
    """Jalankan YOLO pada satu foto dan hitung objek target (sama seperti detector.py)."""
    model = _load_model()
    if model is None:
        raise RuntimeError(_model_error or "YOLO tidak tersedia")

    result = model.predict(
        source=str(image_path),
        imgsz=config.YOLO_IMGSZ,
        conf=min(config.YOLO_CLASS_CONFIDENCE.values()),
        classes=list(config.YOLO_CLASS_NAMES.keys()),
        verbose=False,
    )[0]

    h, w = result.orig_shape[:2]
    frame_area = float(h * w)
    counts = {name: 0 for name in config.YOLO_CLASS_NAMES.values()}
    max_conf = {name: 0.0 for name in config.YOLO_CLASS_NAMES.values()}

    # Filter per kelas: confidence minimum + luas minimum untuk person (abaikan poster)
    for box in result.boxes:
        cls_id = int(box.cls[0])
        conf = float(box.conf[0])
        if cls_id not in config.YOLO_CLASS_NAMES or conf < config.YOLO_CLASS_CONFIDENCE[cls_id]:
            continue
        if cls_id == 0:
            x1, y1, x2, y2 = (float(v) for v in box.xyxy[0])
            if (x2 - x1) * (y2 - y1) / frame_area < config.YOLO_PERSON_MIN_AREA_RATIO:
                continue
        name = config.YOLO_CLASS_NAMES[cls_id]
        counts[name] += 1
        max_conf[name] = max(max_conf[name], round(conf, 4))

    return {"counts": counts, "max_confidence": max_conf}


def judge(event_type: str, counts: Dict[str, int]) -> bool:
    """Apakah hasil YOLO mendukung klaim pelanggaran dari client?"""
    if event_type == "CELL_PHONE":
        return counts["cell phone"] > 0
    if event_type == "BOOK":
        return counts["book"] > 0
    if event_type == "MULTIPLE_PEOPLE":
        return counts["person"] > 1
    if event_type == "NO_PERSON":
        return counts["person"] == 0
    if event_type == "EXTRA_SCREEN":
        return counts["tv"] + counts["laptop"] > 0
    return False


def _run() -> None:
    # Worker tunggal agar inferensi tidak membebani request HTTP
    while True:
        event_id, event_type, image_path = _jobs.get()
        try:
            res = count_objects(image_path)
            status = "CONFIRMED" if judge(event_type, res["counts"]) else "NOT_CONFIRMED"
            db.update_event_verification(event_id, status, res)
        except RuntimeError as exc:
            db.update_event_verification(event_id, "UNAVAILABLE", {"error": str(exc)})
        except Exception as exc:  # noqa: BLE001
            db.update_event_verification(event_id, "ERROR", {"error": str(exc)})
        finally:
            _jobs.task_done()


def start() -> None:
    global _worker
    if _worker is None:
        _worker = threading.Thread(target=_run, name="yolo-verifier", daemon=True)
        _worker.start()


def should_verify(event_type: str, has_photo: bool) -> bool:
    return config.YOLO_VERIFY_ENABLED and has_photo and event_type in config.YOLO_VERIFIABLE_TYPES


def enqueue(event_id: int, event_type: str, image_path: Path) -> None:
    _jobs.put((event_id, event_type, image_path))
