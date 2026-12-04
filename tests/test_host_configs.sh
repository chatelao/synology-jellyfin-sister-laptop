#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

zram_out="$(MOCK_MODE=1 bash "$ROOT_DIR/host-hp/scripts/zram-setup.sh")"
[[ "$zram_out" == *"1024M lz4 max_comp_streams=4"* ]]

net_out="$(MOCK_MODE=1 bash "$ROOT_DIR/host-hp/scripts/hp-net-tune.sh")"
[[ "$net_out" == *"WIFI_MODE=test"* ]] && [[ "$net_out" == *"ONBOARD_100M_MODE=auto"* ]] && [[ "$net_out" == *"ethtool -K"* ]]

bak_out="$(DRY_RUN=1 LOCK_FILE="$(mktemp -u)" bash "$ROOT_DIR/host-hp/scripts/backup-configs.sh")"
[[ "$bak_out" == *"dry-run mode"* ]]

if grep -v "^[[:space:]]*#" "$ROOT_DIR/host-hp/etc/default/grub.d/99-hp-server.cfg" | grep -q "mitigations=off"; then
  echo "ERROR: mitigations=off must not be set on 24/7 server" >&2
  exit 1
fi
grep -q '^GRUB_TIMEOUT=7$' "$ROOT_DIR/host-hp/etc/default/grub.d/99-hp-server.cfg"
grep -q "consoleblank=60" "$ROOT_DIR/host-hp/etc/default/grub.d/99-hp-server.cfg"

grep -q 'ATTR{idVendor}=="0bda"' "$ROOT_DIR/host-hp/etc/udev/rules.d/50-usb-realtek-net.rules"
grep -q 'ATTR{idProduct}=="8153"' "$ROOT_DIR/host-hp/etc/udev/rules.d/50-usb-realtek-net.rules"
grep -q 'HandleLidSwitch=ignore' "$ROOT_DIR/host-hp/etc/systemd/logind.conf.d/99-ignore-lid.conf"

if grep -qE '^[[:space:]]*flush[[:space:]]+ruleset' "$ROOT_DIR/host-hp/etc/nftables.conf"; then
  echo "ERROR: host nftables.conf must not flush ruleset (would wipe Docker chains)" >&2
  exit 1
fi
if grep -qE '\b1883\b' "$ROOT_DIR/host-hp/etc/nftables.conf"; then
  echo "ERROR: Unused port 1883 should not be open in nftables.conf" >&2
  exit 1
fi

grep -q 'vers=3' "$ROOT_DIR/host-hp/etc/fstab.nfs.example"
grep -q '_netdev' "$ROOT_DIR/host-hp/etc/fstab.nfs.example"
grep -q 'RequiresMountsFor=/data' "$ROOT_DIR/host-hp/etc/systemd/system/docker.service.d/10-wait-nfs-data.conf"
grep -q 'eol=lf' "$ROOT_DIR/.gitattributes"

grep -q '/data/state/media/sonarr:/config' "$ROOT_DIR/stacks/media/compose.yaml"
grep -q '/data/state/media/radarr:/config' "$ROOT_DIR/stacks/media/compose.yaml"
grep -q '/data/state/infra/homeassistant/config:/config' "$ROOT_DIR/stacks/infra/compose.yaml"
grep -q '/data/backups/hosts/' "$ROOT_DIR/host-hp/scripts/backup-configs.sh"

grep -q 'vm.vfs_cache_pressure = 50' "$ROOT_DIR/host-hp/etc/sysctl.d/99-hp-server-perf.conf"
grep -q 'RuntimeMaxUse=32M' "$ROOT_DIR/host-hp/etc/systemd/journald.conf.d/99-ram-cap.conf"
grep -q 'tso on gso on gro on rx on tx on' "$ROOT_DIR/host-hp/scripts/hp-net-tune.sh"
grep -q 'IDLE_GOVERNOR' "$ROOT_DIR/host-hp/scripts/hp-net-tune.sh"
grep -q 'ACTIVE_GOVERNOR' "$ROOT_DIR/host-hp/scripts/hp-net-tune.sh"
test -f "$ROOT_DIR/host-hp/etc/systemd/system/hp-cpu-scale.timer"

python3 -m py_compile "$ROOT_DIR/tests/minimal_bt_server.py"
python3 -m py_compile "$ROOT_DIR/tests/minimal_nfs_server.py"
bash -n "$ROOT_DIR/tests/e2e_5s_video_playback.sh"
bash -n "$ROOT_DIR/tests/e2e_bittorrent_transfer.sh"
bash -n "$ROOT_DIR/tests/e2e_headless_browser_playback.sh"
bash -n "$ROOT_DIR/tests/test_torrent_3videos_index.sh"
grep -q 'actions/cache@v4' "$ROOT_DIR/.github/workflows/ci.yml"
grep -q 'ms-playwright' "$ROOT_DIR/.github/workflows/ci.yml"

disc_out="$(MOCK_MODE=1 bash "$ROOT_DIR/host-hp/scripts/disc-rip-stream.sh" status)"
[[ "$disc_out" == *"cmd=status"* ]] && [[ "$disc_out" == *"/dev/sr0"* ]]
grep -q 'NIC_MTU=' "$ROOT_DIR/host-hp/etc/default/hp-net-tune"
grep -q 'DISC_RIP_DIR=' "$ROOT_DIR/host-hp/etc/default/hp-net-tune"

bash -n "$ROOT_DIR/host-hp/scripts/decrypt-tools.sh"
dec_mock="$(MOCK_MODE=1 bash "$ROOT_DIR/host-hp/scripts/decrypt-tools.sh" status 2>/dev/null || MOCK_MODE=1 bash "$ROOT_DIR/host-hp/scripts/decrypt-tools.sh" self-test)"
[[ "$dec_mock" == *"decrypt-tools: mock mode"* ]]
DECRYPT_WORK_DIR="$(mktemp -d)" bash "$ROOT_DIR/host-hp/scripts/decrypt-tools.sh" self-test >/dev/null

bash -n "$ROOT_DIR/host-hp/scripts/build-bootable-iso.sh"
iso_dry="$(DRY_RUN=1 bash "$ROOT_DIR/host-hp/scripts/build-bootable-iso.sh")"
[[ "$iso_dry" == *"build-bootable-iso: dry-run ->"* ]]
grep -q 'build-bootable-iso.sh' "$ROOT_DIR/Makefile"
grep -q 'make iso' "$ROOT_DIR/.github/workflows/release.yml"
grep -q 'make iso' "$ROOT_DIR/.github/workflows/ci.yml"
