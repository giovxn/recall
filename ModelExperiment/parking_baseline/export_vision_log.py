"""
export_vision_log.py
────────────────────
Build vision_log.json on Mac when iOS Simulator cannot run Apple Vision
("Failed to create espresso context").

Uses Tesseract OCR + the Python heuristic port from baseline_eval.py.
Output matches the Swift debug log shape for recall_eval.ipynb.

Usage (from parking_baseline/):
    python export_vision_log.py --images . --labels labels.csv --output vision_log.json
"""

from __future__ import annotations

import argparse
import json
import os
from datetime import datetime, timezone

import pandas as pd

from baseline_eval import build_heuristic_label, run_ocr


def resolve_image_path(images_dir: str, image_id: str) -> str | None:
    for ext in (".jpg", ".JPG", ".jpeg", ".JPEG"):
        path = os.path.join(images_dir, f"{image_id}{ext}")
        if os.path.exists(path):
            return path
    return None


def infer_classification(smart_label: str) -> str:
    lower = smart_label.lower()
    if "parking" in lower:
        return "parking"
    if "luggage" in lower:
        return "luggage"
    if "food" in lower:
        return "food"
    return "memory"


def export_vision_log(images_dir: str, labels_csv: str, output_path: str) -> list[dict]:
    df = pd.read_csv(labels_csv)
    df.columns = df.columns.str.strip()

    entries: list[dict] = []
    heuristic_labels: dict[str, str] = {}

    for _, row in df.iterrows():
        image_id = str(row["image_id"]).strip()
        image_path = resolve_image_path(images_dir, image_id)
        if not image_path:
            print(f"  SKIP — no image for {image_id}")
            continue

        try:
            tokens = run_ocr(image_path)
        except Exception as exc:
            print(f"  OCR ERROR — {image_id}: {exc}")
            tokens = []

        normalized_tokens = []
        for token in tokens:
            text = str(token.get("text", "")).strip()
            if not text:
                continue
            normalized_tokens.append({
                "text": text,
                "size": float(token.get("height", 0)),
            })

        smart_label = build_heuristic_label(tokens)
        heuristic_labels[image_id] = smart_label

        entries.append({
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "imageId": image_id,
            "textWithSizes": normalized_tokens,
            "smartLabel": smart_label,
            "classification": infer_classification(smart_label),
        })

        token_count = len(normalized_tokens)
        print(f"  {image_id}: {token_count} tokens → {smart_label!r}")

    with open(output_path, "w", encoding="utf-8") as handle:
        json.dump(entries, handle, indent=2, ensure_ascii=False)

    print(f"\nWrote {len(entries)} entries → {output_path}")
    print("\nHEURISTIC_LABELS = {")
    for image_id, label in heuristic_labels.items():
        escaped = label.replace("'", "\\'")
        print(f"    '{image_id}': '{escaped}',")
    print("}")

    return entries


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--images", default=".", help="Folder with park_*.jpg images")
    parser.add_argument("--labels", default="labels.csv", help="labels.csv path")
    parser.add_argument("--output", default="vision_log.json", help="Output JSON path")
    args = parser.parse_args()
    export_vision_log(args.images, args.labels, args.output)
