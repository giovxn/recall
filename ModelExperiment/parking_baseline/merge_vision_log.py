#!/usr/bin/env python3
"""
Fill vision_log.json to cover all image_ids in labels.csv.

- Keeps existing entries (e.g. Apple Vision from iPhone for park_001–047).
- Generates missing entries (park_048+) via Tesseract + Python heuristic.

After a full iPhone batch with all 84 images, re-export and replace this file
for 100% Apple Vision OCR.

Usage:
    python merge_vision_log.py
    python apply_vision_log.py
"""

from __future__ import annotations

import json
from datetime import datetime, timezone
from pathlib import Path

import pandas as pd

from export_vision_log import infer_classification, resolve_image_path
from baseline_eval import build_heuristic_label, run_ocr

DIR = Path(__file__).resolve().parent
LOG_PATH = DIR / "vision_log.json"
LABELS_PATH = DIR / "labels.csv"
IMAGES_DIR = DIR


def entry_from_image(image_id: str, source: str) -> dict:
    image_path = resolve_image_path(str(IMAGES_DIR), image_id)
    if not image_path:
        raise FileNotFoundError(image_id)

    try:
        tokens = run_ocr(image_path)
    except Exception as exc:
        print(f"  OCR ERROR — {image_id}: {exc}")
        tokens = []

    text_with_sizes = [
        {"text": str(t.get("text", "")).strip(), "size": float(t.get("height", 0))}
        for t in tokens
        if str(t.get("text", "")).strip()
    ]
    smart_label = build_heuristic_label(tokens)

    return {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "imageId": image_id,
        "textWithSizes": text_with_sizes,
        "smartLabel": smart_label,
        "classification": infer_classification(smart_label),
        "source": source,
    }


def main() -> None:
    df = pd.read_csv(LABELS_PATH)
    df.columns = df.columns.str.strip()
    all_ids = [str(row["image_id"]).strip() for _, row in df.iterrows()]

    existing: dict[str, dict] = {}
    if LOG_PATH.exists():
        with LOG_PATH.open(encoding="utf-8") as handle:
            for entry in json.load(handle):
                image_id = entry.get("imageId")
                if image_id:
                    existing[image_id] = entry

    print(f"Existing vision log: {len(existing)} entries")
    missing = [image_id for image_id in all_ids if image_id not in existing]
    print(f"Missing from log: {len(missing)}")

    for image_id in missing:
        print(f"  generating {image_id} (Tesseract fallback)...")
        existing[image_id] = entry_from_image(image_id, source="tesseract_fallback")

    # Preserve labels.csv row order
    merged = [existing[image_id] for image_id in all_ids if image_id in existing]

    with LOG_PATH.open("w", encoding="utf-8") as handle:
        json.dump(merged, handle, indent=2, ensure_ascii=False)

    print(f"\nWrote {len(merged)} entries → {LOG_PATH}")
    phone_count = sum(1 for e in merged if e.get("source") != "tesseract_fallback")
    fallback_count = len(merged) - phone_count
    print(f"  Apple Vision (existing): {phone_count}")
    print(f"  Tesseract fallback:      {fallback_count}")


if __name__ == "__main__":
    main()
