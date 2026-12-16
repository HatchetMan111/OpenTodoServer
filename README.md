# ✅ OpenTodoServer

One-Click-Installer für [OpenTodo](https://github.com/OpenTodoApp/OpenTodo) (`OpenTodoApp/OpenTodo`, AGPL-3.0): einen selbstgehosteten, local-first Aufgabenmanager mit Web-App, iOS-/Android-Apps, Desktop-Apps (Windows/Mac) und optionaler KI-/MCP-Unterstützung – als unprivilegierter LXC-Container auf Proxmox VE.

Repo: `HatchetMan111/OpenTodoServer` · Installer v1.0.0 · Upstream-Binary `opentodo-linux-amd64` / `opentodo-linux-arm64`

Kein OpenTodo-Cloud-Konto, kein Docker: Der Installer lädt das offizielle, statische Go-Binary aus den GitHub-Releases, prüft es gegen die mitgelieferte `SHA256SUMS` und richtet es als systemd-Service nach Upstream-Doku ein. Die Web-App ist im Binary eingebettet; SQLite-Datenbank, Uploads und Backups liegen unter `/var/lib/opentodo`.

## Installation

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)" --id 215 --memory 1024 --https
```

Der Installer fragt interaktiv nach ID, CPU, RAM, Disk, Unprivileged, optionaler statischer IP und Root-Passwort (Defaults in eckigen Klammern). Komplett ohne Rückfragen:

```bash
CTID=215 CPU=1 RAM=512 DISK=4 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)" --non-interactive
```

## Was das Script tut

1. Prüft `pveam`-Templates (Debian 13, Fallback Debian 12) **passend zur Host-Architektur** (`amd64`/`arm64`) und lädt es in `local`.
2. Wählt den Storage automatisch (Thin-Pool `lvmthin`/`zfs`/`btrfs` vor `dir`/`lvm`) oder nutzt `--storage`.
3. Ermittelt das aktuelle Upstream-Release (`OpenTodoApp/OpenTodo`, Fallback `v1.22.1`) – oder nutzt `--version`.
4. Erstellt unprivilegierten LXC (`--unprivileged 1`, `nesting=1,keyctl=1`, `onboot=1`, `start=1`).
5. Installiert im CT `ca-certificates` und `curl`, legt Systemuser `opentodo` und `/var/lib/opentodo` (0700) an.
6. Lädt `opentodo-linux-<arch>` + `SHA256SUMS` aus dem Release, **verifiziert SHA256**, installiert `/usr/local/bin/opentodo`.
7. Schreibt `/etc/opentodo/opentodo.env` (0600, `opentodo:opentodo`) mit `OPENTODO_DATA_DIR`, `OPENTODO_ADDR`, Setup-Token und ggf. `OPENTODO_BASE_URL`.
8. Schreibt die systemd-Unit `opentodo.service` (gehärtet: `NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `ReadWritePaths=/var/lib/opentodo`, `Restart=on-failure`).
9. Optional mit `--https`: installiert nginx, erzeugt ein selbstsigniertes Zertifikat (SAN = CT-IP + Hostname + Domain aus `--url`) und proxyt Port 443 auf `127.0.0.1:8080` (HTTP/2, `proxy_buffering off` für SSE, 50 MB Upload-Limit).
10. Startet den Service, prüft `systemctl is-active` und `/healthz` vom Proxmox-Host (bei HTTPS mit `-k`), zeigt URL, Setup-Token, Root-Passwort und Update-Kommando an.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (empfohlen, bis ~10 Nutzer) | 1 | 512 MB | 4 GB |
| Mehrere Nutzer / viele Uploads | 1–2 | 1024 MB | 8–16 GB |
| Sehr große Anhänge/Backups | 2 | 2048 MB | 16 GB+ |

Upstream nennt ~20 MB RAM im Idle; ein Raspberry Pi 3 (1 vCPU / 512 MB) reicht. Defaults des Installers: **1 vCPU, 512 MB RAM, 512 MB Swap, 4 GB Disk**.

## Optionen

```
--id ID            Container-ID (Default: pvesh nextid / nächste freie)
--hostname NAME    Container-Hostname (Default: opentodo)
--storage NAME     Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
--rootfs GB        Disk-Größe (Default: 4)
--cores N          vCPUs (Default: 1)
--memory MB        RAM in MB (Default: 512)
--swap MB          Swap in MB (Default: 512)
--bridge BR        Netzwerk-Bridge (Default: vmbr0)
--ip CIDR          Statische IP, z. B. 192.168.1.50/24 (+ --gateway)
--gateway GW       Gateway für statische IP
--password PW      Root-Passwort des CTs (Default: automatisch generiert)
--sshkey PFAD|URL  Public-Key-Datei oder URL für SSH-Login als root
--privileged       Privileged Container (nicht empfohlen)

--port PORT        Web-Port im Container (Default: 8080)
--version TAG      Upstream-Release pinnen, z. B. v1.21.1
--https            nginx + selbstsigniertes Zertifikat (Port 443)
--http             nginx-TLS wieder deaktivieren (bei --update)
--url URL          OPENTODO_BASE_URL setzen, z. B. https://todo.example.com
--setup-token TOK  Eigener Setup-Token (>= 16 Zeichen)
--no-setup-token   Kein Setup-Token (erster Besucher wird Owner)

--update | --uninstall | --status | --debug | --non-interactive | --help
```

