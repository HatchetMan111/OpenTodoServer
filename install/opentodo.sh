#!/usr/bin/env bash
# =============================================================================
#  OpenTodo – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/OpenTodoServer
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13/12) und installiert
#  darin OpenTodo (https://github.com/OpenTodoApp/OpenTodo, AGPL-3.0): einen
#  selbstgehosteten, local-first Aufgabenmanager mit Web-App, mobilen Apps
#  (iOS/Android), Desktop-Apps und optionaler KI-/MCP-Unterstützung. Kein
#  OpenTodo-Cloud-Konto nötig – der eigene Server ist die Quelle der Wahrheit.
#
#  Architektur im Container: offizielles, statisches Go-Binary aus den
#  GitHub-Releases (SHA256 gegen SHA256SUMS geprüft) + systemd-Unit nach
#  Upstream-Doku. KEIN Docker, kein Build im CT. Die eingebettete Web-App
#  lauscht auf Port 8080; SQLite-Datenbank, Uploads und Backups liegen unter
#  /var/lib/opentodo. Optional nginx mit selbstsigniertem TLS (-–https).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 215 --memory 1024 --https
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="OpenTodo"
UPSTREAM_OWNER="OpenTodoApp"
UPSTREAM_REPO="OpenTodo"
REPO_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}"
VERSION_FALLBACK="v1.22.1"   # Fallback, wenn die GitHub-Release-Abfrage scheitert

ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTodoServer/main/install/opentodo.sh)"'

# Container
CT_ID="${CTID:-}"             # leer = automatisch (nächste freie ID)
CT_HOSTNAME="opentodo"
CT_STORAGE="${STORAGE:-}"     # leer = automatisch (Thin-Pool bevorzugt)
CT_ROOTFS="${DISK:-4}"        # GB – Binary (~56 MB) + SQLite/Uploads/Backups
CT_CORES="${CPU:-1}"          # vCPU – Upstream: Pi 3 / 1 vCPU reicht
CT_MEMORY="${RAM:-512}"       # MB  – Upstream: ~20 MB idle, 512 MB reichen
CT_SWAP="${SWAP:-512}"        # MB
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-}"        # z. B. 192.168.1.50/24, leer = DHCP
CT_GATEWAY="${GATEWAY:-}"     # z. B. 192.168.1.1 (nur bei statischer IP)
CT_PASSWORD="${CT_PASSWORD:-}" # leer = automatisch generieren
CT_SSHKEY="${SSHKEY:-}"       # Pfad ODER URL zu einer Public-Key-Datei (optional)
CT_SSHKEY_FILE=""             # aufgelöste Key-Datei für pct create
UNPRIV="${UNPRIV:-1}"         # 1 = unprivileged (empfohlen)
UNPRIV_SET=false
CORES_SET=false
MEMORY_SET=false
DISK_SET=false
IP_SET=false
PASSWORD_SET=false

# App
APP_PORT="${PORT:-8080}"      # HTTP-Port im Container (bzw. hinter nginx)
PORT_SET=false
APP_VERSION="${VERSION:-}"    # optionaler Pin, z. B. v1.21.1
HTTPS="${HTTPS:-false}"       # true = nginx + selbstsigniertes Zertifikat
HTTPS_FLAG_SET=false
BASE_URL="${BASE_URL:-}"      # z. B. https://todo.example.com (Reverse Proxy)
BASE_URL_SET=false
SETUP_TOKEN="${SETUP_TOKEN:-}" # beim Anlegen des ersten Kontos abzufragen
SETUP_TOKEN_SET=false
NO_SETUP_TOKEN=false

# Aktionen
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
NON_INTERACTIVE=0

# Laufzeit-Zustand
TMP_DIR=""
CT_IP_ADDR=""
TEMPLATE_VOLID=""
RESOLVED_VERSION=""
EFFECTIVE_PORT=""
EFFECTIVE_HTTPS=false
SUMMARY_MODE=""
ERROR_REPORTED=0
CURRENT_STAGE="Initialisierung"

