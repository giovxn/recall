#!/bin/bash
# Copy all parking batch images into the running Simulator app's Documents folder.
# Run Recall on Simulator first, then execute from repo root:
#   bash ModelExperiment/push_batch_to_simulator.sh

set -euo pipefail

BUNDLE_ID="com.gio.Recall"
SRC_DIR="$(cd "$(dirname "$0")/parking_baseline" && pwd)"
DEST_SUBDIR="Documents/parking_baseline"

CONTAINER="$(xcrun simctl get_app_container booted "$BUNDLE_ID" data 2>/dev/null || true)"
if [[ -z "$CONTAINER" ]]; then
  echo "Could not find booted Simulator container for $BUNDLE_ID."
  echo "Launch Recall on an iOS Simulator in Xcode, then run this script again."
  exit 1
fi

DEST="$CONTAINER/$DEST_SUBDIR"
mkdir -p "$DEST"
cp -f "$SRC_DIR"/park_*.{jpg,JPG,jpeg,JPEG} "$DEST/" 2>/dev/null || cp -f "$SRC_DIR"/park_* "$DEST/"
COUNT="$(ls "$DEST"/park_* 2>/dev/null | wc -l | tr -d ' ')"

echo "Copied $COUNT images to Simulator:"
echo "  $DEST"
echo "In the app: tap Run Batch, then Export Log."
