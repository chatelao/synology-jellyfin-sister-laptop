#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REQUIRE_BT_E2E="${REQUIRE_BT_E2E:-0}"
DURATION_SEC="${E2E_VIDEO_DURATION_SEC:-5}"

for tool in ffmpeg ffprobe python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [[ "$REQUIRE_BT_E2E" == "1" ]]; then
      echo "ERROR: Required tool '$tool' not found for BitTorrent transfer E2E test" >&2
      exit 1
    fi
    echo "[SKIP] $tool not installed; skipping BitTorrent transfer E2E test (set REQUIRE_BT_E2E=1 in CI)"
    exit 0
  fi
done

TMP_DIR="$(mktemp -d)"
SEED_PID=""

cleanup() {
  set +e
  if [[ -n "$SEED_PID" ]] && kill -0 "$SEED_PID" 2>/dev/null; then
    kill "$SEED_PID" 2>/dev/null || true
    wait "$SEED_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

SOURCE_VIDEO="${TMP_DIR}/BT_5s_Stream.mp4"
META_JSON="${TMP_DIR}/bt_server.json"
READY_FILE="${TMP_DIR}/bt_server.ready"
DL_RESULT_JSON="${TMP_DIR}/bt_download_result.json"
DATA_DIR="${TMP_DIR}/data"
mkdir -p "${DATA_DIR}/torrents/movies" "${DATA_DIR}/media/movies"

echo "[BT-E2E] Generating ${DURATION_SEC}s source video for BitTorrent transfer..."
ffmpeg -hide_banner -loglevel error -y   -f lavfi -i "testsrc2=size=640x360:rate=24:duration=${DURATION_SEC}"   -f lavfi -i "sine=frequency=523:sample_rate=48000:duration=${DURATION_SEC}"   -c:v libx264 -pix_fmt yuv420p -profile:v baseline -level 3.0 -preset ultrafast -crf 28   -c:a aac -b:a 96k -movflags +faststart   "$SOURCE_VIDEO"

SRC_SHA256="$(sha256sum "$SOURCE_VIDEO" | awk '{print $1}')"
SRC_SIZE="$(stat -c '%s' "$SOURCE_VIDEO")"

echo "[BT-E2E] Starting minimal BitTorrent server (tracker + peer seeder)..."
python3 "$ROOT_DIR/tests/minimal_bt_server.py" seed   --file "$SOURCE_VIDEO"   --meta-out "$META_JSON"   --ready-file "$READY_FILE"   --piece-length 16384 &
SEED_PID=$!

for _ in $(seq 1 50); do
  [[ -f "$READY_FILE" ]] && break
  sleep 0.1
done
test -s "$META_JSON"

TORRENT_FILE="$(python3 - "$META_JSON" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["torrent_file"])
PY
)"

TORRENTS_TARGET="${DATA_DIR}/torrents/movies/BT_5s_Stream.mp4"
MEDIA_TARGET="${DATA_DIR}/media/movies/BT_5s_Stream.mp4"

echo "[BT-E2E] Executing full BitTorrent transfer into ${TORRENTS_TARGET}..."
python3 "$ROOT_DIR/tests/minimal_bt_server.py" download   --torrent "$TORRENT_FILE"   --out-file "$TORRENTS_TARGET"   --result-out "$DL_RESULT_JSON"

ln -f "$TORRENTS_TARGET" "$MEDIA_TARGET"

DL_SHA256="$(sha256sum "$MEDIA_TARGET" | awk '{print $1}')"
DL_SIZE="$(stat -c '%s' "$MEDIA_TARGET")"
PROBE_DUR="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$MEDIA_TARGET")"

python3 - "$SRC_SHA256" "$DL_SHA256" "$SRC_SIZE" "$DL_SIZE" "$PROBE_DUR" "$DURATION_SEC" "$DL_RESULT_JSON" <<'PY'
import json, sys
src_sha, dl_sha = sys.argv[1], sys.argv[2]
src_sz, dl_sz = int(sys.argv[3]), int(sys.argv[4])
dur = float(sys.argv[5])
expected_dur = float(sys.argv[6])
res = json.load(open(sys.argv[7]))

assert src_sha == dl_sha, f"SHA-256 mismatch after BitTorrent transfer: {src_sha} != {dl_sha}"
assert src_sz == dl_sz and dl_sz == res["bytes_transferred"], "Byte count mismatch"
assert abs(dur - expected_dur) <= 0.35, f"Duration mismatch: {dur} vs {expected_dur}"
print(f"[BT-E2E] Verified full BitTorrent transfer: {dl_sz} bytes, {res['pieces_verified']} pieces, duration={dur:.2f}s, sha256={dl_sha[:16]}...")
PY

echo "[PASS] Full BitTorrent transfer from minimal BitTorrent server succeeded."
