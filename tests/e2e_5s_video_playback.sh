#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REQUIRE_E2E_VIDEO="${REQUIRE_E2E_VIDEO:-0}"
DURATION_SEC="${E2E_VIDEO_DURATION_SEC:-5}"
PORT="${E2E_HTTP_PORT:-18096}"
NFS_PORT="${E2E_NFS_PORT:-20490}"
MOUNTD_PORT="${E2E_MOUNTD_PORT:-20491}"
MIN_NFS_PORT="${E2E_MIN_NFS_PORT:-20495}"

for tool in ffmpeg ffprobe python3 mpv mount umount; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [[ "$REQUIRE_E2E_VIDEO" == "1" ]]; then
      echo "ERROR: Required E2E tool '$tool' not found" >&2
      exit 1
    fi
    echo "[SKIP] $tool not installed; skipping 5s video + NFS E2E test (set REQUIRE_E2E_VIDEO=1 in CI)"
    exit 0
  fi
done

TMP_DIR="$(mktemp -d)"
EXPORT_DIR="${TMP_DIR}/nas_export/srv/data"
CLIENT_MNT="${TMP_DIR}/mnt_data"
MEDIA_SUBDIR="${CLIENT_MNT}/media"
EXT4_IMG="${TMP_DIR}/nas_ext4.img"
UNFS_CFG="${TMP_DIR}/unfs3.exports"
MIN_NFS_META="${TMP_DIR}/min_nfs.json"
MIN_NFS_READY="${TMP_DIR}/min_nfs.ready"
UNFS_PID=""
MIN_NFS_PID=""
SERVER_PID=""
NFS_MOUNTED=0

