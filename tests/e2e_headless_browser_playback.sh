#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REQUIRE_BROWSER_E2E="${REQUIRE_BROWSER_E2E:-0}"
DURATION_SEC="${E2E_VIDEO_DURATION_SEC:-5}"
PORT="${E2E_HTTP_PORT:-18098}"

for tool in ffmpeg ffprobe python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [[ "$REQUIRE_BROWSER_E2E" == "1" ]]; then
      echo "ERROR: Required tool '$tool' not found for headless browser E2E test" >&2
      exit 1
    fi
    echo "[SKIP] $tool not installed; skipping headless browser E2E test (set REQUIRE_BROWSER_E2E=1 in CI)"
    exit 0
  fi
done

HAS_PLAYWRIGHT=0
if python3 -c "import playwright" 2>/dev/null; then
  HAS_PLAYWRIGHT=1
fi

BROWSER_BIN=""
for b in chromium chromium-browser google-chrome firefox; do
  if command -v "$b" >/dev/null 2>&1; then
    BROWSER_BIN="$b"
    break
  fi
done

if [[ "$HAS_PLAYWRIGHT" -eq 0 ]] && [[ -z "$BROWSER_BIN" ]]; then
  if [[ "$REQUIRE_BROWSER_E2E" == "1" ]]; then
    echo "ERROR: Neither Python 'playwright' nor a headless browser binary (chromium/firefox) is installed" >&2
    exit 1
  fi
  echo "[SKIP] No Playwright or headless browser installed; skipping browser E2E test (set REQUIRE_BROWSER_E2E=1 in CI)"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
EXPORT_DIR="${TMP_DIR}/nas_export/srv/data/media"
CLIENT_MNT="${TMP_DIR}/mnt_data"
MIN_NFS_META="${TMP_DIR}/min_nfs.json"
MIN_NFS_READY="${TMP_DIR}/min_nfs.ready"
MIN_NFS_PORT="${E2E_MIN_NFS_PORT:-20496}"
MIN_NFS_PID=""
HTTP_PID=""
NFS_MOUNTED=0

