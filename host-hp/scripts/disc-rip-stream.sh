#!/usr/bin/env bash
# Optical disc (DVD/CD) ripper and HTTP streamer for HP Pavilion 17-g111nz.
# Usage:
#   disc-rip-stream.sh status
#   disc-rip-stream.sh rip [output_basename]
#   disc-rip-stream.sh stream [port]
set -euo pipefail

MOCK_MODE="${MOCK_MODE:-0}"

if [[ -f /etc/default/hp-net-tune ]]; then
  # shellcheck disable=SC1091
  source /etc/default/hp-net-tune
elif [[ -f "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune" ]]; then
  # shellcheck disable=SC1091
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune"
fi

DISC_DEVICE="${DISC_DEVICE:-/dev/sr0}"
DISC_RIP_DIR="${DISC_RIP_DIR:-/data/media/discs}"
DISC_STREAM_PORT="${DISC_STREAM_PORT:-8099}"

cmd="${1:-status}"

if [[ "$MOCK_MODE" == "1" ]]; then
  echo "disc-rip-stream: mock mode cmd=${cmd} dev=${DISC_DEVICE} out=${DISC_RIP_DIR} port=${DISC_STREAM_PORT}"
  exit 0
fi

case "$cmd" in
  status)
    echo "Device: ${DISC_DEVICE}"
    if [[ -b "$DISC_DEVICE" ]]; then
      echo "Block device present: yes"
      if command -v blkid >/dev/null 2>&1; then blkid "$DISC_DEVICE" 2>/dev/null || true; fi
    else
      echo "Block device present: no"
    fi
    echo "Rip directory: ${DISC_RIP_DIR}"
    echo "Stream port: ${DISC_STREAM_PORT}"
    ;;

  rip)
    [[ -b "$DISC_DEVICE" ]] || { echo "ERROR: Optical device ${DISC_DEVICE} not found" >&2; exit 1; }
    mkdir -p "$DISC_RIP_DIR"
    stamp="$(date +%Y%m%d-%H%M%S)"
    base="${2:-disc-${stamp}}"
    iso_out="${DISC_RIP_DIR}/${base}.iso"

    if command -v ddrescue >/dev/null 2>&1; then
      ddrescue -n -b 2048 "$DISC_DEVICE" "$iso_out" "${iso_out}.map"
    elif command -v dd >/dev/null 2>&1; then
      dd if="$DISC_DEVICE" of="$iso_out" bs=2048 conv=noerror,sync status=progress
    else
      echo "ERROR: Neither ddrescue nor dd found" >&2
      exit 1
    fi
    echo "Ripped disc image to: ${iso_out}"
    ;;

  stream)
    port="${2:-$DISC_STREAM_PORT}"
    mkdir -p "$DISC_RIP_DIR"
    echo "Streaming directory ${DISC_RIP_DIR} (and ${DISC_DEVICE} if present) on HTTP port ${port}..."
    python3 - "$DISC_RIP_DIR" "$port" <<'PY'
import functools
import http.server
import sys

root_dir, port = sys.argv[1], int(sys.argv[2])
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=root_dir)
httpd = http.server.ThreadingHTTPServer(("0.0.0.0", port), handler)
try:
    httpd.serve_forever()
except KeyboardInterrupt:
    pass
finally:
    httpd.server_close()
PY
    ;;

  *)
    echo "Usage: $0 {status|rip [name]|stream [port]}" >&2
    exit 1
    ;;
esac
