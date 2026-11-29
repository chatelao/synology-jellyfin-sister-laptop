#!/usr/bin/env bash
# Directly derived from five-second-browser-main/src/config/zram-setup.sh
# Configures 1024M 4-stream LZ4 zram0 swap on HP Pavilion 17-g111nz (4 GB DDR3L-1600)
set -euo pipefail

MOCK_MODE="${MOCK_MODE:-0}"
ZRAM_SIZE="${ZRAM_SIZE:-1024M}"
ZRAM_ALGO="${ZRAM_ALGO:-lz4}"
ZRAM_STREAMS="${ZRAM_STREAMS:-4}"

if [[ "$MOCK_MODE" == "1" ]]; then
  echo "zram0: mock mode ${ZRAM_SIZE} ${ZRAM_ALGO} max_comp_streams=${ZRAM_STREAMS}"
  exit 0
fi

modprobe zram 2>/dev/null || true

if [[ ! -d /sys/block/zram0 ]]; then
  echo "zram0 not available, skipping" >&2
  exit 0
fi

# Idempotent reset if already active
if swapon --noheadings --show=NAME | grep -qx "/dev/zram0"; then
  echo "zram0: already active"
  exit 0
fi

echo 1 > /sys/block/zram0/reset 2>/dev/null || true
echo "$ZRAM_ALGO" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
echo "$ZRAM_STREAMS" > /sys/block/zram0/max_comp_streams 2>/dev/null || true
echo "$ZRAM_SIZE" > /sys/block/zram0/disksize

mkswap /dev/zram0 >/dev/null
swapon -p 100 /dev/zram0

sysctl -w vm.swappiness=100 vm.page-cluster=0 >/dev/null 2>&1 || true
echo "zram0: configured ${ZRAM_SIZE} ${ZRAM_ALGO} swap (priority 100)"
