#!/usr/bin/env bash
# Idempotent Debian 12 (Bookworm) Bare-Metal Server bootstrap for HP Pavilion 17-g111nz
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "ERROR: Please run as root (sudo)." >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LAN_SUBNET="${LAN_SUBNET:-192.168.1.0/24}"
MEDIA_SHARE_SPEC="${MEDIA_SHARE_SPEC:-}"
ADMIN_USER="${ADMIN_USER:-${SUDO_USER:-root}}"

echo "[1/7] Installing base packages, native CUPS/Avahi (no cups-browsed), VA-API & tools..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg ethtool rfkill rsync nfs-common nftables \
  cups avahi-daemon printer-driver-splix \
  firmware-iwlwifi wpasupplicant \
  vainfo intel-media-va-driver i965-va-driver \
  libdvdread8 gddrescue \
  openssl gnupg age cryptsetup

apt-get purge -y cups-browsed 2>/dev/null || true

if [[ "$ADMIN_USER" != "root" ]] && id "$ADMIN_USER" >/dev/null 2>&1; then
  usermod -aG lpadmin "$ADMIN_USER"
fi

echo "[2/7] Installing Docker Engine & Compose v2 plugin (if missing)..."
if ! command -v docker >/dev/null 2>&1; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi

echo "[3/7] Deploying HP Pavilion 17-g111nz hardware & 24/7 hardening configs..."
install -m 0644 "$REPO_ROOT/host-hp/etc/default/grub.d/99-hp-server.cfg" /etc/default/grub.d/99-hp-server.cfg
install -m 0644 "$REPO_ROOT/host-hp/etc/modprobe.d/hp-server-blacklist.conf" /etc/modprobe.d/hp-server-blacklist.conf
install -d /etc/systemd/logind.conf.d
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/logind.conf.d/99-ignore-lid.conf" /etc/systemd/logind.conf.d/99-ignore-lid.conf
install -m 0644 "$REPO_ROOT/host-hp/etc/udev/rules.d/50-usb-realtek-net.rules" /etc/udev/rules.d/50-usb-realtek-net.rules
install -d /etc/sysctl.d /etc/systemd/journald.conf.d
install -m 0644 "$REPO_ROOT/host-hp/etc/sysctl.d/99-hp-server-perf.conf" /etc/sysctl.d/99-hp-server-perf.conf
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/journald.conf.d/99-ram-cap.conf" /etc/systemd/journald.conf.d/99-ram-cap.conf
sysctl --system >/dev/null 2>&1 || true
systemctl restart systemd-journald 2>/dev/null || true
update-grub || true
udevadm control --reload-rules || true

echo "[4/7] Installing zram0, RTL8153 tuning, Docker mount drop-in & backup services..."
install -m 0755 "$REPO_ROOT/host-hp/scripts/zram-setup.sh" /usr/local/sbin/zram-setup.sh
install -m 0644 -n "$REPO_ROOT/host-hp/etc/default/hp-net-tune" /etc/default/hp-net-tune
install -m 0755 "$REPO_ROOT/host-hp/scripts/hp-net-tune.sh" /usr/local/sbin/hp-net-tune.sh
install -m 0755 "$REPO_ROOT/host-hp/scripts/backup-configs.sh" /usr/local/sbin/backup-configs.sh
install -m 0755 "$REPO_ROOT/host-hp/scripts/disc-rip-stream.sh" /usr/local/sbin/disc-rip-stream.sh
install -m 0755 "$REPO_ROOT/host-hp/scripts/decrypt-tools.sh" /usr/local/sbin/decrypt-tools.sh
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-zram.service" /etc/systemd/system/
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-net-tune.service" /etc/systemd/system/
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-config-backup.service" /etc/systemd/system/
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-config-backup.timer" /etc/systemd/system/
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-cpu-scale.service" /etc/systemd/system/
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/hp-cpu-scale.timer" /etc/systemd/system/
install -d /etc/systemd/system/docker.service.d
install -m 0644 "$REPO_ROOT/host-hp/etc/systemd/system/docker.service.d/10-wait-nfs-data.conf" /etc/systemd/system/docker.service.d/
systemctl daemon-reload
systemctl enable --now hp-zram.service hp-net-tune.service hp-config-backup.timer hp-cpu-scale.timer cups avahi-daemon

echo "[5/7] Configuring required NFSv3 /data mount & offloaded directories..."
mkdir -p /data
if [[ -n "$MEDIA_SHARE_SPEC" ]] && ! grep -qE '^[^#].*[[:space:]]/data[[:space:]]+nfs' /etc/fstab; then
  echo "${MEDIA_SHARE_SPEC} /data nfs vers=3,rsize=65536,wsize=65536,noatime,_netdev 0 0" >> /etc/fstab
elif [[ -z "$MEDIA_SHARE_SPEC" ]]; then
  echo "WARNING: MEDIA_SHARE_SPEC not set; set MEDIA_SHARE_SPEC=<NAS-IP>:/srv/data so /data mounts from NAS at boot."
fi
HOST_TAG="$(hostname -s 2>/dev/null || echo hp-laptop)"
if mountpoint -q /data; then
  mkdir -p /data/torrents /data/media "/data/backups/hosts/${HOST_TAG}" \
    /data/state/infra/pihole/etc-pihole /data/state/infra/homeassistant/config \
    /data/state/media/gluetun /data/state/media/prowlarr \
    /data/state/media/sonarr /data/state/media/radarr /data/state/media/bazarr /data/media/discs
fi

echo "[6/7] Deploying Docker Compose v2 stacks to /opt/stacks/{infra,media}..."
mkdir -p /opt/stacks/infra /opt/stacks/media
cp -n "$REPO_ROOT/stacks/infra/compose.yaml" /opt/stacks/infra/compose.yaml
cp -n "$REPO_ROOT/stacks/infra/.env.example" /opt/stacks/infra/.env.example
cp -n "$REPO_ROOT/stacks/media/compose.yaml" /opt/stacks/media/compose.yaml
cp -n "$REPO_ROOT/stacks/media/.env.example" /opt/stacks/media/.env.example

echo "[7/7] Preparing host nftables rules (LAN=${LAN_SUBNET})..."
sed "s|192.168.1.0/24|${LAN_SUBNET}|g" "$REPO_ROOT/host-hp/etc/nftables.conf" > /etc/nftables.hp-host.conf
nft -c -f /etc/nftables.hp-host.conf
echo "NOTE: Verify SSH access and check port 53 (ss -tulpn | grep :53) before enabling /etc/nftables.hp-host.conf."
echo "[DONE] Host bootstrap complete."