# ── Farben & Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CY=$'\033[1;36m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CY=""; CL=""
fi
info()  { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die() {
  local line="${BASH_LINENO[0]:-$LINENO}"
  err "$*"
  if [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error 1 "$line" "die: $*"
  fi
  exit 1
}
header(){ printf '\n%s━━━ %s ━━━%s\n' "$CY" "$*" "$CL"; }

# ── Aufräumen & vollständige Fehlerkette ────────────────────────────────────
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

on_exit() {
  local ec=$?
  if ((ec != 0)) && [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error "$ec" "${BASH_LINENO[0]:-$LINENO}" "(Exit ohne ERR-Trap)"
  fi
  cleanup
}
trap on_exit EXIT

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED=1
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1; then
      if pct status "$CT_ID" &>/dev/null; then
        printf '\n--- Container-Diagnose (%s) ---\n' "$CT_ID"
        pct status "$CT_ID" 2>&1 || true
        if pct status "$CT_ID" 2>/dev/null | grep -q running; then
          pct exec "$CT_ID" -- systemctl status opentodo --no-pager -l 2>&1 || true
          pct exec "$CT_ID" -- journalctl -u opentodo -n 30 --no-pager 2>&1 || true
        fi
      fi
    fi
    printf 'Komplette Ausgabe steht oben. Für den vollen Trace erneut mit --debug starten.\n'
  } >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  bash opentodo.sh [Optionen]

Aktion (ohne Angabe = Installation):
  --update           Vorhandene Installation aktualisieren (Binary + Service)
  --uninstall        Container samt OpenTodo-Daten löschen (pct destroy --purge)
  --status           Status der Installation anzeigen
  --debug            Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive  Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help         Diese Hilfe

Container:
  --id ID            Container-ID (Default: pvesh nextid / nächste freie)
  --hostname NAME    Container-Hostname (Default: ${CT_HOSTNAME})
  --storage NAME     Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB        Disk-Größe in GB (Default: ${CT_ROOTFS})
  --cores N          vCPUs (Default: ${CT_CORES})
  --memory MB        RAM in MB (Default: ${CT_MEMORY})
  --swap MB          Swap in MB (Default: ${CT_SWAP})
  --bridge BR        Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort des CTs (Default: automatisch generiert)
  --sshkey PFAD|URL  Public-Key-Datei oder URL – SSH-Login als root im CT
  --privileged       Privileged Container (nicht empfohlen)

OpenTodo:
  --port PORT        Web-Port im Container (Default: ${APP_PORT})
  --version TAG      Upstream-Release pinnen, z. B. v1.21.1 (Default: aktuelles Release)
  --https            nginx mit selbstsigniertem Zertifikat vor OpenTodo (Port 443)
  --http             nginx-TLS wieder deaktivieren (bei --update)
  --url URL          OPENTODO_BASE_URL setzen, z. B. https://todo.example.com
  --setup-token TOK  Eigener Setup-Token (>=16 Zeichen) für das erste Konto
  --no-setup-token   Kein Setup-Token (erster Besucher wird Owner)

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE CT_PASSWORD SSHKEY PORT VERSION BASE_URL
                    SETUP_TOKEN HTTPS
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
need_val() {
  if (($2 < 2)); then
    err "Option $1 braucht einen Wert."
    usage >&2
    exit 1
  fi
}

parse_args() {
  # ECHTES bash -c-Muster: Option hinter dem schließenden Anführungszeichen
  # landet als $0 beim Script – wieder einsortieren.
  if [[ "${0:-}" == --* ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then
      norm+=("${a%%=*}" "${a#*=}")
    else
      norm+=("$a")
    fi
  done
  set -- ${norm[@]+"${norm[@]}"}

  while (($#)); do
    case "$1" in
      --id|--ctid)       need_val "$1" "$#"; CT_ID="$2"; shift 2 ;;
      --hostname)        need_val "$1" "$#"; CT_HOSTNAME="$2"; shift 2 ;;
      --storage)         need_val "$1" "$#"; CT_STORAGE="$2"; shift 2 ;;
      --rootfs)          need_val "$1" "$#"; CT_ROOTFS="$2"; DISK_SET=true; shift 2 ;;
      --cores)           need_val "$1" "$#"; CT_CORES="$2"; CORES_SET=true; shift 2 ;;
      --memory)          need_val "$1" "$#"; CT_MEMORY="$2"; MEMORY_SET=true; shift 2 ;;
      --swap)            need_val "$1" "$#"; CT_SWAP="$2"; shift 2 ;;
      --bridge)          need_val "$1" "$#"; CT_BRIDGE="$2"; shift 2 ;;
      --ip)              need_val "$1" "$#"; CT_IP="$2"; IP_SET=true; shift 2 ;;
      --gateway)         need_val "$1" "$#"; CT_GATEWAY="$2"; shift 2 ;;
      --password)        need_val "$1" "$#"; CT_PASSWORD="$2"; PASSWORD_SET=true; shift 2 ;;
      --sshkey)          need_val "$1" "$#"; CT_SSHKEY="$2"; shift 2 ;;
      --port)            need_val "$1" "$#"; APP_PORT="$2"; PORT_SET=true; shift 2 ;;
      --version)         need_val "$1" "$#"; APP_VERSION="$2"; shift 2 ;;
      --url)             need_val "$1" "$#"; BASE_URL="$2"; BASE_URL_SET=true; shift 2 ;;
      --setup-token)     need_val "$1" "$#"; SETUP_TOKEN="$2"; SETUP_TOKEN_SET=true; shift 2 ;;
      --no-setup-token)  NO_SETUP_TOKEN=true; shift ;;
      --https)           HTTPS=true; HTTPS_FLAG_SET=true; shift ;;
      --http)            HTTPS=false; HTTPS_FLAG_SET=true; shift ;;
      --privileged)      UNPRIV=0; UNPRIV_SET=true; shift ;;
      --unprivileged)    UNPRIV=1; UNPRIV_SET=true; shift ;;
      --update)          UPDATE=true; shift ;;
      --uninstall)       UNINSTALL=true; shift ;;
      --status)          STATUS_CHECK=true; shift ;;
      --non-interactive) NON_INTERACTIVE=1; shift ;;
      --debug|-x)        set -x; shift ;;
      -h|--help)         usage; exit 0 ;;
      -*)                err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
      *)                 err "Unerwartetes Argument: $1"; usage >&2; exit 1 ;;
    esac
  done

  local actions=0
  [[ "$UPDATE" == true ]] && actions=$((actions + 1))
  [[ "$UNINSTALL" == true ]] && actions=$((actions + 1))
  [[ "$STATUS_CHECK" == true ]] && actions=$((actions + 1))
  if ((actions > 1)); then
    die "Bitte nur eine Aktion angeben (--update, --uninstall ODER --status)."
  fi
}

# ── Root & Hilfsfunktionen ──────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
}

ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " answer || true
  else
    read -r -p "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

