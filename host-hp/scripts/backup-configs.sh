#!/usr/bin/env bash
# Nightly configuration backup to /data/backups/hosts/<HOST_ID>/
# Using a per-host subdirectory prevents collisions when replacing or testing another host
# (e.g. ThinClient Wyse or another laptop) against the same NAS share.
set -euo pipefail

HOST_ID="${HOST_ID:-$(hostname -s 2>/dev/null || echo hp-laptop)}"
BACKUP_ROOT="${BACKUP_ROOT:-/data/backups/hosts/${HOST_ID}}"
LOCK_FILE="${LOCK_FILE:-/run/hp-config-backup.lock}"
DRY_RUN="${DRY_RUN:-0}"

if [[ "$DRY_RUN" != "1" ]] && ! mountpoint -q /data; then
  echo "ERROR: /data is not mounted; aborting backup to avoid filling rootfs." >&2
  exit 1
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Backup already running; exiting." >&2
  exit 0
fi

RSYNC_OPTS=(-aHAX --delete --numeric-ids --exclude='*.log' --exclude='cache/' --exclude='transcodes/')
if [[ "$DRY_RUN" == "1" ]]; then
  RSYNC_OPTS+=(--dry-run)
  echo "backup-configs: dry-run mode -> ${BACKUP_ROOT}"
  exit 0
fi

mkdir -p "${BACKUP_ROOT}/stacks" "${BACKUP_ROOT}/cups" "${BACKUP_ROOT}/etc"
rsync "${RSYNC_OPTS[@]}" /opt/stacks/ "${BACKUP_ROOT}/stacks/"
rsync "${RSYNC_OPTS[@]}" /etc/cups/ "${BACKUP_ROOT}/cups/"
rsync -a /etc/fstab /etc/nftables.conf /etc/default/hp-net-tune /etc/udev/rules.d/50-usb-realtek-net.rules "${BACKUP_ROOT}/etc/"

echo "backup-configs: completed at $(date -Iseconds)"
