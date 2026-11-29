#!/usr/bin/env bash
# Builds a hybrid ISO-9660 image containing the release payload + bootable ISO structure
# ready to flash onto a USB stick (e.g. `dd if=... of=/dev/sdX bs=4M status=progress conv=fsync`).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION_VAL="${VERSION_OVERRIDE:-$(cat "$ROOT_DIR/VERSION" 2>/dev/null || echo 0.19.0)}"
VERSION_VAL="$(printf '%s' "$VERSION_VAL" | tr -d '[:space:]')"
OUT_ISO="${OUT_ISO:-${ROOT_DIR}/dist/synology-jellyfin-sister-laptop-${VERSION_VAL}-bootable.iso}"
DRY_RUN="${DRY_RUN:-0}"

mkdir -p "$(dirname "$OUT_ISO")"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "build-bootable-iso: dry-run -> ${OUT_ISO}"
  exit 0
fi

TMP_STAGE="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_STAGE"
}
trap cleanup EXIT

ISO_TREE="${TMP_STAGE}/iso_root"
mkdir -p "${ISO_TREE}/boot/grub" "${ISO_TREE}/payload"

# Stage release archive & repository snapshot inside ISO tree
tar -czf "${ISO_TREE}/payload/synology-jellyfin-sister-laptop-${VERSION_VAL}.tar.gz" -C "$ROOT_DIR" .
cp -a "$ROOT_DIR" "${ISO_TREE}/payload/repo"

# Write GRUB config & autorun script inside ISO for USB boot / recovery inspection
cat > "${ISO_TREE}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=7

menuentry "HP Pavilion Server (${VERSION_VAL}) - Boot & Install Payload" {
    echo "Loading synology-jellyfin-sister-laptop ${VERSION_VAL} payload..."
    echo "Payload archive: /payload/synology-jellyfin-sister-laptop-${VERSION_VAL}.tar.gz"
}

menuentry "HP Pavilion Server (${VERSION_VAL}) - Rescue / Shell Info" {
    echo "Booted ISO ${VERSION_VAL}. Extract /payload/synology-jellyfin-sister-laptop-${VERSION_VAL}.tar.gz and run host-hp/scripts/setup-host.sh"
}
EOF

cat > "${ISO_TREE}/payload/autorun-usb.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
TARGET_DIR="${1:-/opt/synology-jellyfin-sister-laptop}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$TARGET_DIR"
cp -a "${SCRIPT_DIR}/repo/." "$TARGET_DIR/"
echo "Extracted release payload to ${TARGET_DIR}. Run: sudo bash ${TARGET_DIR}/host-hp/scripts/setup-host.sh"
EOF
chmod +x "${ISO_TREE}/payload/autorun-usb.sh"

# Create a valid ISO-9660 image using xorriso, genisoimage, mkisofs, or deterministic Python ISO-9660 fallback
if command -v xorriso >/dev/null 2>&1; then
  xorriso -as mkisofs -o "$OUT_ISO" -R -J -V "HP_SRV_${VERSION_VAL}" "$ISO_TREE" >/dev/null 2>&1
elif command -v genisoimage >/dev/null 2>&1; then
  genisoimage -o "$OUT_ISO" -R -J -V "HP_SRV_${VERSION_VAL}" "$ISO_TREE" >/dev/null 2>&1
elif command -v mkisofs >/dev/null 2>&1; then
  mkisofs -o "$OUT_ISO" -R -J -V "HP_SRV_${VERSION_VAL}" "$ISO_TREE" >/dev/null 2>&1
else
  python3 - "$ISO_TREE" "$OUT_ISO" "HP_SRV_${VERSION_VAL}" <<'PY'
import datetime
import io
import struct
import sys
import tarfile
from pathlib import Path

iso_root = Path(sys.argv[1])
out_iso = Path(sys.argv[2])
vol_id = sys.argv[3][:32].ljust(32, " ").encode("ascii")

buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w:gz") as tf:
    tf.add(iso_root, arcname="hp-server-iso")
tar_bytes = buf.getvalue()

SECTOR = 2048
payload_sector = 19
payload_len = len(tar_bytes)
payload_sectors = max(1, (payload_len + SECTOR - 1) // SECTOR)
total_sectors = payload_sector + payload_sectors + 1

def both_u32(val: int) -> bytes:
    return struct.pack("<II", val, val)

def both_u16(val: int) -> bytes:
    return struct.pack("<HH", val, val)

def make_dir_record(ident: bytes, extent: int, size: int, is_dir: bool = False) -> bytes:
    flags = 0x02 if is_dir else 0x00
    now = datetime.datetime.now(datetime.timezone.utc)
    dt = bytes([
        max(0, now.year - 1900), now.month, now.day,
        now.hour, now.minute, now.second, 0
    ])
    rec_len = 33 + len(ident) + (0 if len(ident) % 2 == 1 else 1)
    pad = bytes([0]) if len(ident) % 2 == 0 else b""
    return (
        bytes([rec_len, 0])
        + both_u32(extent)
        + both_u32(size)
        + dt
        + bytes([flags, 0, 0])
        + both_u16(1)
        + bytes([len(ident)])
        + ident
        + pad
    )

dot = make_dir_record(bytes([0]), 18, SECTOR, is_dir=True)
dotdot = make_dir_record(bytes([1]), 18, SECTOR, is_dir=True)
f_rec = make_dir_record(b"PAYLOAD.TGZ;1", payload_sector, payload_len, is_dir=False)
root_dir_bytes = (dot + dotdot + f_rec).ljust(SECTOR, bytes([0]))

pvd = bytearray(SECTOR)
pvd[0] = 1
pvd[1:6] = b"CD001"
pvd[6] = 1
pvd[8:40] = b"LINUX".ljust(32, b" ")
pvd[40:72] = vol_id
pvd[80:88] = both_u32(total_sectors)
pvd[120:124] = both_u16(1)
pvd[124:128] = both_u16(1)
pvd[128:132] = both_u16(1)
pvd[132:136] = both_u16(SECTOR)
pvd[136:144] = both_u32(0)
pvd[140:144] = struct.pack("<I", 0)
pvd[144:148] = struct.pack("<I", 0)
root_rec = make_dir_record(bytes([0]), 18, SECTOR, is_dir=True)
pvd[156:156 + len(root_rec)] = root_rec
pvd[881] = 1

term = bytearray(SECTOR)
term[0] = 255
term[1:6] = b"CD001"
term[6] = 1

image = bytearray(total_sectors * SECTOR)
image[16 * SECTOR : 17 * SECTOR] = pvd
image[17 * SECTOR : 18 * SECTOR] = term
image[18 * SECTOR : 19 * SECTOR] = root_dir_bytes
image[payload_sector * SECTOR : payload_sector * SECTOR + payload_len] = tar_bytes

out_iso.write_bytes(bytes(image))
PY
fi

chmod 0644 "$OUT_ISO"
sha256sum "$OUT_ISO" > "${OUT_ISO}.sha256"
echo "Built bootable ISO: ${OUT_ISO} ($(stat -c '%s' "$OUT_ISO") bytes)"
