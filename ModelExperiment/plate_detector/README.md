# Recall — License Plate Detector Training

Colab pipeline to train a **YOLOv8s** license plate detector and export to **CoreML** for on-device use in Recall.

## Files

| File | Purpose |
|------|---------|
| `plate_detector_training.ipynb` | Colab notebook — run end-to-end |
| `merge_datasets.py` | Merge N Roboflow YOLO folders → single `license_plate` class |
| `augment_hard_conditions.py` | Night / wet-lens / motion / glare synthetic train augmentations |

## Quick start (Colab)

1. Upload this folder to Colab or clone Recall repo.
2. Put dataset zips on Drive: `MyDrive/Recall_PlateDetector/UAE Plate.zip`, `UAE Car Plates.zip`
3. Open `plate_detector_training.ipynb`, **Runtime → T4 GPU**, run all cells.
4. Download `recall_plate_detector_coreml.zip` → drag `.mlpackage` into Xcode.

## iOS integration

Detector slots into existing `VisionAnalyzer.swift` pattern:

`VNCoreMLRequest` (plate box) → crop region → `VNRecognizeTextRequest` (OCR on crop only)

## Unlabeled data

`~/Downloads/DL/mix/*` (Sharjah, Dubai, etc.) is **not** used in v1 training. Optional pseudo-labeling cell at end of notebook.
