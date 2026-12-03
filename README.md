# `synology-jellyfin-sister-laptop`

Setup- und Konfigurations-Repository für den **Bare-Metal-Debian-12-Server** auf dem **HP Pavilion 17-g111nz (`P5N65EA#UUZ`)** (Intel Pentium 3825U, 4 GB DDR3L-1600 + 1 GB LZ4-`zram0`, Broadwell Gen8 iGPU, USB-3.0-GbE RTL8153) inklusive getrennter Docker-Compose-v2-Stacks (`infra` und `media`) sowie nativem CUPS/Avahi.

Abgeleitet aus der verifizierten Hardware-Baseline, dem `zram0`-Setup, der GRUB-Hardware-Blacklist sowie der Test-/CI-Struktur von `five-second-browser-main`.

## Laptop-Stack & Rollen (`HP Pavilion 17-g111nz`)

| Komponente | Betriebsart / Netzwerk | RAM-Budget / Limit | Aufgabe & Konfiguration |
| :--- | :--- | :--- | :--- |
| **Basis-OS + `zram0`** | Bare-Metal Debian 12 (ohne GUI) + 1024 MB 4-Stream-LZ4 `zram0` | ~250 MB Basis-OS | `zram-setup.sh` (`vm.swappiness=100`, `vm.page-cluster=0`), GRUB-Blacklist, Lid-Switch ignoriert, RTL8153-USB-Autosuspend aus & EEE aus |
| **Docker-Stack `infra`** | Bridge (`53/tcp+udp`, `8080:80`) / Host (`homeassistant`) | Pi-hole `256M`, Home Assistant `768M` | Pi-hole v6 (`FTLCONF_webserver_api_password`, `FTLCONF_dns_listeningMode: all`) & Home Assistant (`network_mode: host`) |
| **Host nativ** | Debian-Host (`:631`, `:5353`, ohne `cups-browsed`) | ~40–60 MB | CUPS + Avahi (AirPrint/Mopria) mit `printer-driver-splix` (Samsung ML-1610) |
| **Docker-Stack `media`** | Bridge + Gluetun-WireGuard-Namespace | Jellyfin `1024M`, Gluetun `256M`, qBittorrent `512M`, Arr je `256M` | Jellyfin (`/dev/dri` QuickSync H.264), Gluetun (`VPN_TYPE=wireguard`, kein AES-NI auf 3825U), qBittorrent (`:8081` über `service:gluetun`), Prowlarr/Sonarr/Radarr/Bazarr, gemeinsames `/data`-Mount |

## Ableitung aus `five-second-browser-main`

- `src/config/zram-setup.sh` → `host-hp/scripts/zram-setup.sh` + `hp-zram.service` (1024 MB, LZ4, 4 Streams).
- `src/config/grub-5s.cfg` → `host-hp/etc/default/grub.d/99-hp-server.cfg` + `host-hp/etc/modprobe.d/hp-server-blacklist.conf` (Hardware-Blacklists übernommen; Kiosk-`init` und `mitigations=off` entfernt; WLAN-Treiber geblacklistet).
- Verifizierte BIOS/Hardware-Daten (`Board 8094`, `BIOS F.77`, `Intel AC 3165`, `Broadwell Gen8`) → WireGuard statt OpenVPN (kein AES-NI), kein AVX, Intel-VA-API-Treiber (`iHD` + `i965`).
- `Makefile`, `.github/workflows/ci.yml`, `tests/run_all.sh` → automatisierte Lint-, Compose- und Host-Config-Tests.

## Schnellstart

```bash
make test
sudo LAN_SUBNET="192.168.1.0/24" MEDIA_SHARE_SPEC="<STORAGE-HOST>:/srv/data" ADMIN_USER="$(whoami)"   bash host-hp/scripts/setup-host.sh
```

Weitere Schritte stehen in [`HOWTO.md`](HOWTO.md).