cleanup() {
  set +e
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  if [[ "$NFS_MOUNTED" -eq 1 ]] && mountpoint -q "$CLIENT_MNT"; then
    umount -l "$CLIENT_MNT" 2>/dev/null || true
  fi
  if [[ -n "$UNFS_PID" ]] && kill -0 "$UNFS_PID" 2>/dev/null; then
    kill "$UNFS_PID" 2>/dev/null || true
    wait "$UNFS_PID" 2>/dev/null || true
  fi
  if [[ -n "$MIN_NFS_PID" ]] && kill -0 "$MIN_NFS_PID" 2>/dev/null; then
    kill "$MIN_NFS_PID" 2>/dev/null || true
    wait "$MIN_NFS_PID" 2>/dev/null || true
  fi
  if mountpoint -q "${TMP_DIR}/nas_export" 2>/dev/null; then
    umount -l "${TMP_DIR}/nas_export" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "${TMP_DIR}/nas_export" "$CLIENT_MNT"

# 1. Create a realistic ext4 backing image for the simulated external NAS export (/srv/data)
if command -v mkfs.ext4 >/dev/null 2>&1 && [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  truncate -s 64M "$EXT4_IMG"
  mkfs.ext4 -q -F "$EXT4_IMG"
  mount -o loop,noatime "$EXT4_IMG" "${TMP_DIR}/nas_export"
fi
mkdir -p "${EXPORT_DIR}/media"

# 2. Generate 5.0s H.264/AAC MP4 sample in staging directory
STAGING_MP4="${TMP_DIR}/test_5s.mp4"
PLAY_LOG="${TMP_DIR}/mpv_playback.log"

echo "[E2E-5S-NFS] Generating ${DURATION_SEC}s H.264/AAC test video..."
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=640x360:rate=24:duration=${DURATION_SEC}" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=${DURATION_SEC}" \
  -c:v libx264 -pix_fmt yuv420p -profile:v baseline -level 3.0 -preset ultrafast -crf 28 \
  -c:a aac -b:a 96k -movflags +faststart \
  "$STAGING_MP4"

probe_dur="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$STAGING_MP4")"
python3 - "$probe_dur" "$DURATION_SEC" <<'PY'
import sys
actual = float(sys.argv[1])
expected = float(sys.argv[2])
if abs(actual - expected) > 0.35:
    raise SystemExit(f"Unexpected media duration: got {actual}s, expected ~{expected}s")
print(f"[E2E-5S-NFS] Verified container duration: {actual:.2f}s")
PY

# 3. Mount NFSv3 export: prefer kernel nfsd, then unfs3, and always ensure a real minimal NFSv3
#    server (tests/minimal_nfs_server.py) is started and mounted via `mount -t nfs` in CI/CD.
cat > "$UNFS_CFG" <<EOF
"${EXPORT_DIR}" 127.0.0.1(rw,sync,no_subtree_check,insecure,all_squash,anonuid=$(id -u),anongid=$(id -g))
EOF

if [[ "${EUID:-$(id -u)}" -eq 0 ]] && modprobe nfsd 2>/dev/null && [[ -d /proc/fs/nfsd ]] && command -v exportfs >/dev/null 2>&1; then
  service rpcbind start 2>/dev/null || /etc/init.d/rpcbind start 2>/dev/null || true
  exportfs -i -o "rw,sync,no_subtree_check,insecure,all_squash,anonuid=$(id -u),anongid=$(id -g)" "127.0.0.1:${EXPORT_DIR}"
  rpc.nfsd 2 2>/dev/null || true
  if mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp" "127.0.0.1:${EXPORT_DIR}" "$CLIENT_MNT" 2>/dev/null; then
    NFS_MOUNTED=1
    echo "[E2E-5S-NFS] Mounted real kernel NFSv3 export at ${CLIENT_MNT}"
  fi
fi

if [[ "$NFS_MOUNTED" -eq 0 ]] && command -v unfsd >/dev/null 2>&1; then
  unfsd -p -e "$UNFS_CFG" -n "$NFS_PORT" -m "$MOUNTD_PORT" -l /dev/null
  UNFS_PID="$(pgrep -f "unfsd.*-n ${NFS_PORT}" | head -n 1 || true)"
  for _ in $(seq 1 30); do
    if mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp,port=${NFS_PORT},mountport=${MOUNTD_PORT}" "127.0.0.1:${EXPORT_DIR}" "$CLIENT_MNT" 2>/dev/null; then
      NFS_MOUNTED=1
      echo "[E2E-5S-NFS] Mounted NFSv3 (unfs3) export on ports ${NFS_PORT}/${MOUNTD_PORT} at ${CLIENT_MNT}"
      break
    fi
    sleep 0.1
  done
fi

if [[ "$NFS_MOUNTED" -eq 0 ]]; then
  echo "[E2E-5S-NFS] Starting minimal real NFSv3 server (tests/minimal_nfs_server.py) on port ${MIN_NFS_PORT}..."
  python3 "$ROOT_DIR/tests/minimal_nfs_server.py" \
    --export-dir "$EXPORT_DIR" \
    --meta-out "$MIN_NFS_META" \
    --ready-file "$MIN_NFS_READY" \
    --host "127.0.0.1" \
    --port "$MIN_NFS_PORT" &
  MIN_NFS_PID=$!

  for _ in $(seq 1 50); do
    [[ -f "$MIN_NFS_READY" ]] && break
    sleep 0.1
  done
  test -s "$MIN_NFS_META"

  if mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp,port=${MIN_NFS_PORT},mountport=${MIN_NFS_PORT}" "127.0.0.1:${EXPORT_DIR}" "$CLIENT_MNT"; then
    NFS_MOUNTED=1
    echo "[E2E-5S-NFS] Mounted minimal real NFSv3 server at ${CLIENT_MNT} (port ${MIN_NFS_PORT})"
  fi
fi

if [[ "$NFS_MOUNTED" -ne 1 ]]; then
  if [[ "$REQUIRE_E2E_VIDEO" == "1" ]]; then
    echo "ERROR: Could not mount real NFSv3 server onto ${CLIENT_MNT}" >&2
    exit 1
  fi
  echo "[SKIP] NFSv3 mount not permitted/available in current environment; skipping NFS playback test"
  exit 0
fi

# 4. Write media file into the mounted NFS share and verify it exists on the NAS export path
cp "$STAGING_MP4" "${MEDIA_SUBDIR}/test_5s.mp4"
test -s "${EXPORT_DIR}/media/test_5s.mp4"
echo "[E2E-5S-NFS] Verified 5s media file written over NFSv3 to external export."

# 5. Serve from the NFS-mounted directory over HTTP and play all 5 seconds with mpv
python3 - "$MEDIA_SUBDIR" "$PORT" <<'PY' &
import functools
import http.server
import sys

directory, port = sys.argv[1], int(sys.argv[2])
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
httpd = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
httpd.serve_forever()
PY
SERVER_PID=$!

ready=0
for _ in $(seq 1 50); do
  if python3 - "$PORT" <<'PY' 2>/dev/null
import sys, urllib.request
with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/test_5s.mp4", timeout=1) as r:
    assert r.status == 200
PY
  then
    ready=1
    break
  fi
  sleep 0.1
done

if [[ "$ready" -ne 1 ]]; then
  echo "ERROR: HTTP server over NFS mount did not become ready on port ${PORT}" >&2
  exit 1
fi

echo "[E2E-5S-NFS] Playing 5s NFS-backed video stream via mpv (vo=null, ao=null)..."
t_start="$(date +%s)"
mpv --no-config --really-quiet \
  --vo=null --ao=null \
  "http://127.0.0.1:${PORT}/test_5s.mp4" >"$PLAY_LOG" 2>&1
t_end="$(date +%s)"
elapsed=$((t_end - t_start))

echo "[E2E-5S-NFS] Playback finished in ${elapsed}s wall-clock time (expected ~${DURATION_SEC}s)."
if [[ "$elapsed" -lt 3 ]] || [[ "$elapsed" -gt 20 ]]; then
  echo "ERROR: Suspicious playback wall-clock duration (${elapsed}s) for a ${DURATION_SEC}s NFS video" >&2
  cat "$PLAY_LOG" >&2 || true
  exit 1
fi

echo "[PASS] Full 5s NFS-backed video E2E playback test passed (elapsed=${elapsed}s)."
