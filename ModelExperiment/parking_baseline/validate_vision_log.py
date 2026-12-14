#!/usr/bin/env python3
"""Compare vision_log.json heuristic labels vs labels.csv ground truth."""

from __future__ import annotations

import csv
import json
import re
import sys
from pathlib import Path

DIR = Path(__file__).resolve().parent
LOG = DIR / "vision_log.json"
LABELS = DIR / "labels.csv"


def norm(s: str) -> str:
    return re.sub(r"\s+", " ", s.strip().lower())


def main() -> None:
    if not LOG.exists():
        print(f"Missing {LOG}")
        sys.exit(1)

    with LOG.open(encoding="utf-8") as f:
        vision_log = json.load(f)

    labels: dict[str, str] = {}
    with LABELS.open(encoding="utf-8") as f:
        for row in csv.DictReader(f):
            tid = row["image_id"].strip()
            true = row["true_label"].strip()
            if true.lower() not in ("<null>", "null", ""):
                labels[tid] = true

    by_id = {e["imageId"]: e for e in vision_log if e.get("imageId")}
    ids_in_log = sorted(by_id.keys(), key=lambda x: int(x.split("_")[1]))

    print(f"Vision log entries:     {len(by_id)}")
    print(f"Labels.csv scoreable:   {len(labels)}")
    missing_in_log = [i for i in labels if i not in by_id]
    extra_in_log = [i for i in by_id if i not in labels]
    if missing_in_log:
        print(f"Missing in log:         {missing_in_log}")
    if extra_in_log:
        print(f"Extra in log:           {extra_in_log}")

    exact = partial = wrong = no_ocr = 0
    failures = []

    for image_id in sorted(labels.keys(), key=lambda x: int(x.split("_")[1])):
        true = labels[image_id]
        entry = by_id.get(image_id)
        if not entry:
            failures.append((image_id, true, "MISSING", 0))
            wrong += 1
            continue

        heuristic = entry.get("smartLabel", "")
        tokens = entry.get("textWithSizes") or []
        token_str = " | ".join(t["text"] for t in tokens)

        if not tokens:
            no_ocr += 1

        if norm(heuristic) == norm(true):
            exact += 1
        elif norm(true).replace("parking · ", "") in norm(heuristic) or norm(heuristic).replace("parking · ", "") in norm(true):
            partial += 1
            failures.append((image_id, true, heuristic, len(tokens)))
        else:
            wrong += 1
            failures.append((image_id, true, heuristic, len(tokens)))

    scoreable = len(labels)
    print()
    print(f"Exact match:            {exact}/{scoreable} ({100*exact/scoreable:.1f}%)")
    print(f"Partial / related:      {partial}")
    print(f"Wrong / missing:        {wrong}")
    print(f"No OCR tokens:          {no_ocr}")
    print()
    print("Failures (true → heuristic [tokens]):")
    for image_id, true, heuristic, n in failures[:25]:
        print(f"  {image_id}: {true!r} → {heuristic!r} [{n} tokens]")
    if len(failures) > 25:
        print(f"  … and {len(failures)-25} more")


if __name__ == "__main__":
    main()