validate_ipv4() {
  local ip=$1 o
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    ((10#$o <= 255)) || return 1
  done
  return 0
}

validate_cidr() {
  local cidr=$1
  [[ "$cidr" == */* ]] || return 1
  local ip=${cidr%/*} prefix=${cidr#*/}
  validate_ipv4 "$ip" || return 1
  [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
  ((10#$prefix <= 32)) || return 1
  return 0
}

validate_flag_values() {
  [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
    || die "--hostname '${CT_HOSTNAME}': nur Kleinbuchstaben, Ziffern und Bindestriche erlaubt."

  is_uint "$CT_CORES" && ((CT_CORES >= 1 && CT_CORES <= 64)) \
    || die "--cores muss eine Zahl zwischen 1 und 64 sein (ist '${CT_CORES}')."
  is_uint "$CT_MEMORY" && ((CT_MEMORY >= 128 && CT_MEMORY <= 65536)) \
    || die "--memory muss zwischen 128 und 65536 MB liegen (ist '${CT_MEMORY}')."
  is_uint "$CT_SWAP" && ((CT_SWAP <= 65536)) \
    || die "--swap muss zwischen 0 und 65536 MB liegen (ist '${CT_SWAP}')."
  is_uint "$CT_ROOTFS" && ((CT_ROOTFS >= 1 && CT_ROOTFS <= 1024)) \
    || die "--rootfs muss zwischen 1 und 1024 GB liegen (ist '${CT_ROOTFS}')."
  is_uint "$APP_PORT" && ((APP_PORT >= 1 && APP_PORT <= 65535)) \
    || die "--port muss zwischen 1 und 65535 liegen (ist '${APP_PORT}')."
  [[ "$UNPRIV" == "1" || "$UNPRIV" == "0" ]] || die "UNPRIV muss 0 oder 1 sein."
  [[ "$HTTPS" == "true" || "$HTTPS" == "false" ]] || die "HTTPS muss true oder false sein (ist '${HTTPS}')."

  if [[ -n "$CT_IP" ]]; then
    validate_cidr "$CT_IP" || die "--ip '${CT_IP}' ist keine gültige IPv4-CIDR (z. B. 192.168.1.50/24)."
    [[ -n "$CT_GATEWAY" ]] || die "--ip erfordert auch --gateway (z. B. 192.168.1.1)."
    validate_ipv4 "$CT_GATEWAY" || die "--gateway '${CT_GATEWAY}' ist keine gültige IPv4-Adresse."
  elif [[ -n "$CT_GATEWAY" ]]; then
    die "--gateway wurde ohne --ip angegeben."
  fi

  if [[ -n "$CT_PASSWORD" && "$CT_PASSWORD" == *$'\n'* ]]; then
    die "--password darf keinen Zeilenumbruch enthalten."
  fi

  if [[ -n "$APP_VERSION" ]]; then
    [[ "$APP_VERSION" == v* ]] || APP_VERSION="v${APP_VERSION}"
    if [[ ! "$APP_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.+][A-Za-z0-9.-]+)?$ ]]; then
      die "--version '${APP_VERSION}' ungültig (Beispiel: v1.22.1)."
    fi
  fi

  BASE_URL="${BASE_URL%/}"
  if [[ -n "$BASE_URL" ]]; then
    [[ "$BASE_URL" =~ ^https?://[^[:space:]]+$ ]] \
      || die "--url '${BASE_URL}' muss mit http:// oder https:// beginnen (ohne Leerzeichen)."
    if [[ "$HTTPS" == true && "$BASE_URL" == http://* ]]; then
      die "--https erwartet eine https-URL oder keine --url (ist '${BASE_URL}')."
    fi
  fi

  if [[ "$NO_SETUP_TOKEN" == true && "$SETUP_TOKEN_SET" == true ]]; then
    die "--setup-token und --no-setup-token schließen sich aus."
  fi
  if [[ -n "$SETUP_TOKEN" ]]; then
    ((${#SETUP_TOKEN} >= 16)) || die "--setup-token muss mindestens 16 Zeichen lang sein."
    [[ "$SETUP_TOKEN" =~ ^[^[:space:]]+$ ]] || die "--setup-token darf keine Leerzeichen enthalten."
  fi

  if [[ -n "$CT_STORAGE" && ! "$CT_STORAGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "--storage '${CT_STORAGE}' enthält ungültige Zeichen."
  fi
  if [[ ! "$CT_BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "--bridge '${CT_BRIDGE}' enthält ungültige Zeichen."
  fi
  return 0
}

# ── IDs & Container-Auflösung ───────────────────────────────────────────────
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { err "CTID muss numerisch sein."; return 1; }
  ((id >= 100 && id <= 999999999)) || { err "CTID muss zwischen 100 und 999999999 liegen."; return 1; }
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    err "ID ${id} ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

find_ct_by_hostname() {
  pct list 2>/dev/null | awk -v h="$1" 'NR>1 && $NF == h {print $1}'
}

resolve_existing_ct() {
  if [[ -z "$CT_ID" ]]; then
    local found
    found=$(find_ct_by_hostname "$CT_HOSTNAME")
    if [[ -z "$found" ]]; then
      die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – bitte --id angeben."
    fi
    if [[ "$found" == *$'\n'* ]]; then
      die "Mehrere Container mit Hostname '${CT_HOSTNAME}' gefunden – bitte --id angeben."
    fi
    CT_ID="$found"
  fi
  pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
}

host_arch() {
  local m
  m=$(uname -m 2>/dev/null || echo x86_64)
  case "$m" in
    x86_64|amd64)   printf 'amd64\n' ;;
    aarch64|arm64)  printf 'arm64\n' ;;
    *) die "Nicht unterstützte Architektur: ${m} (OpenTodo-Binary gibt es für amd64/arm64)." ;;
  esac
}

# ── Storage & Template ──────────────────────────────────────────────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [[ -n "$CT_STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" || {
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
    }
    return 0
  fi

  local -a thin=() other=()
  local name type
  while read -r name type; do
    [[ -n "$name" ]] || continue
    case "$type" in
      lvmthin|zfspool|btrfs) thin+=("$name") ;;
      dir|lvm)               other+=("$name") ;;
    esac
  done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2}')

  if ((${#thin[@]})); then
    CT_STORAGE="${thin[0]}"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
  elif ((${#other[@]})); then
    CT_STORAGE="${other[0]}"
    warn "Kein Thin-Pool verfügbar – nutze '${CT_STORAGE}'. Prüfe den freien Platz!"
  else
    die "Kein Storage mit rootdir-Unterstützung gefunden."
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste."

  local arch tpl="" ver
  arch=$(host_arch)
  for ver in 13 12; do
    tpl=$(pveam available --section system 2>/dev/null \
      | awk -v re="^debian-${ver}-standard_.*_${arch}[.]tar[.]" '$2 ~ re {print $2}' \
      | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || die "Kein Debian-Template (13/12) für Architektur ${arch} verfügbar (pveam available)."

  info "Lade Template ${tpl}"
  pveam download local "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
  [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde nicht in 'local' gefunden (pveam download fehlgeschlagen?)."
  ok "Template: ${TEMPLATE_VOLID}"
}

resolve_version() {
  CURRENT_STAGE="Versions-Ermittlung"
  if [[ -n "$APP_VERSION" ]]; then
    RESOLVED_VERSION="$APP_VERSION"
    info "Version (gepinnt): ${RESOLVED_VERSION}"
    return 0
  fi

  local api="https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest"
  local json="" tag=""
  if command -v curl >/dev/null 2>&1; then
    json=$(curl -fsSL --max-time 20 "$api" 2>/dev/null || true)
  elif command -v wget >/dev/null 2>&1; then
    json=$(wget -qO- --timeout=20 "$api" 2>/dev/null || true)
  fi
  tag=$(printf '%s' "$json" \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' \
    | head -n1 \
    | sed -E 's/.*"([^"]+)"$/\1/' || true)
  if [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    RESOLVED_VERSION="$tag"
    info "Aktuelle Upstream-Version: ${RESOLVED_VERSION}"
  else
    RESOLVED_VERSION="$VERSION_FALLBACK"
    warn "GitHub-Release-Abfrage fehlgeschlagen – nutze Fallback ${VERSION_FALLBACK}"
  fi
}

gen_password() {
  local pw=""
  pw=$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16 || true)
  ((${#pw} >= 12)) || pw=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
  printf '%s' "$pw"
}

prepare_setup_token() {
  if [[ "$NO_SETUP_TOKEN" == true ]]; then
    SETUP_TOKEN=""
    return 0
  fi
  if [[ -z "$SETUP_TOKEN" ]]; then
    SETUP_TOKEN=$(openssl rand -hex 16 2>/dev/null || true)
    if [[ ! "$SETUP_TOKEN" =~ ^[0-9a-f]{32}$ ]]; then
      SETUP_TOKEN=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
    fi
  fi
}

resolve_sshkey() {
  if [[ -z "$CT_SSHKEY" ]]; then
    return 0
  fi
  local src="$CT_SSHKEY"
  if [[ "$src" =~ ^https?:// ]]; then
    CT_SSHKEY_FILE="${TMP_DIR}/sshkey.pub"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --max-time 20 -o "$CT_SSHKEY_FILE" "$src" || die "SSH-Key konnte nicht geladen werden: ${src}"
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "$CT_SSHKEY_FILE" "$src" || die "SSH-Key konnte nicht geladen werden: ${src}"
    else
      die "curl/wget fehlt, um den SSH-Key zu laden."
    fi
  else
    [[ -f "$src" ]] || die "SSH-Key-Datei nicht gefunden: ${src}"
    CT_SSHKEY_FILE="$src"
  fi
  if ! grep -qE '^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-|sk-)' "$CT_SSHKEY_FILE"; then
    warn "SSH-Key sieht ungewöhnlich aus: ${CT_SSHKEY_FILE}"
  fi
}

# ── Container erstellen & starten ───────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${CT_BRIDGE}"
  if [[ -n "$CT_IP" ]]; then
    net+=",ip=${CT_IP},gw=${CT_GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} – ${REPO_URL}"
  )

  if [[ -n "$CT_IP" ]]; then
    local dns
    dns=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null \
      | grep -vE '^(127\.|::1$)' | head -n1 || true)
    args+=(--nameserver "${dns:-1.1.1.1}")
  fi
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")
  [[ -n "$CT_SSHKEY_FILE" ]] && args+=(--ssh-public-keys "$CT_SSHKEY_FILE")

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${CT_STORAGE})"
  pct create "${args[@]}"
  ok "Container ${CT_ID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    pct status "$CT_ID" 2>/dev/null | grep -q running && break
    sleep 1
  done
  pct status "$CT_ID" 2>/dev/null | grep -q running || die "Container ${CT_ID} läuft nach 60 s nicht."

  CT_IP_ADDR=""
  for ((i = 1; i <= 90; i++)); do
    CT_IP_ADDR=$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    [[ -n "$CT_IP_ADDR" ]] && break
    sleep 1
  done
  if [[ -z "$CT_IP_ADDR" ]]; then
    pct exec "$CT_ID" -- ip addr 2>&1 || true
    die "Container ${CT_ID} hat keine IPv4-Adresse erhalten (DHCP/Netz prüfen)."
  fi
  ok "Container-IP: ${CT_IP_ADDR}"

  local dns_ok=0
  for ((i = 1; i <= 30; i++)); do
    if pct exec "$CT_ID" -- getent hosts github.com >/dev/null 2>&1; then
      dns_ok=1
      break
    fi
    sleep 1
  done
  if ((dns_ok == 0)); then
    pct exec "$CT_ID" -- cat /etc/resolv.conf >&2 || true
    die "Kein DNS im Container (getent hosts github.com schlug fehl) – /etc/resolv.conf prüfen."
  fi
  ok "DNS im Container funktioniert"
}

# ── In-Container-Setup-Script (idempotent) ──────────────────────────────────
# ACHTUNG: QUOTIERTER Heredoc ('INNEREOF') – nichts wird vom Host expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den CT.
write_inner_script() {
  cat > "${TMP_DIR}/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# OpenTodo In-Container-Setup (idempotent – sicher für Update & Re-Run)
# Variablen via env: OT_MODE=install|update, OT_VERSION, OT_PORT, OT_HOSTNAME,
#                    OT_CT_IP, OT_HTTPS_MODE=enable|disable|keep, OT_BASE_URL,
#                    OT_BASE_URL_MODE=set|remove|preserve,
#                    OT_SETUP_TOKEN_MODE=set|remove|preserve, OT_SETUP_TOKEN
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR

err()  { echo "✘ $1" >&2; }
ok()   { echo "✔ $1"; }
warn() { echo "⚠ $1" >&2; }
die()  { echo "✘ Setup-Fehler: $1" >&2; exit 1; }

: "${OT_MODE:?OT_MODE fehlt (env)}"
: "${OT_VERSION:?OT_VERSION fehlt (env)}"
: "${OT_PORT:?OT_PORT fehlt (env)}"
: "${OT_HOSTNAME:?OT_HOSTNAME fehlt (env)}"
: "${OT_CT_IP:?OT_CT_IP fehlt (env)}"
OT_HTTPS_MODE="${OT_HTTPS_MODE:-keep}"
OT_BASE_URL="${OT_BASE_URL:-}"
OT_BASE_URL_MODE="${OT_BASE_URL_MODE:-preserve}"
OT_SETUP_TOKEN_MODE="${OT_SETUP_TOKEN_MODE:-preserve}"
OT_SETUP_TOKEN="${OT_SETUP_TOKEN:-}"

ENV_FILE="/etc/opentodo/opentodo.env"

# ── env-Datei-Helfer ────────────────────────────────────────────────────────
env_get() {
  local key=$1 line
  [[ -f "$ENV_FILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      "$key="*) printf '%s' "${line#*=}"; return 0 ;;
    esac
  done < "$ENV_FILE"
  return 0
}

env_set() {
  local key=$1 val=$2 tmp line
  tmp="${ENV_FILE}.tmp.$$"
  if [[ -f "$ENV_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        "$key="*) printf '%s=%s\n' "$key" "$val" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$ENV_FILE" > "$tmp"
    grep -q "^${key}=" "$ENV_FILE" || printf '%s=%s\n' "$key" "$val" >> "$tmp"
  else
    printf '%s=%s\n' "$key" "$val" > "$tmp"
  fi
  mv -f "$tmp" "$ENV_FILE"
}

env_remove() {
  local key=$1 tmp line
  [[ -f "$ENV_FILE" ]] || return 0
  tmp="${ENV_FILE}.tmp.$$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      "$key="*) ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$ENV_FILE" > "$tmp"
  mv -f "$tmp" "$ENV_FILE"
}

# ── Pakete ──────────────────────────────────────────────────────────────────
echo ">>> Pakete installieren/prüfen ..."
apt-get update -qq
apt-get install -y -qq ca-certificates curl >/dev/null
if [[ "$OT_HTTPS_MODE" == "enable" ]]; then
  apt-get install -y -qq nginx openssl >/dev/null
fi

timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true

# ── Architektur ─────────────────────────────────────────────────────────────
case "$(uname -m)" in
  x86_64|amd64)  OT_ARCH="amd64" ;;
  aarch64|arm64) OT_ARCH="arm64" ;;
  *) die "Nicht unterstützte Architektur: $(uname -m)" ;;
esac

# ── Dienstuser & Verzeichnisse ──────────────────────────────────────────────
echo ">>> Dienstuser opentodo und Datenverzeichnis prüfen ..."
if ! id -u opentodo >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/opentodo --shell /usr/sbin/nologin opentodo
fi
mkdir -p /var/lib/opentodo /etc/opentodo
chown opentodo:opentodo /var/lib/opentodo
chmod 700 /var/lib/opentodo

# ── Binary laden, prüfen, installieren ──────────────────────────────────────
echo ">>> Lade OpenTodo ${OT_VERSION} (${OT_ARCH}) ..."
OT_TMP=$(mktemp -d)
OT_ASSET="opentodo-linux-${OT_ARCH}"
OT_BASE="https://github.com/OpenTodoApp/OpenTodo/releases/download/${OT_VERSION}"

if ! curl -fsSL --retry 3 --connect-timeout 15 -o "${OT_TMP}/${OT_ASSET}" "${OT_BASE}/${OT_ASSET}"; then
  rm -rf "$OT_TMP"
  die "Download fehlgeschlagen: ${OT_BASE}/${OT_ASSET}"
fi
if ! curl -fsSL --retry 3 --connect-timeout 15 -o "${OT_TMP}/SHA256SUMS" "${OT_BASE}/SHA256SUMS"; then
  rm -rf "$OT_TMP"
  die "Download fehlgeschlagen: ${OT_BASE}/SHA256SUMS"
fi

EXPECTED=$(awk -v a="$OT_ASSET" '$2 == a {print $1; exit}' "${OT_TMP}/SHA256SUMS")
[[ -n "$EXPECTED" ]] || { rm -rf "$OT_TMP"; die "Kein SHA256-Eintrag für ${OT_ASSET} in SHA256SUMS."; }
ACTUAL=$(sha256sum "${OT_TMP}/${OT_ASSET}" | awk '{print $1}')
if [[ "$EXPECTED" != "$ACTUAL" ]]; then
  rm -rf "$OT_TMP"
  die "SHA256-Mismatch für ${OT_ASSET} (erwartet ${EXPECTED}, erhalten ${ACTUAL})."
fi
ok "SHA256 verifiziert: ${ACTUAL:0:16}…"

mkdir -p /usr/local/bin
install -m 0755 "${OT_TMP}/${OT_ASSET}" /usr/local/bin/opentodo.new
mv -f /usr/local/bin/opentodo.new /usr/local/bin/opentodo
rm -rf "$OT_TMP"
OT_VER_OUT=$(/usr/local/bin/opentodo version 2>/dev/null || true)
echo "    Binary: ${OT_VER_OUT:-unbekannt}"

# ── Konfigurationsdatei ─────────────────────────────────────────────────────
echo ">>> Konfiguration schreiben ..."
if [[ ! -f "$ENV_FILE" ]]; then
  {
    printf '# OpenTodo – Server-Konfiguration (vom Installer verwaltet)\n'
    printf '# Weitere Variablen: https://open-todo.app/docs/self-hosting/configuration/\n'
    printf 'OPENTODO_DATA_DIR=/var/lib/opentodo\n'
    printf 'OPENTODO_ADDR=0.0.0.0:%s\n' "$OT_PORT"
  } > "$ENV_FILE"
fi

if [[ "$OT_HTTPS_MODE" == "enable" ]]; then
  env_set OPENTODO_ADDR "127.0.0.1:${OT_PORT}"
  if [[ -n "$OT_BASE_URL" ]]; then
    env_set OPENTODO_BASE_URL "$OT_BASE_URL"
  elif [[ "$OT_MODE" == "install" ]] || [[ -z "$(env_get OPENTODO_BASE_URL)" ]]; then
    env_set OPENTODO_BASE_URL "https://${OT_CT_IP}"
  fi
elif [[ "$OT_HTTPS_MODE" == "disable" ]]; then
  env_set OPENTODO_ADDR "0.0.0.0:${OT_PORT}"
  if [[ -n "$OT_BASE_URL" ]]; then
    env_set OPENTODO_BASE_URL "$OT_BASE_URL"
  elif [[ "$OT_MODE" == "install" ]] || [[ "$OT_BASE_URL_MODE" == "remove" ]]; then
    env_remove OPENTODO_BASE_URL
  fi
else
  if [[ -n "$OT_BASE_URL" ]]; then
    env_set OPENTODO_BASE_URL "$OT_BASE_URL"
  fi
fi

case "$OT_SETUP_TOKEN_MODE" in
  set)    env_set OPENTODO_SETUP_TOKEN "$OT_SETUP_TOKEN" ;;
  remove) env_remove OPENTODO_SETUP_TOKEN ;;
  preserve) ;;
esac

# ── nginx / TLS ─────────────────────────────────────────────────────────────
enable_https() {
  mkdir -p /etc/ssl/opentodo
  if [[ ! -s /etc/ssl/opentodo/opentodo.crt || ! -s /etc/ssl/opentodo/opentodo.key ]]; then
    local base hostpart san
    base=$(env_get OPENTODO_BASE_URL)
    hostpart=$(printf '%s' "$base" | sed -E 's#^[a-z]+://##; s#/.*$##; s#:[0-9]+$##')
    san="IP:${OT_CT_IP},DNS:${OT_HOSTNAME}"
    if [[ -n "$hostpart" && ! "$hostpart" =~ ^[0-9.]+$ && "$hostpart" != "$OT_HOSTNAME" ]]; then
      san+=",DNS:${hostpart}"
    fi
    if ! openssl req -x509 -nodes -newkey rsa:2048 -days 825 \
      -keyout /etc/ssl/opentodo/opentodo.key -out /etc/ssl/opentodo/opentodo.crt \
      -subj "/CN=${OT_HOSTNAME}" -addext "subjectAltName=${san}" >/dev/null 2>&1; then
      die "Selbstsigniertes Zertifikat konnte nicht erstellt werden (openssl)."
    fi
  fi
  chmod 600 /etc/ssl/opentodo/opentodo.key
  chmod 644 /etc/ssl/opentodo/opentodo.crt

  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
  cat > /etc/nginx/sites-available/opentodo.conf <<NGINXEOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2 default_server;
    listen [::]:443 ssl http2 default_server;
    server_name _;

    ssl_certificate     /etc/ssl/opentodo/opentodo.crt;
    ssl_certificate_key /etc/ssl/opentodo/opentodo.key;

    client_max_body_size 50m;

    location / {
        proxy_pass http://127.0.0.1:${OT_PORT};
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_read_timeout 1h;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
NGINXEOF
  rm -f /etc/nginx/sites-enabled/default
  ln -sf /etc/nginx/sites-available/opentodo.conf /etc/nginx/sites-enabled/opentodo.conf
  if ! nginx -t >/dev/null 2>&1; then
    nginx -t >&2 || true
    die "nginx-Konfiguration ist ungültig."
  fi
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx
  ok "nginx mit TLS aktiviert (selbstsigniertes Zertifikat, Port 443)"
}

disable_https() {
  if [[ -e /etc/nginx/sites-enabled/opentodo.conf || -L /etc/nginx/sites-enabled/opentodo.conf ]]; then
    rm -f /etc/nginx/sites-enabled/opentodo.conf
    if command -v nginx >/dev/null 2>&1; then
      systemctl disable nginx >/dev/null 2>&1 || true
      systemctl stop nginx >/dev/null 2>&1 || true
    fi
    ok "nginx-TLS deaktiviert (HTTP direkt auf Port ${OT_PORT})"
  fi
}

if [[ "$OT_HTTPS_MODE" == "enable" ]]; then
  enable_https
elif [[ "$OT_HTTPS_MODE" == "disable" ]]; then
  disable_https
fi

# ── systemd-Unit ────────────────────────────────────────────────────────────
echo ">>> systemd-Unit schreiben ..."
cat > /etc/systemd/system/opentodo.service <<UNITEOF
[Unit]
Description=OpenTodo - self-hosted task manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=opentodo
Group=opentodo
EnvironmentFile=/etc/opentodo/opentodo.env
ExecStart=/usr/local/bin/opentodo
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/opentodo

[Install]
WantedBy=multi-user.target
UNITEOF
chmod 644 /etc/systemd/system/opentodo.service

chown opentodo:opentodo "$ENV_FILE"
chmod 600 "$ENV_FILE"

systemctl daemon-reload
systemctl enable opentodo >/dev/null 2>&1 || true
systemctl restart opentodo

# ── Healthcheck ─────────────────────────────────────────────────────────────
echo ">>> Warte auf /healthz ..."
HEALTH_OK=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 2 "http://127.0.0.1:${OT_PORT}/healthz" >/dev/null 2>&1; then
    HEALTH_OK=1
    break
  fi
  sleep 1
done
if [[ "$HEALTH_OK" -ne 1 ]]; then
  systemctl status opentodo --no-pager -l >&2 || true
  journalctl -u opentodo -n 50 --no-pager >&2 || true
  die "OpenTodo antwortet nicht auf http://127.0.0.1:${OT_PORT}/healthz"
fi
ok "OpenTodo läuft (Healthcheck /healthz)"
echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner() { # <mode> <https_mode> <base_url_mode> <token_mode>
  local mode=$1 https_mode=$2 base_url_mode=$3 token_mode=$4
  CURRENT_STAGE="Setup im Container"
  pct push "$CT_ID" "${TMP_DIR}/setup-inner.sh" /root/setup-inner.sh
  pct exec "$CT_ID" -- env \
    OT_MODE="$mode" \
    OT_VERSION="$RESOLVED_VERSION" \
    OT_PORT="$APP_PORT" \
    OT_HOSTNAME="$CT_HOSTNAME" \
    OT_CT_IP="$CT_IP_ADDR" \
    OT_HTTPS_MODE="$https_mode" \
    OT_BASE_URL="$BASE_URL" \
    OT_BASE_URL_MODE="$base_url_mode" \
    OT_SETUP_TOKEN_MODE="$token_mode" \
    OT_SETUP_TOKEN="$SETUP_TOKEN" \
    bash /root/setup-inner.sh
}

# ── Zustand aus dem Container lesen ─────────────────────────────────────────
env_file_value() { # <key>
  pct exec "$CT_ID" -- cat /etc/opentodo/opentodo.env 2>/dev/null \
    | awk -F= -v k="$1" '$1 == k {sub(/^[^=]*=/, ""); print; exit}' || true
}

detect_effective() {
  local addr
  addr=$(env_file_value OPENTODO_ADDR)
  EFFECTIVE_PORT="$APP_PORT"
  if [[ "$addr" == *:* ]]; then
    local p="${addr##*:}"
    [[ "$p" =~ ^[0-9]+$ ]] && EFFECTIVE_PORT="$p"
  fi
  EFFECTIVE_HTTPS=false
  if pct exec "$CT_ID" -- cat /etc/nginx/sites-enabled/opentodo.conf >/dev/null 2>&1; then
    EFFECTIVE_HTTPS=true
  fi
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_install() {
  CURRENT_STAGE="Verifikation"
  detect_effective

  local svc_ok=0 http_ok=0 i url=""
  for ((i = 1; i <= 15; i++)); do
    if pct exec "$CT_ID" -- systemctl is-active --quiet opentodo; then
      svc_ok=1
      break
    fi
    sleep 1
  done
  if ((svc_ok)); then
    ok "Service opentodo ist aktiv"
  else
    err "Service opentodo ist NICHT aktiv"
  fi

  if [[ "$EFFECTIVE_HTTPS" == true ]]; then
    url="https://${CT_IP_ADDR}/healthz"
    for ((i = 1; i <= 15; i++)); do
      if curl -fsS -k --max-time 5 "$url" >/dev/null 2>&1; then
        http_ok=1
        break
      fi
      sleep 1
    done
  else
    url="http://${CT_IP_ADDR}:${EFFECTIVE_PORT}/healthz"
    for ((i = 1; i <= 15; i++)); do
      if curl -fsS --max-time 5 "$url" >/dev/null 2>&1; then
        http_ok=1
        break
      fi
      sleep 1
    done
  fi
  if ((http_ok)); then
    ok "Web-UI antwortet (${url})"
  else
    err "Web-UI antwortet nicht (${url})"
  fi

  if ((svc_ok && http_ok)); then
    return 0
  fi

  info "---- Diagnose ----"
  pct exec "$CT_ID" -- systemctl status opentodo --no-pager -l 2>&1 || true
  pct exec "$CT_ID" -- journalctl -u opentodo -n 50 --no-pager 2>&1 || true
  if [[ "$EFFECTIVE_HTTPS" == true ]]; then
    pct exec "$CT_ID" -- nginx -t 2>&1 || true
    pct exec "$CT_ID" -- journalctl -u nginx -n 30 --no-pager 2>&1 || true
  fi
  die "Installation unvollständig – siehe Ausgabe oben."
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
summary() {
  detect_effective
  local url cfg hn cores mem disk rootfs
  if [[ "$EFFECTIVE_HTTPS" == true ]]; then
    url="https://${CT_IP_ADDR}"
  else
    url="http://${CT_IP_ADDR}:${EFFECTIVE_PORT}"
  fi

  cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  hn=$(printf '%s\n' "$cfg" | awk -F': ' '/^hostname:/ {print $2; exit}')
  [[ -n "$hn" ]] || hn="$CT_HOSTNAME"
  cores=$(printf '%s\n' "$cfg" | awk -F': ' '/^cores:/ {print $2; exit}')
  mem=$(printf '%s\n' "$cfg" | awk -F': ' '/^memory:/ {print $2; exit}')
  rootfs=$(printf '%s\n' "$cfg" | awk -F': ' '/^rootfs:/ {print $2; exit}')
  disk=$(printf '%s' "$rootfs" | sed -nE 's/.*size=([0-9.]+)G.*/\1/p')
  [[ -n "$cores" ]] || cores="$CT_CORES"
  [[ -n "$mem" ]] || mem="$CT_MEMORY"
  [[ -n "$disk" ]] || disk="$CT_ROOTFS"

  printf '\n'
  ok "${APP_NAME} ${RESOLVED_VERSION} ist bereit!"
  printf '  URL          : %s%s%s\n' "$GN" "$url" "$CL"
  if [[ -n "$BASE_URL" ]]; then
    printf '  Base-URL     : %s\n' "$BASE_URL"
  fi
  if [[ "$SUMMARY_MODE" == "install" ]]; then
    if [[ "$NO_SETUP_TOKEN" == true ]]; then
      printf '  Owner-Konto  : erster Besucher wird Owner (--no-setup-token)\n'
    elif [[ -n "$SETUP_TOKEN" ]]; then
      printf '  Setup-Token  : %s%s%s  (beim Anlegen des Owner-Kontos abfragen)\n' "$YW" "$SETUP_TOKEN" "$CL"
    fi
  fi
  printf '  Version      : %s\n' "${RESOLVED_VERSION:-unbekannt}"
  printf '  Container    : %s (%s) – %s\n' "$CT_ID" "$hn" "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)"
  printf '  IP           : %s\n' "$CT_IP_ADDR"
  printf '  Ressourcen   : %s vCPU, %s MB RAM, %s GB Disk\n' "$cores" "$mem" "$disk"
  printf '  Daten        : /var/lib/opentodo im Container (SQLite, Uploads, Backups)\n'
  if [[ "$EFFECTIVE_HTTPS" == true ]]; then
    printf '  HTTPS        : nginx + selbstsigniertes Zertifikat (Browser-Warnung bestätigen)\n'
  fi
  if [[ "$SUMMARY_MODE" == "install" && -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW      : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update       : %s --update\n' "$ONE_LINER"
  printf '  Status       : %s --status\n' "$ONE_LINER"
  printf '  Logs         : pct exec %s -- journalctl -u opentodo -f\n' "$CT_ID"
  printf '  Konsole      : pct enter %s\n' "$CT_ID"
}

# ── Installation ────────────────────────────────────────────────────────────
do_install() {
  CURRENT_STAGE="Installation"
  header "${APP_NAME} – Proxmox-Installer v${INSTALLER_VERSION}"
  validate_flag_values

  if [[ -n "$CT_ID" ]]; then
    if pct status "$CT_ID" &>/dev/null || qm status "$CT_ID" &>/dev/null; then
      if ((!NON_INTERACTIVE)) && ask_yes_no "Container ${CT_ID} existiert bereits. Update von ${APP_NAME} durchführen?" y; then
        do_update
        return 0
      fi
      die "Container ${CT_ID} existiert bereits – nutze --update (oder eine andere --id)."
    fi
  else
    if ((!NON_INTERACTIVE)); then
      local default_id input
      default_id=$(next_free_id)
      input="$default_id"
      while true; do
        ask "Container-ID" "$input" CT_ID
        if validate_ctid "$CT_ID"; then
          break
        fi
        input="$default_id"
      done
    else
      CT_ID=$(next_free_id)
    fi
  fi

  if ((!NON_INTERACTIVE)); then
    [[ "$CORES_SET" == true ]] || ask "CPU-Kerne" "$CT_CORES" CT_CORES
    [[ "$MEMORY_SET" == true ]] || ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
    [[ "$DISK_SET" == true ]] || ask "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
    if [[ "$UNPRIV_SET" != true ]]; then
      if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
        UNPRIV=1
      else
        UNPRIV=0
        warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
      fi
    fi
    [[ "$IP_SET" == true ]] || ask "Statische IP (CIDR, leer = DHCP)" "$CT_IP" CT_IP
    if [[ -n "$CT_IP" && -z "$CT_GATEWAY" ]]; then
      ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
    fi
    [[ "$PASSWORD_SET" == true ]] || ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
  fi

  validate_ctid "$CT_ID" || exit 1
  validate_flag_values

  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(gen_password)
  fi
  prepare_setup_token
  resolve_sshkey

  select_storage
  select_template
  resolve_version

  create_container
  wait_for_container
  write_inner_script

  local https_mode="disable"
  [[ "$HTTPS" == true ]] && https_mode="enable"
  local token_mode="set"
  [[ "$NO_SETUP_TOKEN" == true ]] && token_mode="remove"
  run_inner "install" "$https_mode" "set" "$token_mode"

  verify_install
  SUMMARY_MODE="install"
  summary
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  header "${APP_NAME} – Update"
  validate_flag_values
  resolve_existing_ct

  if pct status "$CT_ID" 2>/dev/null | grep -q running; then
    :
  else
    info "Starte Container ${CT_ID} ..."
    pct start "$CT_ID"
  fi
  wait_for_container
  resolve_version

  local addr existing_port
  addr=$(env_file_value OPENTODO_ADDR)
  existing_port="${addr##*:}"
  [[ "$existing_port" =~ ^[0-9]+$ ]] || existing_port=8080
  if [[ "$PORT_SET" == true && "$APP_PORT" != "$existing_port" ]]; then
    die "--port ${APP_PORT} weicht von der bestehenden Installation (${existing_port}) ab – Port-Änderung wird von --update nicht unterstützt."
  fi
  APP_PORT="$existing_port"

  local https_mode="keep" base_url_mode="preserve" token_mode="preserve"
  if [[ "$HTTPS_FLAG_SET" == true ]]; then
    if [[ "$HTTPS" == true ]]; then
      https_mode="enable"
    else
      https_mode="disable"
      base_url_mode="remove"
    fi
  fi
  if [[ "$BASE_URL_SET" == true ]]; then
    base_url_mode="set"
  fi
  if [[ "$NO_SETUP_TOKEN" == true ]]; then
    token_mode="remove"
  elif [[ "$SETUP_TOKEN_SET" == true ]]; then
    token_mode="set"
  fi

  write_inner_script
  run_inner "update" "$https_mode" "$base_url_mode" "$token_mode"

  verify_install
  SUMMARY_MODE="update"
  summary
  ok "Update abgeschlossen."
}

# ── Deinstall ───────────────────────────────────────────────────────────────
do_uninstall() {
  CURRENT_STAGE="Deinstall"
  header "${APP_NAME} – Deinstall"
  resolve_existing_ct

  if ((!NON_INTERACTIVE)); then
    local hn
    hn=$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^hostname:/ {print $2; exit}' || true)
    if ! ask_yes_no "Container ${CT_ID} (${hn:-$CT_HOSTNAME}) mit allen OpenTodo-Daten wirklich löschen?" n; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi

  if pct status "$CT_ID" 2>/dev/null | grep -q running; then
    info "Stoppe Container ${CT_ID} ..."
    pct stop "$CT_ID" >/dev/null 2>&1 || true
    local i
    for ((i = 1; i <= 30; i++)); do
      pct status "$CT_ID" 2>/dev/null | grep -q stopped && break
      sleep 1
    done
  fi
  pct destroy "$CT_ID" --purge
  ok "Container ${CT_ID} wurde gelöscht (inkl. OpenTodo-Daten unter /var/lib/opentodo)."
  info "Hinweis: Heruntergeladene Templates im Storage bleiben erhalten."
}

# ── Status ──────────────────────────────────────────────────────────────────
do_status() {
  CURRENT_STAGE="Status"
  resolve_existing_ct

  local st cfg hn cores mem rootfs disk ip svc ver addr port base site url
  st=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)
  cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  hn=$(printf '%s\n' "$cfg" | awk -F': ' '/^hostname:/ {print $2; exit}')
  cores=$(printf '%s\n' "$cfg" | awk -F': ' '/^cores:/ {print $2; exit}')
  mem=$(printf '%s\n' "$cfg" | awk -F': ' '/^memory:/ {print $2; exit}')
  rootfs=$(printf '%s\n' "$cfg" | awk -F': ' '/^rootfs:/ {print $2; exit}')
  disk=$(printf '%s' "$rootfs" | sed -nE 's/.*size=([0-9.]+)G.*/\1/p')
  [[ -n "$hn" ]] || hn="$CT_HOSTNAME"

  printf 'Status %s – Installer v%s\n' "$APP_NAME" "$INSTALLER_VERSION"
  printf '  Container : %s (%s) – %s\n' "$CT_ID" "${hn}" "${st:-unbekannt}"
  printf '  Ressourcen : %s vCPU, %s MB RAM, %s GB Disk\n' "${cores:-?}" "${mem:-?}" "${disk:-?}"

  if [[ "$st" != "running" ]]; then
    printf '  Service   : (Container gestoppt)\n'
    printf '  Start     : pct start %s\n' "$CT_ID"
    return 0
  fi

  ip=$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
  svc=$(pct exec "$CT_ID" -- systemctl is-active opentodo 2>/dev/null | head -n1 || true)
  ver=$(pct exec "$CT_ID" -- /usr/local/bin/opentodo version 2>/dev/null | head -n1 || true)
  addr=$(env_file_value OPENTODO_ADDR)
  base=$(env_file_value OPENTODO_BASE_URL)
  port="${addr##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || port=8080
  site="no"
  if pct exec "$CT_ID" -- cat /etc/nginx/sites-enabled/opentodo.conf >/dev/null 2>&1; then
    site="yes"
  fi
  if [[ -n "$base" ]]; then
    url="$base"
  elif [[ "$site" == "yes" ]]; then
    url="https://${ip}"
  else
    url="http://${ip}:${port}"
  fi

  printf '  IP        : %s\n' "${ip:-unbekannt}"
  printf '  Service   : %s\n' "${svc:-unbekannt}"
  printf '  Version   : %s\n' "${ver:-unbekannt}"
  if [[ "$site" == "yes" ]]; then
    printf '  HTTPS     : nginx + selbstsigniertes Zertifikat\n'
  fi
  printf '  URL       : %s\n' "$url"
  printf '  Update    : %s --update --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Logs      : pct exec %s -- journalctl -u opentodo -f\n' "$CT_ID"
  return 0
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  require_root
  TMP_DIR=$(mktemp -d)

  if [[ "$UPDATE" == true ]]; then
    do_update
  elif [[ "$UNINSTALL" == true ]]; then
    do_uninstall
  elif [[ "$STATUS_CHECK" == true ]]; then
    do_status
  else
    do_install
  fi
}

main "$@"