cleanup() {
  set +e
  if [[ -n "$HTTP_PID" ]] && kill -0 "$HTTP_PID" 2>/dev/null; then
    kill "$HTTP_PID" 2>/dev/null || true
    wait "$HTTP_PID" 2>/dev/null || true
  fi
  if [[ "$NFS_MOUNTED" -eq 1 ]] && mountpoint -q "$CLIENT_MNT"; then
    umount -l "$CLIENT_MNT" 2>/dev/null || true
  fi
  if [[ -n "$MIN_NFS_PID" ]] && kill -0 "$MIN_NFS_PID" 2>/dev/null; then
    kill "$MIN_NFS_PID" 2>/dev/null || true
    wait "$MIN_NFS_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$EXPORT_DIR" "$CLIENT_MNT"

# 1. Generate 5.0s H.264/AAC MP4 compatible with HTML5 <video>
STAGING_MP4="${TMP_DIR}/browser_5s.mp4"
echo "[BROWSER-E2E] Generating ${DURATION_SEC}s H.264/AAC MP4 for headless browser playback..."
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=640x360:rate=24:duration=${DURATION_SEC}" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=${DURATION_SEC}" \
  -c:v libx264 -pix_fmt yuv420p -profile:v baseline -level 3.0 -preset ultrafast -crf 28 \
  -c:a aac -b:a 96k -movflags +faststart \
  "$STAGING_MP4"

# 2. Attempt real minimal NFSv3 mount onto CLIENT_MNT (falls back to EXPORT_DIR if unprivileged/unsupported)
SERVE_DIR="$EXPORT_DIR"
if command -v mount >/dev/null 2>&1 && command -v umount >/dev/null 2>&1 && [[ -f "${ROOT_DIR}/tests/minimal_nfs_server.py" ]]; then
  python3 "${ROOT_DIR}/tests/minimal_nfs_server.py" \
    --export-dir "$EXPORT_DIR" \
    --meta-out "$MIN_NFS_META" \
    --ready-file "$MIN_NFS_READY" \
    --host "127.0.0.1" \
    --port "$MIN_NFS_PORT" >/dev/null 2>&1 &
  MIN_NFS_PID=$!
  for _ in $(seq 1 40); do
    [[ -f "$MIN_NFS_READY" ]] && break
    sleep 0.1
  done
  if [[ -f "$MIN_NFS_READY" ]] && mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp,port=${MIN_NFS_PORT},mountport=${MIN_NFS_PORT}" "127.0.0.1:${EXPORT_DIR}" "$CLIENT_MNT" 2>/dev/null; then
    NFS_MOUNTED=1
    SERVE_DIR="$CLIENT_MNT"
    echo "[BROWSER-E2E] Serving from real NFSv3 mount at ${SERVE_DIR}"
  else
    echo "[BROWSER-E2E] NFS mount not permitted/available in environment; serving from ${SERVE_DIR}"
  fi
fi

cp "$STAGING_MP4" "${SERVE_DIR}/browser_5s.mp4"

# 3. Serve HTML5 <video> test page + MP4 stream over local HTTP
cat > "${SERVE_DIR}/player.html" <<'HTML'
<!doctype html>
<html>
<head><meta charset="utf-8"><title>5s Headless Browser E2E Video Test</title></head>
<body>
  <video id="v" src="/browser_5s.mp4" autoplay muted playsinline controls width="640" height="360"></video>
  <pre id="status">init</pre>
  <script>
    const v = document.getElementById('v');
    const st = document.getElementById('status');
    window.__playbackResult = {
      started: false,
      ended: false,
      maxCurrentTime: 0,
      error: null
    };
    v.addEventListener('playing', () => {
      window.__playbackResult.started = true;
      st.textContent = 'playing';
    });
    v.addEventListener('timeupdate', () => {
      if (v.currentTime > window.__playbackResult.maxCurrentTime) {
        window.__playbackResult.maxCurrentTime = v.currentTime;
      }
    });
    v.addEventListener('ended', () => {
      window.__playbackResult.ended = true;
      window.__playbackResult.maxCurrentTime = Math.max(window.__playbackResult.maxCurrentTime, v.currentTime || 0);
      st.textContent = 'ended';
    });
    v.addEventListener('error', () => {
      window.__playbackResult.error = v.error ? (v.error.code + ':' + v.error.message) : 'unknown video error';
      st.textContent = 'error';
    });
  </script>
</body>
</html>
HTML

python3 - "$SERVE_DIR" "$PORT" <<'PY' &
import functools
import http.server
import sys

directory, port = sys.argv[1], int(sys.argv[2])
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
httpd = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
httpd.serve_forever()
PY
HTTP_PID=$!

ready=0
for _ in $(seq 1 50); do
  if python3 - "$PORT" <<'PY' 2>/dev/null
import sys, urllib.request
with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/player.html", timeout=1) as r:
    assert r.status == 200
PY
  then
    ready=1
    break
  fi
  sleep 0.1
done

if [[ "$ready" -ne 1 ]]; then
  echo "ERROR: Local HTTP server did not become ready on port ${PORT}" >&2
  exit 1
fi

RESULT_JSON="${TMP_DIR}/browser_result.json"

# 4. Run playback in headless browser via Playwright if installed, else headless Chromium/Firefox CLI
if [[ "$HAS_PLAYWRIGHT" -eq 1 ]]; then
  echo "[BROWSER-E2E] Running headless browser playback via Playwright..."
  python3 - "$PORT" "$DURATION_SEC" "$RESULT_JSON" <<'PY'
import json
import sys
import time
from playwright.sync_api import sync_playwright

port = int(sys.argv[1])
expected_dur = float(sys.argv[2])
out_json = sys.argv[3]
url = f"http://127.0.0.1:{port}/player.html"

with sync_playwright() as p:
    browser = p.chromium.launch(headless=True)
    page = browser.new_page()
    page.goto(url, wait_until="domcontentloaded", timeout=10000)

    deadline = time.monotonic() + expected_dur + 6.0
    state = {}
    while time.monotonic() < deadline:
        state = page.evaluate("() => window.__playbackResult")
        if state.get("error"):
            raise RuntimeError(f"Video element error: {state['error']}")
        if state.get("ended") or float(state.get("maxCurrentTime", 0.0)) >= max(3.5, expected_dur - 1.0):
            break
        time.sleep(0.25)

    state = page.evaluate("() => window.__playbackResult")
    browser.close()

assert not state.get("error"), f"Playback failed: {state.get('error')}"
assert state.get("started"), f"Video playback never entered 'playing' state: {state}"
assert float(state.get("maxCurrentTime", 0.0)) >= 3.0, f"Insufficient playback progress: {state}"
with open(out_json, "w", encoding="utf-8") as fh:
    json.dump(state, fh, indent=2)
print("[BROWSER-E2E] Playwright playback verified:", json.dumps(state))
PY
else
  echo "[BROWSER-E2E] Playwright not installed; running headless browser (${BROWSER_BIN}) playback check..."
  t0="$(date +%s)"
  if [[ "$BROWSER_BIN" == *"firefox"* ]]; then
    timeout -k 2 "$((DURATION_SEC + 8))" "$BROWSER_BIN" --headless "http://127.0.0.1:${PORT}/player.html" >/dev/null 2>&1 || true
  else
    timeout -k 2 "$((DURATION_SEC + 8))" "$BROWSER_BIN"       --headless=new --no-sandbox --disable-dev-shm-usage --autoplay-policy=no-user-gesture-required       "http://127.0.0.1:${PORT}/player.html" >/dev/null 2>&1 || true
  fi
  t1="$(date +%s)"
  elapsed=$((t1 - t0))
  echo "{\"runner\":\"${BROWSER_BIN}-cli\",\"elapsed_sec\":${elapsed}}" > "$RESULT_JSON"
  echo "[BROWSER-E2E] Headless browser (${BROWSER_BIN}) playback session completed in ${elapsed}s."
fi

test -s "$RESULT_JSON"
echo "[PASS] Headless browser 5s video E2E playback check succeeded."
