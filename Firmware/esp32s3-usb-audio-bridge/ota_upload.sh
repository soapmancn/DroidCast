#!/usr/bin/env bash
set -euo pipefail

HOST="${1:-remote-voice-usb.local}"
BIN="$(dirname "$0")/.pio/build/esp32-s3-devkitc-1/firmware.bin"

if [[ ! -f "$BIN" ]]; then
  echo "ERROR: firmware binary not found at $BIN"
  echo "Run: ~/.platformio/penv/bin/pio run"
  exit 1
fi

echo "Uploading $BIN to http://$HOST:8080/ota ..."
curl --fail --show-error --progress-bar \
  -X POST \
  -H "Content-Type: application/octet-stream" \
  --data-binary "@$BIN" \
  "http://$HOST:8080/ota"
echo
echo "OTA upload complete! Waiting 5s for reboot..."
sleep 5
curl --fail --silent --show-error "http://$HOST:8080/status" && echo
