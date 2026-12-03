#!/usr/bin/env bash
# Manages Wi-Fi, onboard 10/100 Mbps NIC mode, RTL8153 USB 3.0 GbE tuning, and
# load-aware CPU scaling ('powersave' when idle with no torrent/streaming, 'performance' under load).
set -euo pipefail

MOCK_MODE="${MOCK_MODE:-0}"
DYNAMIC_LOAD_SCALE="${DYNAMIC_LOAD_SCALE:-1}"
IDLE_GOVERNOR="${IDLE_GOVERNOR:-powersave}"
ACTIVE_GOVERNOR="${ACTIVE_GOVERNOR:-performance}"
LOAD_HIGH_THRESHOLD="${LOAD_HIGH_THRESHOLD:-0.80}"

if [[ -f /etc/default/hp-net-tune ]]; then
  # shellcheck disable=SC1091
  source /etc/default/hp-net-tune
elif [[ -f "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune" ]]; then
  # shellcheck disable=SC1091
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/etc/default/hp-net-tune"
fi

WIFI_MODE="${WIFI_MODE:-test}"
WIFI_IFACE="${WIFI_IFACE:-wlan0}"
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PSK="${WIFI_PSK:-}"
ONBOARD_100M_MODE="${ONBOARD_100M_MODE:-auto}"
NIC_MTU="${NIC_MTU:-1500}"
NIC_RX_USECS="${NIC_RX_USECS:-32}"
NIC_TX_USECS="${NIC_TX_USECS:-32}"

set_governor() {
  local target_gov="$1"
  [[ -n "$target_gov" ]] || return 0
  for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    if [[ -w "$gov" ]]; then echo "$target_gov" > "$gov" 2>/dev/null || true; fi
  done
}

is_workload_active() {
  if [[ "$DYNAMIC_LOAD_SCALE" != "1" ]]; then
    return 0
  fi

  # Check 1-minute load average against LOAD_HIGH_THRESHOLD
  if [[ -r /proc/loadavg ]]; then
    local load1
    load1="$(awk '{print $1}' /proc/loadavg)"
    if awk -v l="$load1" -v t="$LOAD_HIGH_THRESHOLD" 'BEGIN { exit !(l + 0.0 >= t + 0.0) }'; then
      return 0
    fi
  fi

  # Check active media/torrent/transcode processes
  if pgrep -f "(qbittorrent|jellyfin|ffmpeg)" >/dev/null 2>&1; then
    return 0
  fi

  return 1
}

if [[ "$MOCK_MODE" == "1" ]]; then
  echo "hp-net-tune: mock mode DYNAMIC_LOAD_SCALE=${DYNAMIC_LOAD_SCALE} IDLE_GOVERNOR=${IDLE_GOVERNOR} ACTIVE_GOVERNOR=${ACTIVE_GOVERNOR} WIFI_MODE=${WIFI_MODE} ONBOARD_100M_MODE=${ONBOARD_100M_MODE} ethtool -K <r8152> tso on gso on gro on rx on tx on"
  exit 0
fi

# 0. Apply load-aware CPU scaling ('powersave' at idle, 'performance' under torrent/streaming/load)
if is_workload_active; then
  set_governor "$ACTIVE_GOVERNOR"
else
  set_governor "$IDLE_GOVERNOR"
fi

# 1. Manage Wi-Fi & Bluetooth radio state
if command -v rfkill >/dev/null 2>&1; then
  rfkill block bluetooth 2>/dev/null || true
  case "$WIFI_MODE" in
    test|on)
      rfkill unblock wifi 2>/dev/null || true
      ;;
    off)
      rfkill block wifi 2>/dev/null || true
      ;;
    *)
      echo "hp-net-tune: unknown WIFI_MODE='${WIFI_MODE}', defaulting to unblock for safety" >&2
      rfkill unblock wifi 2>/dev/null || true
      ;;
  esac
fi

if [[ "$WIFI_MODE" == "test" || "$WIFI_MODE" == "on" ]] && [[ -d "/sys/class/net/${WIFI_IFACE}" ]]; then
  ip link set dev "$WIFI_IFACE" up 2>/dev/null || true
  if [[ -n "$WIFI_SSID" && -n "$WIFI_PSK" ]] && command -v wpa_supplicant >/dev/null 2>&1; then
    if ! pgrep -f "wpa_supplicant.*-i[[:space:]]*${WIFI_IFACE}" >/dev/null 2>&1; then
      CONF_FILE="/run/wpa_supplicant-${WIFI_IFACE}.conf"
      wpa_passphrase "$WIFI_SSID" "$WIFI_PSK" > "$CONF_FILE" 2>/dev/null || true
      if [[ -s "$CONF_FILE" ]]; then
        chmod 0600 "$CONF_FILE"
        wpa_supplicant -B -i "$WIFI_IFACE" -c "$CONF_FILE" >/dev/null 2>&1 || true
      fi
    fi
    if command -v dhclient >/dev/null 2>&1; then
      dhclient -nw "$WIFI_IFACE" >/dev/null 2>&1 || true
    elif command -v dhcpcd >/dev/null 2>&1; then
      dhcpcd -b "$WIFI_IFACE" >/dev/null 2>&1 || true
    fi
  fi
elif [[ "$WIFI_MODE" == "off" ]] && [[ -d "/sys/class/net/${WIFI_IFACE}" ]]; then
  ip link set dev "$WIFI_IFACE" down 2>/dev/null || true
fi

# 2. Tune RTL8153 USB 3.0 GbE for streaming/torrent throughput & manage onboard NIC
for netpath in /sys/class/net/*; do
  [[ -e "$netpath" ]] || continue
  iface="$(basename "$netpath")"
  [[ "$iface" == "lo" || "$iface" == wl* ]] && continue
  driver_link="${netpath}/device/driver"
  [[ -L "$driver_link" ]] || continue
  drv="$(basename "$(readlink -f "$driver_link")")"

  if [[ "$drv" == "r8152" ]]; then
    if command -v ethtool >/dev/null 2>&1; then
      ethtool --set-eee "$iface" eee off 2>/dev/null || true
      ethtool -K "$iface" tso on gso on gro on rx on tx on 2>/dev/null || true
      ethtool -C "$iface" rx-usecs "$NIC_RX_USECS" tx-usecs "$NIC_TX_USECS" 2>/dev/null || true
      ip link set dev "$iface" mtu "$NIC_MTU" 2>/dev/null || true
      echo "hp-net-tune: tuned RTL8153 ${iface} (EEE off, TSO/GSO/GRO/RX/TX on, IRQ ${NIC_RX_USECS}/${NIC_TX_USECS}us, MTU ${NIC_MTU})"
    fi
  else
    case "$ONBOARD_100M_MODE" in
      100m)
        ip link set dev "$iface" up 2>/dev/null || true
        if command -v ethtool >/dev/null 2>&1; then
          ethtool -s "$iface" speed 100 duplex full autoneg off 2>/dev/null || true
          echo "hp-net-tune: set onboard NIC ${iface} (${drv}) to 100Mb/s full duplex"
        fi
        ;;
      down)
        ip link set dev "$iface" down 2>/dev/null || true
        echo "hp-net-tune: brought onboard NIC ${iface} (${drv}) down"
        ;;
      auto|*)
        ip link set dev "$iface" up 2>/dev/null || true
        echo "hp-net-tune: onboard NIC ${iface} (${drv}) in auto mode"
        ;;
    esac
  fi
done
