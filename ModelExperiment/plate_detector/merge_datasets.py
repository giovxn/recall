#!/usr/bin/env python3
"""Merge multiple Roboflow YOLO datasets into one single-class license_plate set.

Usage:
    python merge_datasets.py \
        --sources /content/datasets/UAE\ Plate /content/datasets/UAE\ Car\ Plates \
        --output /content/merged_dataset

Each source folder must contain a data.yaml and train/valid/test (or val) splits
with images/ and labels/ subfolders (Roboflow YOLOv8 export layout).
"""

from __future__ import annotations

import argparse
import hashlib
import shutil
from collections import defaultdict
from pathlib import Path

import yaml

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".bmp", ".webp", ".tif", ".tiff"}
SPLIT_ALIASES = {
    "train": "train",
    "val": "val",
    "valid": "val",
    "validation": "val",
    "test": "test",
}
UNIFIED_CLASS = "license_plate"


def load_data_yaml(dataset_root: Path) -> dict:
    yaml_path = dataset_root / "data.yaml"
    if not yaml_path.exists():
        raise FileNotFoundError(f"Missing data.yaml in {dataset_root}")
    with yaml_path.open(encoding="utf-8") as handle:
        data = yaml.safe_load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"Invalid data.yaml in {dataset_root}")
    return data


def resolve_split_dir(dataset_root: Path, split_key: str, data: dict) -> Path | None:
    """Resolve train/val/test directory from data.yaml or conventional layout."""
    raw = data.get(split_key) or data.get("validation" if split_key == "val" else split_key)
    candidates: list[Path] = []

    if raw:
        p = Path(str(raw))
        if not p.is_absolute():
            p = (dataset_root / p).resolve()
        candidates.append(p)

    for name in (split_key, "valid" if split_key == "val" else split_key):
        candidates.append((dataset_root / name).resolve())
        candidates.append((dataset_root / name / "images").resolve())

    for candidate in candidates:
        if candidate.is_dir() and any(candidate.rglob("*")):
            return candidate
    return None


def list_images(split_dir: Path) -> list[Path]:
    if (split_dir / "images").is_dir():
        root = split_dir / "images"
    else:
        root = split_dir
    return sorted(
        p for p in root.rglob("*") if p.is_file() and p.suffix.lower() in IMAGE_EXTS
    )


def label_path_for_image(image_path: Path, split_dir: Path) -> Path | None:
    """Map image path to sibling labels/ txt file (Roboflow YOLO layouts)."""
    candidates: list[Path] = []

    if (split_dir / "images").is_dir():
        rel = image_path.relative_to(split_dir / "images")
        candidates.append(split_dir / "labels" / rel.with_suffix(".txt"))
    elif split_dir.name == "images":
        rel = image_path.relative_to(split_dir)
        candidates.append(split_dir.parent / "labels" / rel.with_suffix(".txt"))
    else:
        rel = image_path.relative_to(split_dir)
        candidates.extend([
            split_dir / "labels" / rel.with_suffix(".txt"),
            split_dir.parent / "labels" / split_dir.name / rel.with_suffix(".txt"),
        ])

    for label in candidates:
        if label.exists():
            return label
    return None


def parse_names(data: dict) -> list[str]:
    names = data.get("names", [])
    if isinstance(names, dict):
        return [names[k] for k in sorted(names, key=lambda x: int(x) if str(x).isdigit() else x)]
    return list(names)


def remap_label_file(label_path: Path, source_names: list[str], dataset_name: str) -> list[str]:
    """Read YOLO label lines and remap every class id to 0."""
    if len(source_names) > 1:
        print(
            f"  WARNING [{dataset_name}]: {len(source_names)} classes {source_names} "
            f"— collapsing all to '{UNIFIED_CLASS}'"
        )
    elif len(source_names) == 1 and source_names[0].lower().replace("-", "_") not in {
        "license_plate",
        "plate",
        "car_plate",
        "carplate",
        "licenseplate",
    }:
        print(
            f"  NOTE [{dataset_name}]: single class '{source_names[0]}' → '{UNIFIED_CLASS}'"
        )

    remapped: list[str] = []
    text = label_path.read_text(encoding="utf-8").strip()
    if not text:
        return remapped

    for line in text.splitlines():
        parts = line.strip().split()
        if len(parts) < 5:
            continue
        parts[0] = "0"
        remapped.append(" ".join(parts))
    return remapped