Umgebungsvariablen für `--non-interactive`: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE CT_PASSWORD SSHKEY PORT VERSION BASE_URL SETUP_TOKEN HTTPS`.

## Erster Start

1. **URL öffnen:** `http://<CT-IP>:8080` (bzw. `https://<CT-IP>` mit `--https`).
2. **Owner-Konto anlegen:** Der Installer generiert einen **Setup-Token** (32 Hex-Zeichen) und zeigt ihn am Ende an. Beim Anlegen des ersten Kontos wird er abgefragt. Ohne Setup-Token (`--no-setup-token`) wird der erste Besucher Owner.
3. Registrierung ist danach geschlossen (`OPENTODO_ALLOW_SIGNUP=false`); weitere Nutzer lädst du in den Einstellungen per Einladung ein.
4. Apps (iOS App Store, Android Google Play, Windows/Mac, Browser) verbindest du mit der Server-URL.

## HTTPS & Reverse Proxy

OpenTodo empfiehlt HTTPS für Passkeys, Push und sichere Cookies.

- **`--https` (LAN, schnell):** nginx terminiert TLS auf Port 443 mit einem **selbstsignierten Zertifikat**. Im Browser muss die Zertifikatswarnung bestätigt werden; mobile Apps/Push brauchen ggf. ein vertrauenswürdiges Zertifikat. `OPENTODO_BASE_URL` wird automatisch auf `https://<CT-IP>` gesetzt (oder auf `--url`). `OPENTODO_ADDR` bindet nur noch auf `127.0.0.1:8080`.
- **Eigener Reverse Proxy / echte Domain:** Port 8080 im LAN lassen und `--url https://todo.example.com` setzen (`OPENTODO_BASE_URL`). Voraussetzungen laut Upstream:
  - **Eigene Subdomain oder eigener Port – kein Unterpfad** (`https://example.com/todo/` schlägt fehl).
  - Proxy muss `X-Forwarded-For` anhängen, `Host` durchreichen (`$http_host`), `X-Forwarded-Proto` setzen.
  - Live-Updates nutzen SSE (`/api/v1/sync/events`): `proxy_buffering off`, `proxy_http_version 1.1`, Read-Timeout > 25 s.
  - Kein HTML/JS-Umbau (Cloudflare Rocket Loader/Minify, nginx `sub_filter` etc.) – die App prüft ihre Dateien gegen eine signierte Liste.
- `--http` bei `--update` entfernt die nginx-Site wieder und stellt `OPENTODO_ADDR=0.0.0.0:<port>` her.

Beispiel-Caddy auf einem anderen Host:

```
todo.example.com {
    reverse_proxy <CT-IP>:8080
}
```

## Update, Status, Deinstall

```bash
# Update (lädt neuestes Release, SHA256-geprüft, ersetzt Binary, restart, Healthcheck)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)" --update

# Status (Container, IP, Service, Version, URL)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)" --status

# Deinstall (pct stop + pct destroy --purge – löscht auch /var/lib/opentodo!)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)" --uninstall
```

Ohne `--id` findet `--update`/`--status`/`--uninstall` den Container über den Hostnamen `opentodo`. Bei mehreren Containern mit diesem Namen `--id` angeben.

- `--update` behält Konfiguration, Setup-Token und Daten. Es ändert nur das Binary (plus Unit/nginx, falls `--https`/`--http`/`--url`/`--setup-token` mitgegeben werden). **Port-Wechsel wird von `--update` nicht unterstützt** (bestehende Installation behält ihren Port).
- Geplante Backups richtest du in OpenTodo unter **Settings → Server → Backups** ein (lokal `/data/backups`, S3 oder WebDAV mit Retention/Verschlüsselung). Manuell: `pct stop <ID>` und `/var/lib/opentodo` kopieren.
- Passwort-Reset des Owners vom Host: `pct exec <ID> -- /usr/local/bin/opentodo reset-owner-password`.
- Logs: `pct exec <ID> -- journalctl -u opentodo -f` (Setup-Code steht ggf. im Log).

## Konfiguration im Container

`/etc/opentodo/opentodo.env` (0600) wird vom Installer verwaltet und enthält die wichtigsten Variablen. Weitere Upstream-Optionen kannst du ergänzen und mit `systemctl restart opentodo` aktivieren (Referenz: `https://open-todo.app/docs/self-hosting/configuration/` bzw. `.env.example` im Upstream-Repo), z. B.:

- `OPENTODO_PUSH=off` – ausgehende Push-Benachrichtigungen deaktivieren
- `OPENTODO_ALLOW_SIGNUP=true` – Registrierung öffnen (selten empfohlen)
- `OPENTODO_MCP=true` / `OPENTODO_MCP_WRITES=true` – MCP-Endpunkt für KI-Assistenten
- `OPENTODO_TRUSTED_PROXIES=cloudflare` – hinter Cloudflare Orange Cloud
- `OPENTODO_TRASH_RETENTION_DAYS=30`, `OPENTODO_ATTACHMENTS_MAX_FILE_MB=25`, `OPENTODO_ATTACHMENTS_QUOTA_MB=1024`
- E-Mail/IMAP, OIDC-SSO, SMTP, Kalender-Sync (siehe Upstream-Doku)

## Bekannte Stolpersteine

- **Kein Unterpfad:** OpenTodo braucht eine eigene Origin (Subdomain/Port); `https://example.com/todo/` funktioniert nicht.
- **BASE_URL passt nicht zur aufgerufenen Adresse:** Requests werden mit `cross-site request rejected` abgelehnt. `--url` muss exakt die Adresse sein, die Nutzer im Browser öffnen (inkl. Schema, ohne Slash am Ende, mit Port falls nicht 443/80).
- **Selbstsigniertes Zertifikat (`--https`):** Browser warnen; Passkeys/Web-Push funktionieren erst mit vertrauenswürdigem Zertifikat (echte Domain + Let's Encrypt/Reverse Proxy).
- **Erster Besucher = Owner:** Ohne Setup-Token kann jeder, der den Server erreicht, das erste Konto anlegen. Default ist ein generierter Token – gut aufbewahren (steht auch in `/etc/opentodo/opentodo.env`).
- **Statische IP:** Der Installer setzt `--nameserver` aus `/etc/resolv.conf` des Proxmox-Hosts (Fallback `1.1.1.1`), damit Downloads im CT klappen.
- **DNS im CT:** Der Installer wartet auf `getent hosts github.com`, bevor er lädt; bei Fehlern bricht er mit Hinweis auf `/etc/resolv.conf` ab.
- **Architektur:** Das Release-Binary gibt es für `amd64` und `arm64`; der Installer wählt Template und Asset passend zur Host-Architektur.
- **Kein Docker:** Der Container braucht kein `nesting` für Docker; `nesting=1,keyctl=1` ist trotzdem gesetzt (schadet nicht, erleichtert spätere Spielereien).
- **Update-Restart:** Systemd startet den Dienst nach einem Web-Restore automatisch neu (`Restart=on-failure`, Exit 75), wie von Upstream vorgesehen.
- **Unprivileged LXC:** Standard und empfohlen. `--privileged` nur, wenn du wirklich weißt, warum.
- **Firewall:** Port 8080 (bzw. 443) nur im LAN erreichbar lassen; keine pauschale Freigabe ins Internet ohne HTTPS/Reverse Proxy.

## Tests

- `bash -n install/opentodo.sh` und `shellcheck -S warning install/opentodo.sh`: clean.
- Mock-Harness (`bash harness/run.sh`): **263/263 Assertions grün** (Defaults, Flags, HTTPS/nginx/Zertifikat-SAN, Token-Optionen, Fallback-Version, ARM64, SHA256-Mismatch, Download-Fehler, SSH-Key, interaktive Eingaben, Status, Update inkl. HTTPS-Toggle/Custom-Port/Fehlerfälle, Uninstall, Fehlerketten).
- Echtes Upstream-Binary `v1.22.1` lokal geladen, SHA256 geprüft, mit denselben Env-Variablen gestartet: `/healthz` → HTTP 200, Web-App → HTTP 200, `opentodo version` → `opentodo v1.22.1`.
- **Offen:** echter Lauf auf einem Proxmox-Host inkl. Reboot-Test (`pct reboot`, `onboot=1`, Service/Healthcheck danach).

## Sicherheitshinweis

Vor der Installation auf einem produktiven Proxmox-Host ein Backup/Snapshot der bestehenden CTs/VMs bzw. der PVE-Konfiguration anlegen. Der Installer legt einen neuen Container an und löscht nur bei `--uninstall` (mit Bestätigung bzw. `--non-interactive`) den Container `opentodo`. Der Container enthält anschließend alle OpenTodo-Daten (SQLite, Uploads, Backups) – für Backups des Proxmox-Hosts mitdenken.

## Lizenz

Installer: MIT (siehe `LICENSE`). OpenTodo selbst: AGPL-3.0-only – siehe [Upstream-Repo](https://github.com/OpenTodoApp/OpenTodo).
