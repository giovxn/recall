#!/usr/bin/env python3
"""Synthetic hard-condition augmentations for license plate detector training.

Applies night / wet-lens / motion-blur / glare variants to a fraction of TRAIN
images only. Bounding boxes are unchanged (pixel-only transforms).

Usage:
    python augment_hard_conditions.py \
        --dataset /content/merged_dataset \
        --fraction 0.4 \
        --preview /content/hard_aug_preview.png
"""

from __future__ import annotations

import argparse
import random
from pathlib import Path

import cv2
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}
VARIANTS = ("night", "wetlens", "motion", "glare")


def list_train_images(dataset_root: Path) -> list[Path]:
    train_dir = dataset_root / "images" / "train"
    return sorted(p for p in train_dir.iterdir() if p.suffix.lower() in IMAGE_EXTS)


def label_path(image_path: Path, dataset_root: Path) -> Path:
    return dataset_root / "labels" / "train" / f"{image_path.stem}.txt"


def read_bgr(path: Path) -> np.ndarray:
    img = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if img is None:
        raise ValueError(f"Could not read image: {path}")
    return img


def write_bgr(path: Path, img: np.ndarray) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    cv2.imwrite(str(path), img)


def apply_night(img: np.ndarray, rng: random.Random) -> np.ndarray:
    """Darken + slight blue cast + contrast noise (parking garage at night)."""
    out = img.astype(np.float32) / 255.0
    gamma = rng.uniform(0.35, 0.65)
    out = np.power(out, gamma)

    # blue night cast
    out[:, :, 0] *= rng.uniform(0.75, 0.95)  # B
    out[:, :, 1] *= rng.uniform(0.80, 0.98)  # G
    out[:, :, 2] *= rng.uniform(0.85, 1.05)  # R

    noise_scale = abs(rng.gauss(0, 0.01)) + 0.005
    out = out + np.random.normal(0, noise_scale, out.shape).astype(np.float32)
    return np.clip(out * 255, 0, 255).astype(np.uint8)


