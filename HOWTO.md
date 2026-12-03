# Installations- und Betriebs-HOWTO (`synology-jellyfin-sister-laptop`)

## 1. Hardware- und OS-Vorbereitung (`HP Pavilion 17-g111nz` / `P5N65EA#UUZ`)

1. Lüfter reinigen und gealterten Li-Ion-Akku ausbauen (24/7-Dauerbetrieb).
2. Für initiale Tests stehen sowohl das Intel-WLAN (`iwlwifi` / `firmware-iwlwifi`) als auch der onboard-100-Mbps-Anschluss bereit; für den Dauerbetrieb wird ein USB-3.0-Gigabit-Ethernet-Adapter mit **Realtek RTL8153** empfohlen.
3. Debian 12 (Bookworm) `amd64` Minimal **ohne Desktop-Umgebung** installieren.

## 2. Netzwerk-Modi umschalten (Wi-Fi & onboard 100 Mbps)

In `/etc/default/hp-net-tune` lassen sich beide Schnittstellen ohne Neuinstallation umschalten:

- `WIFI_MODE="test"` (Standard für initiale Tests): entsperrt WLAN (`rfkill unblock wifi`) und verbindet optional per `WIFI_SSID` / `WIFI_PSK`.
- `WIFI_MODE="on"` / `WIFI_MODE="off"`: hält WLAN aktiv oder sperrt es per `rfkill block wifi`.
- `ONBOARD_100M_MODE="auto"` | `"100m"` | `"down"`: belässt den onboard-100-Mbps-Port automatisch/aktiv, erzwingt `100Mb/s full duplex` per `ethtool` oder schaltet ihn nach dem Wechsel auf USB-3.0-GbE ab (`down`).

Nach Änderungen an `/etc/default/hp-net-tune` anwenden mit:

```bash
sudo systemctl restart hp-net-tune.service
```

## 3. Host-Setup & Docker-Compose-Stacks starten

```bash
sudo LAN_SUBNET="192.168.1.0/24" MEDIA_SHARE_SPEC="<STORAGE-HOST>:/srv/data" ADMIN_USER="$(whoami)" \
  bash host-hp/scripts/setup-host.sh
```

Anschließend:
1. `/opt/stacks/infra/.env` aus `.env.example` anlegen und `PIHOLE_PASSWORD` setzen.
2. `/opt/stacks/media/.env` aus `.env.example` anlegen und WireGuard-Zugangsdaten (`VPN_SERVICE_PROVIDER`, `WIREGUARD_PRIVATE_KEY`, `WIREGUARD_ADDRESSES`) eintragen.
3. Stacks starten:
   ```bash
   docker compose -f /opt/stacks/infra/compose.yaml up -d
   docker compose -f /opt/stacks/media/compose.yaml up -d
   ```
4. Am NAS angeschlossenen **Samsung ML-1610** in CUPS (`https://<SERVER-IP>:631`) als Netzwerkdrucker (`AppSocket/HP JetDirect` → `socket://<NAS-IP>:9100`) mit dem Treiber `printer-driver-splix` (**Samsung ML-1610**) einrichten und freigeben (`cups-browsed` bleibt deaktiviert).
