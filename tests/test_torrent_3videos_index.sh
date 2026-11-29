#!/usr/bin/env bash
set -euo pipefail

REQUIRE_TORRENT_E2E="${REQUIRE_TORRENT_E2E:-0}"
DURATION_SEC="${E2E_VIDEO_DURATION_SEC:-5}"
QBIT_URL="${QBIT_URL:-http://127.0.0.1:8081}"

for tool in ffmpeg ffprobe python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    if [[ "$REQUIRE_TORRENT_E2E" == "1" ]]; then
      echo "ERROR: Required tool '$tool' not found for torrent + 3-video indexing test" >&2
      exit 1
    fi
    echo "[SKIP] $tool not installed; skipping 3-video torrent & indexing test (set REQUIRE_TORRENT_E2E=1 in CI)"
    exit 0
  fi
done

TMP_DIR="$(mktemp -d)"
EXPORT_ROOT="${TMP_DIR}/nas_export/srv/data"
CLIENT_MNT="${TMP_DIR}/mnt_data"
UNFS_CFG="${TMP_DIR}/unfs3.exports"
UNFS_PID=""
NFS_MOUNTED=0
NFS_PORT="${E2E_NFS_PORT:-20492}"
MOUNTD_PORT="${E2E_MOUNTD_PORT:-20493}"