def file_hash(path: Path, chunk_size: int = 1 << 20) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(chunk_size):
            digest.update(chunk)
    return digest.hexdigest()


def merge_datasets(sources: list[Path], output: Path) -> dict[str, int]:
    output = output.resolve()
    if output.exists():
        shutil.rmtree(output)

    counts: dict[str, int] = defaultdict(int)
    seen_hashes: dict[str, str] = {}  # hash -> dest stem (for dedup reporting)
    skipped_duplicates = 0

    for split in ("train", "val", "test"):
        (output / "images" / split).mkdir(parents=True, exist_ok=True)
        (output / "labels" / split).mkdir(parents=True, exist_ok=True)

    for source in sources:
        source = source.resolve()
        dataset_name = source.name
        print(f"\n=== Source: {dataset_name} ({source}) ===")
        data = load_data_yaml(source)
        source_names = parse_names(data)
        print(f"  Classes ({len(source_names)}): {source_names}")

        for split in ("train", "val", "test"):
            split_dir = resolve_split_dir(source, split, data)
            if split_dir is None:
                print(f"  Split '{split}': not found, skipping")
                continue

            images = list_images(split_dir)
            print(f"  Split '{split}': {len(images)} images in {split_dir}")

            for image_path in images:
                digest = file_hash(image_path)
                if digest in seen_hashes:
                    skipped_duplicates += 1
                    print(
                        f"    DUP skip: {image_path.name} "
                        f"(same bytes as {seen_hashes[digest]})"
                    )
                    continue

                label_src = label_path_for_image(image_path, split_dir)
                if label_src is None:
                    print(f"    WARN no label for {image_path.name}, skipping")
                    continue

                remapped = remap_label_file(label_src, source_names, dataset_name)
                if not remapped:
                    print(f"    WARN empty label for {image_path.name}, skipping")
                    continue

                stem = f"{dataset_name}__{image_path.stem}"
                dest_image = output / "images" / split / f"{stem}{image_path.suffix.lower()}"
                dest_label = output / "labels" / split / f"{stem}.txt"

                shutil.copy2(image_path, dest_image)
                dest_label.write_text("\n".join(remapped) + "\n", encoding="utf-8")

                seen_hashes[digest] = dest_image.name
                counts[split] += 1

    # Write merged data.yaml
    yaml_content = {
        "path": str(output),
        "train": "images/train",
        "val": "images/val",
        "test": "images/test",
        "nc": 1,
        "names": [UNIFIED_CLASS],
    }
    with (output / "data.yaml").open("w", encoding="utf-8") as handle:
        yaml.dump(yaml_content, handle, default_flow_style=False, sort_keys=False)

    print("\n=== Merge complete ===")
    print(f"Output: {output}")
    print(f"Duplicates dropped: {skipped_duplicates}")
    for split in ("train", "val", "test"):
        print(f"  {split}: {counts[split]} images")
    print(f"  total: {sum(counts.values())} images")
    return dict(counts)


def main() -> None:
    parser = argparse.ArgumentParser(description="Merge YOLO datasets into one license_plate set")
    parser.add_argument(
        "--sources",
        nargs="+",
        required=True,
        help="Paths to Roboflow YOLO dataset roots (each with data.yaml)",
    )
    parser.add_argument(
        "--output",
        default="/content/merged_dataset",
        help="Output directory for merged dataset",
    )
    args = parser.parse_args()
    merge_datasets([Path(s) for s in args.sources], Path(args.output))


if __name__ == "__main__":
    main()