def apply_wet_lens(img: np.ndarray, rng: random.Random) -> np.ndarray:
    """Foggy/wet lens: global soft blur + local blur patch + radial vignette."""
    h, w = img.shape[:2]
    out = cv2.GaussianBlur(img, (0, 0), sigmaX=rng.uniform(0.6, 1.4))

    # local droplet / fog patch
    cx, cy = rng.randint(w // 4, 3 * w // 4), rng.randint(h // 4, 3 * h // 4)
    radius = rng.randint(min(h, w) // 8, min(h, w) // 4)
    patch = out.copy()
    patch = cv2.GaussianBlur(patch, (0, 0), sigmaX=rng.uniform(4, 10))
    mask = np.zeros((h, w), dtype=np.float32)
    cv2.circle(mask, (cx, cy), radius, 1.0, -1)
    mask = cv2.GaussianBlur(mask, (0, 0), sigmaX=radius * 0.35)
    mask = mask[:, :, None]
    out = (patch * mask + out * (1 - mask)).astype(np.uint8)

    # radial brightness falloff (condensation on edge of lens)
    yy, xx = np.mgrid[0:h, 0:w]
    cx0, cy0 = w / 2, h / 2
    dist = np.sqrt((xx - cx0) ** 2 + (yy - cy0) ** 2)
    dist = dist / (dist.max() + 1e-6)
    vignette = 1.0 - rng.uniform(0.15, 0.35) * (dist ** rng.uniform(1.2, 2.0))
    out = np.clip(out.astype(np.float32) * vignette[:, :, None], 0, 255).astype(np.uint8)
    return out


def apply_motion_blur(img: np.ndarray, rng: random.Random) -> np.ndarray:
    """Directional motion blur (shaky phone)."""
    k = rng.choice([9, 11, 13, 15])
    kernel = np.zeros((k, k), dtype=np.float32)
    if rng.random() < 0.5:
        kernel[k // 2, :] = 1.0 / k  # horizontal
    else:
        kernel[:, k // 2] = 1.0 / k  # vertical
    return cv2.filter2D(img, -1, kernel)


def apply_glare(img: np.ndarray, rng: random.Random) -> np.ndarray:
    """Bright elliptical headlight / streetlight hot spot."""
    h, w = img.shape[:2]
    out = img.astype(np.float32)

    cx = rng.randint(w // 5, 4 * w // 5)
    cy = rng.randint(h // 5, 4 * h // 5)
    ax = rng.randint(w // 10, w // 4)
    ay = rng.randint(h // 10, h // 4)
    intensity = rng.uniform(0.35, 0.75)

    yy, xx = np.mgrid[0:h, 0:w]
    spot = np.exp(-(((xx - cx) ** 2) / (2 * ax**2) + ((yy - cy) ** 2) / (2 * ay**2)))
    spot = spot[:, :, None] * intensity * 255.0
    out = np.clip(out + spot, 0, 255)
    return out.astype(np.uint8)


def apply_variant(img: np.ndarray, variant: str, rng: random.Random) -> np.ndarray:
    if variant == "night":
        return apply_night(img, rng)
    if variant == "wetlens":
        return apply_wet_lens(img, rng)
    if variant == "motion":
        return apply_motion_blur(img, rng)
    if variant == "glare":
        return apply_glare(img, rng)
    raise ValueError(f"Unknown variant: {variant}")


def augment_dataset(
    dataset_root: Path,
    fraction: float = 0.4,
    seed: int = 42,
    preview_path: Path | None = None,
) -> dict[str, int]:
    """Add synthetic hard-condition images to images/train (labels copied as-is)."""
    rng = random.Random(seed)
    dataset_root = dataset_root.resolve()
    train_images = list_train_images(dataset_root)
    if not train_images:
        raise FileNotFoundError(f"No train images in {dataset_root / 'images/train'}")

    n_select = max(1, int(len(train_images) * fraction))
    selected = rng.sample(train_images, n_select)

    before = len(train_images)
    created = 0
    preview_rows: list[tuple[np.ndarray, np.ndarray, str]] = []

    for image_path in selected:
        label_src = label_path(image_path, dataset_root)
        if not label_src.exists():
            print(f"  WARN skip {image_path.name}: missing label")
            continue

        bgr = read_bgr(image_path)
        # Pick 1–2 variants per image so we don't 4× explode dataset size
        variants = rng.sample(VARIANTS, k=rng.randint(1, 2))

        for variant in variants:
            aug = apply_variant(bgr, variant, rng)
            suffix = f"_{variant}"
            dest_image = image_path.parent / f"{image_path.stem}{suffix}{image_path.suffix.lower()}"
            dest_label = label_src.parent / f"{label_src.stem}{suffix}.txt"

            if dest_image.exists():
                continue

            write_bgr(dest_image, aug)
            shutil_copy_label(label_src, dest_label)
            created += 1

            if len(preview_rows) < 9:
                preview_rows.append((bgr, aug, f"{image_path.stem}\n{variant}"))

    after = len(list_train_images(dataset_root))
    stats = {"before": before, "after": after, "created": created, "selected": n_select}

    print("=== Hard-condition augmentation ===")
    print(f"  Train images before: {before}")
    print(f"  Selected for aug:    {n_select} ({fraction:.0%})")
    print(f"  Synthetic created:   {created}")
    print(f"  Train images after:  {after}")

    if preview_path and preview_rows:
        save_preview_grid(preview_rows, preview_path)
        print(f"  Preview saved:       {preview_path}")

    return stats


def shutil_copy_label(src: Path, dest: Path) -> None:
    dest.write_text(src.read_text(encoding="utf-8"), encoding="utf-8")


def save_preview_grid(
    rows: list[tuple[np.ndarray, np.ndarray, str]],
    path: Path,
) -> None:
    """3x3 grid: top row originals, bottom row augmented (paired)."""
    if not rows:
        print("  No preview images to save (skipped).")
        return
    n = min(3, len(rows))
    fig, axes = plt.subplots(2, n, figsize=(4 * n, 8))
    if n == 1:
        axes = np.array([[axes[0]], [axes[1]]]) if hasattr(axes[0], "imshow") else axes

    for i in range(n):
        orig, aug, title = rows[i]
        axes[0, i].imshow(cv2.cvtColor(orig, cv2.COLOR_BGR2RGB))
        axes[0, i].set_title(f"original\n{title.split(chr(10))[0]}")
        axes[0, i].axis("off")
        axes[1, i].imshow(cv2.cvtColor(aug, cv2.COLOR_BGR2RGB))
        axes[1, i].set_title(f"synthetic\n{title.split(chr(10))[-1]}")
        axes[1, i].axis("off")

    plt.tight_layout()
    path.parent.mkdir(parents=True, exist_ok=True)
    plt.savefig(path, dpi=120, bbox_inches="tight")
    plt.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Hard-condition train augmentations")
    parser.add_argument("--dataset", default="/content/merged_dataset")
    parser.add_argument("--fraction", type=float, default=0.4)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--preview", default="/content/hard_aug_preview.png")
    args = parser.parse_args()

    augment_dataset(
        Path(args.dataset),
        fraction=args.fraction,
        seed=args.seed,
        preview_path=Path(args.preview) if args.preview else None,
    )


if __name__ == "__main__":
    main()