cleanup() {
  set +e
  if [[ "$NFS_MOUNTED" -eq 1 ]] && mountpoint -q "$CLIENT_MNT"; then
    umount -l "$CLIENT_MNT" 2>/dev/null || true
  fi
  if [[ -n "$UNFS_PID" ]] && kill -0 "$UNFS_PID" 2>/dev/null; then
    kill "$UNFS_PID" 2>/dev/null || true
    wait "$UNFS_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "${EXPORT_ROOT}/torrents/movies" "${EXPORT_ROOT}/torrents/tv"          "${EXPORT_ROOT}/media/movies" "${EXPORT_ROOT}/media/tv" "$CLIENT_MNT"

# 1. Mount simulated external NFSv3 share onto /data test mountpoint
cat > "$UNFS_CFG" <<EOF
"${EXPORT_ROOT}" 127.0.0.1(rw,sync,no_subtree_check,insecure,all_squash,anonuid=$(id -u),anongid=$(id -g))
EOF

if [[ "${EUID:-$(id -u)}" -eq 0 ]] && modprobe nfsd 2>/dev/null && [[ -d /proc/fs/nfsd ]] && command -v exportfs >/dev/null 2>&1; then
  service rpcbind start 2>/dev/null || /etc/init.d/rpcbind start 2>/dev/null || true
  exportfs -i -o "rw,sync,no_subtree_check,insecure,all_squash,anonuid=$(id -u),anongid=$(id -g)" "127.0.0.1:${EXPORT_ROOT}"
  rpc.nfsd 2 2>/dev/null || true
  if mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp" "127.0.0.1:${EXPORT_ROOT}" "$CLIENT_MNT" 2>/dev/null; then
    NFS_MOUNTED=1
  fi
fi

if [[ "$NFS_MOUNTED" -eq 0 ]] && command -v unfsd >/dev/null 2>&1; then
  unfsd -p -e "$UNFS_CFG" -n "$NFS_PORT" -m "$MOUNTD_PORT" -l /dev/null
  UNFS_PID="$(pgrep -f "unfsd.*-n ${NFS_PORT}" | head -n 1 || true)"
  for _ in $(seq 1 30); do
    if mount -t nfs -o "vers=3,rsize=65536,wsize=65536,noatime,nolock,tcp,port=${NFS_PORT},mountport=${MOUNTD_PORT}" "127.0.0.1:${EXPORT_ROOT}" "$CLIENT_MNT" 2>/dev/null; then
      NFS_MOUNTED=1
      break
    fi
    sleep 0.1
  done
fi

# Fallback to direct export directory if unprivileged sandbox cannot mount NFS
DATA_ROOT="$EXPORT_ROOT"
if [[ "$NFS_MOUNTED" -eq 1 ]]; then
  DATA_ROOT="$CLIENT_MNT"
  echo "[TORRENT-E2E] Using mounted NFSv3 share at ${DATA_ROOT}"
else
  echo "[TORRENT-E2E] NFS mount unavailable in sandbox; exercising torrent staging/import/index layout on ${DATA_ROOT}"
fi

mkdir -p "${DATA_ROOT}/torrents/movies" "${DATA_ROOT}/torrents/tv"          "${DATA_ROOT}/media/movies" "${DATA_ROOT}/media/tv" "${DATA_ROOT}/index"

# 2. Generate three 5-second videos of distinct container/codec types
V1="${TMP_DIR}/sample_h264_aac.mp4"
V2="${TMP_DIR}/sample_mpeg2_mp2.mkv"
V3="${TMP_DIR}/sample_vp9_opus.webm"

echo "[TORRENT-E2E] Generating 3 distinct 5s test videos..."
ffmpeg -hide_banner -loglevel error -y   -f lavfi -i "testsrc2=size=640x360:rate=24:duration=${DURATION_SEC}"   -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=${DURATION_SEC}"   -c:v libx264 -pix_fmt yuv420p -profile:v baseline -level 3.0 -preset ultrafast -crf 28   -c:a aac -b:a 96k -movflags +faststart "$V1"

ffmpeg -hide_banner -loglevel error -y   -f lavfi -i "smptebars=size=720x576:rate=25:duration=${DURATION_SEC}"   -f lavfi -i "sine=frequency=660:sample_rate=48000:duration=${DURATION_SEC}"   -c:v mpeg2video -b:v 800k -c:a mp2 -b:a 128k "$V2"

ffmpeg -hide_banner -loglevel error -y   -f lavfi -i "mandelbrot=size=640x360:rate=24:duration=${DURATION_SEC}"   -f lavfi -i "sine=frequency=880:sample_rate=48000:duration=${DURATION_SEC}"   -c:v libvpx-vp9 -b:v 600k -deadline realtime -cpu-used 4 -c:a libopus -b:a 96k "$V3"

# 3. Check live qBittorrent / Gluetun endpoint if available, and stage all 3 videos into /data/torrents
if python3 - "$QBIT_URL" <<'PY' 2>/dev/null
import sys, urllib.request
with urllib.request.urlopen(f"{sys.argv[1]}/api/v2/app/version", timeout=1) as r:
    print("[TORRENT-E2E] Live qBittorrent API reachable:", r.status, r.read().decode("utf-8", "replace").strip())
PY
then
  :
else
  echo "[TORRENT-E2E] Live qBittorrent API not running on ${QBIT_URL}; simulating torrent completion into /data/torrents"
fi

cp "$V1" "${DATA_ROOT}/torrents/movies/Video1_H264_AAC_5s.mp4"
cp "$V2" "${DATA_ROOT}/torrents/tv/Video2_MPEG2_MP2_5s.mkv"
cp "$V3" "${DATA_ROOT}/torrents/movies/Video3_VP9_OPUS_5s.webm"

# 4. Simulate Arr hardlink / atomic import from /data/torrents -> /data/media
ln -f "${DATA_ROOT}/torrents/movies/Video1_H264_AAC_5s.mp4" "${DATA_ROOT}/media/movies/Video1_H264_AAC_5s.mp4"
ln -f "${DATA_ROOT}/torrents/tv/Video2_MPEG2_MP2_5s.mkv" "${DATA_ROOT}/media/tv/Video2_MPEG2_MP2_5s.mkv"
ln -f "${DATA_ROOT}/torrents/movies/Video3_VP9_OPUS_5s.webm" "${DATA_ROOT}/media/movies/Video3_VP9_OPUS_5s.webm"

# 5. Probe all 3 videos and index them into a structured JSON media index
INDEX_JSON="${DATA_ROOT}/index/media_index.json"
python3 - "$DATA_ROOT/media" "$INDEX_JSON" "$DURATION_SEC" <<'PY'
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

media_dir = Path(sys.argv[1])
index_path = Path(sys.argv[2])
expected_dur = float(sys.argv[3])

entries = []
for f in sorted(media_dir.rglob("*")):
    if not f.is_file():
        continue
    probe_raw = subprocess.check_output(
        [
            "ffprobe", "-v", "error",
            "-show_entries", "format=format_name,duration,size",
            "-show_entries", "stream=codec_name,codec_type,width,height",
            "-of", "json",
            str(f),
        ],
        text=True,
    )
    info = json.loads(probe_raw)
    fmt = info.get("format", {})
    dur = float(fmt.get("duration", 0.0))
    assert abs(dur - expected_dur) <= 0.4, f"{f.name} duration {dur}s != {expected_dur}s"
    sha256 = hashlib.sha256(f.read_bytes()).hexdigest()
    st = f.stat()
    entries.append({
        "file": str(f.relative_to(media_dir)),
        "inode": st.st_ino,
        "nlink": st.st_nlink,
        "size_bytes": st.st_size,
        "duration_sec": round(dur, 3),
        "format_name": fmt.get("format_name"),
        "sha256": sha256,
        "streams": info.get("streams", []),
    })

assert len(entries) == 3, f"Expected 3 indexed videos, got {len(entries)}"
codecs = {
    s.get("codec_name")
    for item in entries
    for s in item["streams"]
    if s.get("codec_type") == "video"
}
assert len(codecs) == 3, f"Expected 3 distinct video codecs, got {codecs}"

payload = {
    "indexed_count": len(entries),
    "distinct_video_codecs": sorted(codecs),
    "items": entries,
}
index_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
print("[TORRENT-E2E] Indexed 3 distinct 5s videos into:", index_path)
print(json.dumps(payload, indent=2))
PY

test -s "$INDEX_JSON"
echo "[PASS] Torrent staging, hardlink import, and 3-video indexing test succeeded."
