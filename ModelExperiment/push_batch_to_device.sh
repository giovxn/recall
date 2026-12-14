#!/bin/bash
# Copy all parking batch images into a physical iPhone app's Documents folder.
# Recall batch reads Documents/parking_baseline/ first (no rebuild needed).
#
# Prerequisites:
#   - iPhone paired with Xcode (USB or Wi-Fi)
#   - Recall installed and launched at least once
#
# Usage:
#   bash ModelExperiment/push_batch_to_device.sh

set -euo pipefail

BUNDLE_ID="com.gio.Recall"
SRC_DIR="$(cd "$(dirname "$0")/parking_baseline" && pwd)"
DEST_SUBDIR="Documents/parking_baseline"
JSON_OUT="$(mktemp /tmp/devicectl_devices.XXXXXX.json)"

cleanup() {
  rm -f "$JSON_OUT"
}
trap cleanup EXIT

pick_device_id() {
  # Prefer JSON output — most reliable.
  if xcrun devicectl list devices --json-output "$JSON_OUT" >/dev/null 2>&1; then
    python3 - "$JSON_OUT" <<'PY'
import json, sys
path = sys.argv[1]
try:
    with open(path) as f:
        data = json.load(f)
    devices = data.get("result", {}).get("devices", [])
    for d in devices:
        ident = d.get("identifier")
        state = (d.get("connectionProperties", {}) or {}).get("transportType") or d.get("deviceProperties", {}).get("name")
        if ident:
            print(ident)
            break
except Exception:
    pass
PY
    return
  fi

  # Fallback: extract first UUID from plain-text table.
  xcrun devicectl list devices 2>/dev/null \
    | grep -Eo '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' \
    | head -1
}

DEVICE_ID="$(pick_device_id)"

if [[ -z "$DEVICE_ID" ]]; then
  echo "No connected iPhone found."
  echo "1. Connect phone (USB or Wi-Fi after pairing in Xcode)"
  echo "2. Xcode → Window → Devices and Simulators → enable Connect via network"
  echo "3. Launch Recall on the phone once"
  echo ""
  echo "Fallback: add all Recall/docs/park_* to Recall target in Xcode, rebuild, Run Batch."
  exit 1
fi

COUNT="$(ls "$SRC_DIR"/park_* 2>/dev/null | wc -l | tr -d ' ')"
echo "Pushing $COUNT images to device $DEVICE_ID ..."

xcrun devicectl device copy to \
  --device "$DEVICE_ID" \
  --source "$SRC_DIR" \
  --destination "$DEST_SUBDIR" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --remove-existing-content true

echo "Done. On iPhone: Recall → Capture → Run Batch."
echo "Expect console: DEBUG BATCH PREFLIGHT — found 84/84 images on device"
