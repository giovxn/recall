#!/usr/bin/env python3
"""Merge vision_log.json (from iPhone batch) into labels.csv."""

from __future__ import annotations

import csv
import json
import sys
from pathlib import Path

DIR = Path(__file__).resolve().parent
LOG_PATH = DIR / "vision_log.json"
LABELS_PATH = DIR / "labels.csv"


def main() -> None:
    if not LOG_PATH.exists():
        print(f"Missing {LOG_PATH}")
        sys.exit(1)

    with LOG_PATH.open(encoding="utf-8") as handle:
        vision_log = json.load(handle)

    by_id: dict[str, dict] = {}
    for entry in vision_log:
        image_id = entry.get("imageId")
        if image_id:
            by_id[image_id] = entry

    with LABELS_PATH.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle)
        fieldnames = reader.fieldnames or []
        rows = list(reader)

    updated = 0
    for row in rows:
        image_id = row["image_id"].strip()
        entry = by_id.get(image_id)
        if not entry:
            continue
        tokens = entry.get("textWithSizes") or []
        row["ocr_tokens"] = " | ".join(t["text"] for t in tokens)
        row["heuristic_label"] = entry.get("smartLabel", "")
        updated += 1

    with LABELS_PATH.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    print(f"Updated {updated} rows in {LABELS_PATH}")
    print(f"Vision log entries: {len(by_id)}")
    missing = [r["image_id"] for r in rows if r["image_id"] not in by_id]
    if missing:
        print(f"No vision log yet for {len(missing)} images (e.g. {missing[:3]} … {missing[-1]})")


if __name__ == "__main__":
    main()
