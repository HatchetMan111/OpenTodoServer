#!/usr/bin/env bash
# =============================================================================
#  🧪 OpenTodo-Proxmox – Mock-Harness
#  Testet install/opentodo.sh End-to-End gegen gemockte Proxmox-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/pvesm/pvesh/qm/curl/apt/systemctl/nginx/ip/... als Mocks
#   - Inner-Script läuft ECHT im Mock-Root: Download + SHA256 + env-Datei +
#     nginx-Konfig + systemd-Unit + Healthcheck (nur Pfade umgeschrieben)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="/home/phil/Proxmox-Scripts/OpenTodo-Proxmox/install/opentodo.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/opentodo-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$MK/etc" "$MK/var/log" "$MK/root" "$MK/tmp" \
         "$MK/usr/local/bin" "$MK/var/lib" "$MK/opt"

CT_IP="10.120.5.42"
MOCK_VERSION="v1.22.2"

# Deterministisches Stub-Binary (Inhalt + Hash werden vom Mock-curl benutzt)
cat > "$MK/asset.stub" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "version" ]; then echo "opentodo mock"; else echo "opentodo stub"; fi
STUB
ASSET_SHA=$(sha256sum "$MK/asset.stub" | awk '{print $1}')

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }

assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_oregex() {
    if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
    else fail "Ausgabe matcht NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht: $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
    else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
    if [[ -e "$1" || -L "$1" ]]; then fail "Datei existiert (sollte nicht): ${1#"$MK"}"
    else pass "Datei existiert nicht: ${1#"$MK"}"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht: $2"; fi
}
assert_calls() { # COUNT needle in $HS/calls.log
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Keine Calls: $needle"
    else fail "Calls vorhanden (sollte 0): $needle (ist $got)"; fi
}

# ── Echte Binaries in die Fakebins verlinken ────────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname sha256sum install wc
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat openssl wc ln \
    base64 sha256sum install mktemp

# Host-Mocks
ln -sf "$MK/mock-pct"    "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam"  "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"  "$HOSTBIN/pvesm"
ln -sf "$MK/mock-pvesh"  "$HOSTBIN/pvesh"
ln -sf "$MK/mock-qm"     "$HOSTBIN/qm"
ln -sf "$MK/mock-curl"   "$HOSTBIN/curl"
ln -sf "$MK/mock-wget"   "$HOSTBIN/wget"
ln -sf "$MK/mock-uname"  "$HOSTBIN/uname"
ln -sf "$MK/mock-sleep"  "$HOSTBIN/sleep"

# Inner-Mocks (curl/nginx werden erst durch apt-get "installiert" bzw. geseedet)
ln -sf "$MK/mock-aptget"     "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl"  "$INNERBIN/systemctl"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"
ln -sf "$MK/mock-ip"         "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"   "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"     "$INNERBIN/getent"
ln -sf "$MK/mock-uname"      "$INNERBIN/uname"
ln -sf "$MK/mock-sleep"      "$INNERBIN/sleep"
ln -sf "$MK/mock-id"         "$INNERBIN/id"
ln -sf "$MK/mock-useradd"    "$INNERBIN/useradd"
ln -sf "$MK/mock-chown"      "$INNERBIN/chown"
ln -sf "$MK/mock-timedatectl" "$INNERBIN/timedatectl"

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-uname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
arch=$(/bin/cat "$HS/host_arch" 2>/dev/null || echo "x86_64")
if [[ "${1:-}" == "-m" ]]; then echo "$arch"; else echo "Linux"; fi
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

rewrite_path() {
    local a="$1"
    a="${a//\/tmp\//$MK/tmp/}"
    a="${a//\/etc\//$MK/etc/}"
    a="${a//\/var\/lib\/opentodo/$MK/var/lib/opentodo}"
    a="${a//\/var\/log/$MK/var/log}"
    a="${a//\/usr\/local\/bin/$MK/usr/local/bin}"
    a="${a//\/root\//$MK/root/}"
    printf '%s' "$a"
}

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname
        exit 0 ;;
    config)
        [[ -f "$HS/ct_${id}.create" ]] || exit 2
        args=$(/bin/sed -n 's/^ARGS=//p' "$HS/ct_${id}.create")
        hn=$(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)
        get_opt() {
            local key=$1 prev=""
            for a in $args; do
                if [[ "$prev" == "$key" ]]; then printf '%s' "$a"; return; fi
                prev="$a"
            done
        }
        cores=$(get_opt --cores); mem=$(get_opt --memory); swap=$(get_opt --swap)
        rootfs_arg=$(get_opt --rootfs); onboot=$(get_opt --onboot)
        echo "hostname: $hn"
        echo "cores: ${cores:-1}"
        echo "memory: ${mem:-512}"
        echo "swap: ${swap:-0}"
        echo "rootfs: ${rootfs_arg%%:*}:vm-${id}-disk-0,size=${rootfs_arg##*:}G"
        echo "onboot: ${onboot:-0}"
        exit 0 ;;
    push)
        src="$1"; dst="$2"
        dst2=$(rewrite_path "$dst")
        mkdir -p "$(dirname "$dst2")"
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" \
                 -e "s|/etc/|$MK/etc/|g" \
                 -e "s|/var/lib/opentodo|$MK/var/lib/opentodo|g" \
                 -e "s|/var/log|$MK/var/log|g" \
                 -e "s|/usr/local/bin|$MK/usr/local/bin|g" \
                 -e "s|/root/|$MK/root/|g" "$src" > "$dst2"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do newenvs+=("$a"); done
        exec env -i PATH="$INNERBIN" HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
case "$sub" in
    available)
        echo "system          debian-13-standard_13.2-1_amd64.tar.zst  123456789"
        echo "system          debian-13-standard_13.6-1_arm64.tar.zst  123456789"
        echo "system          debian-12-standard_12.7-1_amd64.tar.zst  123456789"
        exit 0 ;;
    download)
        tpl="${2:-}"
        mkdir -p "$HS/templates"
        touch "$HS/templates/$(basename "$tpl")"
        exit 0 ;;
    list)
        for f in "$HS"/templates/*; do
            [[ -e "$f" ]] && echo "local:vztmpl/$(basename "$f") 100.00MB"
        done
        exit 0 ;;
    update) exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ "$*" == *"rootdir"* ]]; then
    printf 'Name Type Status Total Used Available %%\n'
    [[ -f "$HS/no_thin" ]] || echo "local-lvm lvmthin active 500G 100G 400G 20%"
    echo "local dir active 100G 20G 80G 20%"
fi
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "$*" == *"/cluster/nextid"* ]]; then
    cat "$HS/nextid" 2>/dev/null || echo "200"
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
exit 2
EOF

cat > "$MK/mock-wget" <<'EOF'
#!/usr/bin/env bash
set -u
out=""; prev=""
for a in "$@"; do
    [[ "$prev" == "-O" ]] && out="$a"
    prev="$a"
done
if [[ -n "$out" ]]; then echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAImock test@mock" > "$out"; fi
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Host (API + Healthchecks) und Inner-CT (Download + SHA256SUMS + Healthcheck)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
url=""; outfile=""; prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

if [[ -n "${MKROOT:-}" ]]; then
    case "$url" in
        *releases/download/*)
            if [[ "$url" == */SHA256SUMS ]]; then
                sha=$(cat "$HS/asset_sha")
                if [[ -f "$HS/checksum_mismatch" ]]; then
                    sha="0000000000000000000000000000000000000000000000000000000000000000"
                fi
                {
                    printf '%s  opentodo-linux-amd64\n' "$sha"
                    printf '%s  opentodo-linux-arm64\n' "$sha"
                } > "${outfile:-/dev/stdout}"
            else
                if [[ -f "$HS/download_fail" ]]; then exit 22; fi
                if [[ -n "$outfile" ]]; then cp "$MK/asset.stub" "$outfile"; else cat "$MK/asset.stub"; fi
            fi
            exit 0 ;;
        http://127.0.0.1:*"/healthz")
            if [[ -f "$HS/fail_health" ]]; then echo "000"; exit 7; fi
            echo "200"; exit 0 ;;
        *)
            if [[ -n "$outfile" ]]; then echo "mock" > "$outfile"; else echo "mock"; fi
            exit 0 ;;
    esac
fi

case "$url" in
    https://api.github.com/repos/OpenTodoApp/OpenTodo/releases/latest)
        [[ -f "$HS/version_api_fail" ]] && exit 22
        echo "{\"tag_name\":\"$(cat "$HS/mock_version" 2>/dev/null || echo "$MOCK_VERSION")\"}"
        exit 0 ;;
    */healthz)
        if [[ -f "$HS/host_curl_fail" ]]; then echo "000"; exit 7; fi
        echo "200"; exit 0 ;;
    *)
        if [[ -n "$outfile" ]]; then echo "mock" > "$outfile"; else echo "mock"; fi
        exit 0 ;;
esac
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        case "$a" in
            curl)  [[ -e "$MK/bin-inner/curl" ]]  || ln -sf "$MK/mock-curl" "$MK/bin-inner/curl" ;;
            nginx) [[ -e "$MK/bin-inner/nginx" ]] || ln -sf "$MK/mock-nginx" "$MK/bin-inner/nginx" ;;
            *) : ;;
        esac
    done
fi
exit 0
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
svc=""
for a in "$@"; do
    case "$a" in opentodo|nginx) svc="$a" ;; esac
done
case "$sub" in
    daemon-reload|enable) exit 0 ;;
    restart|start)
        if [[ "$svc" == "opentodo" ]]; then
            [[ -f "$MK/etc/systemd/system/opentodo.service" ]] || { echo "mock: opentodo.service fehlt" >&2; exit 1; }
            [[ -f "$HS/fail_service" ]] && { echo "mock: Start fehlgeschlagen" >&2; exit 1; }
            touch "$HS/opentodo_active"
        elif [[ "$svc" == "nginx" ]]; then
            [[ -f "$HS/fail_nginx" ]] && exit 1
            touch "$HS/nginx_active"
        fi
        exit 0 ;;
    stop)
        if [[ "$svc" == "nginx" ]]; then rm -f "$HS/nginx_active"; else rm -f "$HS/opentodo_active"; fi
        exit 0 ;;
    reload)
        if [[ "$svc" == "nginx" && -f "$HS/fail_nginx" ]]; then exit 1; fi
        exit 0 ;;
    is-active)
        quiet=0
        for a in "$@"; do [[ "$a" == "--quiet" || "$a" == "-q" ]] && quiet=1; done
        if [[ "$svc" == "opentodo" && -f "$HS/opentodo_active" ]]; then
            [[ $quiet -eq 0 ]] && echo active
            exit 0
        fi
        if [[ "$svc" == "nginx" && -f "$HS/nginx_active" ]]; then
            [[ $quiet -eq 0 ]] && echo active
            exit 0
        fi
        [[ $quiet -eq 0 ]] && echo inactive
        exit 3 ;;
    status) echo "● opentodo.service - OpenTodo (mock)"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "journalctl $*" >> "$HS/calls.log"
echo "-- mock journal: keine Fehler --"
exit 0
EOF

cat > "$MK/mock-nginx" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "nginx $*" >> "$HS/calls.log"
if [[ "${1:-}" == "-t" && -f "$HS/fail_nginx_test" ]]; then
    echo "nginx: configuration file test failed" >&2
    exit 1
fi
exit 0
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "$*" == *"-o"* ]]; then
    printf '2: eth0    inet %s/24 scope global eth0\\       valid_lft forever preferred_lft forever\n' "$IP"
else
    printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
    printf '    inet %s/24 scope global eth0\n' "$IP"
    printf '       valid_lft forever preferred_lft forever\n'
fi
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "opentodo"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
[[ -f "$HS/dns_fail" ]] && exit 2
exit 0
EOF

cat > "$MK/mock-id" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-u" ]]; then
    if [[ -f "$HS/user_created" ]]; then echo 999; exit 0; fi
    exit 1
fi
/usr/bin/id "$@"
EOF

cat > "$MK/mock-useradd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "useradd $*" >> "$HS/calls.log"
touch "$HS/user_created"
exit 0
EOF

cat > "$MK/mock-chown" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "chown $*" >> "$HS/calls.log"
exit 0
EOF

cat > "$MK/mock-timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

chmod +x "$MK"/mock-* 2>/dev/null

# ── Zustands-Helfer ─────────────────────────────────────────────────────────
unseed_inner_tools() { rm -f "$INNERBIN/curl" "$INNERBIN/nginx"; }
seed_inner_tools() {
    ln -sf "$MK/mock-curl"  "$INNERBIN/curl"
    ln -sf "$MK/mock-nginx" "$INNERBIN/nginx"
}

reset_state() {
    rm -rf "$HS" "${MK:?}/etc" "${MK:?}/var" "${MK:?}/usr" "${MK:?}/root" "${MK:?}/tmp" "${MK:?}/opt"
    mkdir -p "$HS" "$HS/templates" "$MK/etc/systemd/system" "$MK/var/log" \
             "$MK/root" "$MK/tmp" "$MK/usr/local/bin" "$MK/var/lib" "$MK/opt"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "x86_64" > "$HS/host_arch"
    echo "$MOCK_VERSION" > "$HS/mock_version"
    echo "$ASSET_SHA" > "$HS/asset_sha"
    echo "200" > "$HS/nextid"
    rm -f "$HS/user_created" "$HS/opentodo_active" "$HS/nginx_active"
    unseed_inner_tools
}

ENV_PATH="$MK/etc/opentodo/opentodo.env"
UNIT_PATH="$MK/etc/systemd/system/opentodo.service"
NGINX_SITE="$MK/etc/nginx/sites-available/opentodo.conf"
NGINX_LINK="$MK/etc/nginx/sites-enabled/opentodo.conf"
CERT_PATH="$MK/etc/ssl/opentodo/opentodo.crt"
KEY_PATH="$MK/etc/ssl/opentodo/opentodo.key"
BIN_PATH="$MK/usr/local/bin/opentodo"

seed_ct() { # laufender CT mit bestehender OpenTodo-Installation
    reset_state
    echo "200 running opentodo" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "opentodo" > "$HS/ct_200.hostname"
    cat > "$HS/ct_200.create" <<'EOF'
TEMPLATE=local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst
ARGS=--hostname opentodo --cores 1 --memory 512 --swap 512 --rootfs local-lvm:4 --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --features nesting=1,keyctl=1 --onboot 1 --start 1 --description OpenTodo
EOF
    mkdir -p "$MK/etc/opentodo" "$MK/etc/systemd/system" "$MK/usr/local/bin" \
             "$MK/var/lib/opentodo" "$MK/var/log" "$MK/root"
    seed_inner_tools
    touch "$HS/user_created" "$HS/opentodo_active" "$HS/template_downloaded"
    touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
    cat > "$ENV_PATH" <<'EOF'
# OpenTodo – Seed
OPENTODO_DATA_DIR=/var/lib/opentodo
OPENTODO_ADDR=0.0.0.0:8080
OPENTODO_SETUP_TOKEN=seedtoken1234567890abcdef
EOF
    chmod 600 "$ENV_PATH"
    cat > "$UNIT_PATH" <<'EOF'
[Unit]
Description=OpenTodo - seed
EOF
    cat > "$BIN_PATH" <<'EOF'
#!/bin/sh
echo "opentodo old"
EOF
    chmod 755 "$BIN_PATH"
}

# ── Runner ──────────────────────────────────────────────────────────────────
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%b' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    local arg="$1"
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "$arg" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}

echo "════════════════════════════════════════════════════════════"
echo " 🧪 OpenTodo-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "OpenTodo-Installer für Proxmox VE"
assert_out "--update"
assert_out "--uninstall"
assert_out "--status"
assert_out "--https"
assert_out "--setup-token"
assert_out "--non-interactive"

t "Unbekannte Option"
reset_state
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "Option ohne Wert"
reset_state
ec=$(run_installer --id); assert_exit 1 "$ec"
assert_out "Option --id braucht einen Wert"

t "Ungültiger Port"
reset_state
ec=$(run_installer --non-interactive --port abc); assert_exit 1 "$ec"
assert_out "--port muss zwischen 1 und 65535"

t "Ungültige CPU/RAM/Disk-Werte"
reset_state
ec=$(run_installer --non-interactive --cores 0); assert_exit 1 "$ec"
assert_out "--cores muss eine Zahl zwischen 1 und 64"
ec=$(run_installer --non-interactive --memory 64); assert_exit 1 "$ec"
assert_out "--memory muss zwischen 128 und 65536 MB"
ec=$(run_installer --non-interactive --rootfs 0); assert_exit 1 "$ec"
assert_out "--rootfs muss zwischen 1 und 1024 GB"

t "Ungültige URL / http mit --https"
reset_state
ec=$(run_installer --non-interactive --url ftp://foo); assert_exit 1 "$ec"
assert_out "muss mit http:// oder https:// beginnen"
ec=$(run_installer --non-interactive --https --url http://foo.example); assert_exit 1 "$ec"
assert_out "--https erwartet eine https-URL"

t "Setup-Token zu kurz / Widerspruch"
reset_state
ec=$(run_installer --non-interactive --setup-token kurz); assert_exit 1 "$ec"
assert_out "mindestens 16 Zeichen"
ec=$(run_installer --non-interactive --no-setup-token --setup-token 0123456789abcdef); assert_exit 1 "$ec"
assert_out "schließen sich aus"

t "Ungültige Version"
reset_state
ec=$(run_installer --non-interactive --version foo); assert_exit 1 "$ec"
assert_out "--version"

t "Statische IP ohne Gateway / Gateway ohne IP"
reset_state
ec=$(run_installer --non-interactive --ip 192.168.1.50/24); assert_exit 1 "$ec"
assert_out "--ip erfordert auch --gateway"
ec=$(run_installer --non-interactive --gateway 192.168.1.1); assert_exit 1 "$ec"
assert_out "--gateway wurde ohne --ip angegeben"
ec=$(run_installer --non-interactive --ip 999.1.1.1/24 --gateway 192.168.1.1); assert_exit 1 "$ec"
assert_out "keine gültige IPv4-CIDR"

t "Mehrere Aktionen"
reset_state
ec=$(run_installer --update --uninstall); assert_exit 1 "$ec"
assert_out "nur eine Aktion"

t "CTID nicht numerisch"
reset_state
ec=$(run_installer --non-interactive --id abc); assert_exit 1 "$ec"
assert_out "CTID muss numerisch sein"

t "Belegte CTID"
reset_state
seed_ct
ec=$(run_installer --non-interactive --id 200); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_no_calls "pct create"

# ════════════════ B. Installation (HTTP, Defaults) ════════════════
t "Installation Defaults (HTTP)"
reset_state
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "OpenTodo – Proxmox-Installer"
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool)"
assert_out "Template: local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
assert_out "Aktuelle Upstream-Version: v1.22.2"
assert_out "SHA256 verifiziert"
assert_out "OpenTodo läuft (Healthcheck /healthz)"
assert_out "Service opentodo ist aktiv"
assert_out "Web-UI antwortet (http://10.120.5.42:8080/healthz)"
assert_out "OpenTodo v1.22.2 ist bereit!"
assert_out "http://10.120.5.42:8080"
assert_out "Setup-Token  : "
assert_oregex "Setup-Token  : .*[0-9a-f]{32}"
assert_out "Root-PW      : "
assert_fcontains "$HS/ct_200.create" "hostname opentodo"
assert_fcontains "$HS/ct_200.create" "--cores 1"
assert_fcontains "$HS/ct_200.create" "--memory 512"
assert_fcontains "$HS/ct_200.create" "--swap 512"
assert_fcontains "$HS/ct_200.create" "--rootfs local-lvm:4"
assert_fcontains "$HS/ct_200.create" "--net0 name=eth0,bridge=vmbr0,ip=dhcp"
assert_fcontains "$HS/ct_200.create" "--unprivileged 1"
assert_fcontains "$HS/ct_200.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "--onboot 1"
assert_fcontains "$HS/ct_200.create" "--start 1"
assert_fcontains "$HS/ct_200.create" "--description OpenTodo"
assert_fcontains "$HS/ct_200.create" "--password"
assert_calls 1 "pveam download local debian-13-standard_13.2-1_amd64.tar.zst"
assert_calls 1 "releases/download/v1.22.2/opentodo-linux-amd64"
assert_calls 1 "releases/download/v1.22.2/SHA256SUMS"
assert_calls 1 "http://10.120.5.42:8080/healthz"
assert_calls 1 "useradd --system --home-dir"
assert_calls 1 "systemctl restart opentodo"
assert_file "$ENV_PATH"
assert_fcontains "$ENV_PATH" "OPENTODO_DATA_DIR=$MK/var/lib/opentodo"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:8080"
assert_fregex "$ENV_PATH" "^OPENTODO_SETUP_TOKEN=[0-9a-f]{32}$"
assert_no_fcontains "$ENV_PATH" "OPENTODO_BASE_URL"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "User=opentodo"
assert_fcontains "$UNIT_PATH" "EnvironmentFile=$MK/etc/opentodo/opentodo.env"
assert_fcontains "$UNIT_PATH" "ExecStart=$MK/usr/local/bin/opentodo"
assert_fcontains "$UNIT_PATH" "Restart=on-failure"
assert_fcontains "$UNIT_PATH" "ProtectSystem=strict"
assert_fcontains "$UNIT_PATH" "ReadWritePaths=$MK/var/lib/opentodo"
assert_file "$BIN_PATH"
assert_fcontains "$BIN_PATH" "opentodo stub"
[[ -x "$BIN_PATH" ]] && pass "Binary ist ausführbar" || fail "Binary nicht ausführbar"
assert_no_file "$NGINX_SITE"

# ════════════════ C. Installation mit expliziten Flags ════════════════
t "Installation mit Flags (ID, Port, URL, Token, Version, statische IP)"
reset_state
ec=$(run_installer --non-interactive --id 205 --hostname mytodo --cores 2 --memory 2048 \
    --swap 1024 --rootfs 8 --port 9090 --url https://todo.example.com/ \
    --setup-token my0123456789abcdefTOKEN --version v1.21.0 \
    --ip 10.0.0.5/24 --gateway 10.0.0.1 --password secretpw); assert_exit 0 "$ec"
assert_out "Version (gepinnt): v1.21.0"
assert_no_out "Aktuelle Upstream-Version"
assert_calls 1 "releases/download/v1.21.0/opentodo-linux-amd64"
assert_fcontains "$HS/ct_205.create" "hostname mytodo"
assert_fcontains "$HS/ct_205.create" "--cores 2"
assert_fcontains "$HS/ct_205.create" "--memory 2048"
assert_fcontains "$HS/ct_205.create" "--swap 1024"
assert_fcontains "$HS/ct_205.create" "--rootfs local-lvm:8"
assert_fcontains "$HS/ct_205.create" "ip=10.0.0.5/24,gw=10.0.0.1"
assert_fcontains "$HS/ct_205.create" "--nameserver"
assert_fcontains "$HS/ct_205.create" "--password secretpw"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:9090"
assert_fcontains "$ENV_PATH" "OPENTODO_BASE_URL=https://todo.example.com"
assert_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN=my0123456789abcdefTOKEN"
assert_out "http://10.120.5.42:9090"
assert_out "Base-URL     : https://todo.example.com"
assert_out "Setup-Token  : my0123456789abcdefTOKEN"
assert_out "Root-PW      : secretpw"

t "Installation mit --key=value-Syntax"
reset_state
ec=$(run_installer --non-interactive --ctid=206 --port=9100 --memory=1024); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_206.create" "--memory 1024"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:9100"

# ════════════════ D. HTTPS (nginx, selbstsigniert) ════════════════
t "Installation mit --https und --url"
reset_state
ec=$(run_installer --non-interactive --https --url https://todo.home.arpa); assert_exit 0 "$ec"
assert_out "nginx mit TLS aktiviert"
assert_out "HTTPS        : nginx + selbstsigniertes Zertifikat"
assert_out "https://10.120.5.42"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=127.0.0.1:8080"
assert_fcontains "$ENV_PATH" "OPENTODO_BASE_URL=https://todo.home.arpa"
assert_file "$NGINX_SITE"
assert_fcontains "$NGINX_SITE" "proxy_pass http://127.0.0.1:8080;"
assert_fcontains "$NGINX_SITE" "proxy_buffering off;"
assert_fcontains "$NGINX_SITE" "proxy_http_version 1.1;"
assert_fcontains "$NGINX_SITE" "proxy_set_header Host \$http_host;"
assert_fcontains "$NGINX_SITE" "client_max_body_size 50m;"
assert_fcontains "$NGINX_SITE" "listen 443 ssl http2"
assert_fcontains "$NGINX_SITE" "ssl_certificate     $CERT_PATH;"
assert_file "$NGINX_LINK"
assert_file "$CERT_PATH"
assert_file "$KEY_PATH"
assert_calls 1 "apt-get install -y -qq nginx openssl"
assert_calls 1 "systemctl restart nginx"
assert_calls 1 "curl -fsS -k --max-time 5 https://10.120.5.42/healthz"
if openssl x509 -in "$CERT_PATH" -noout -text 2>/dev/null | grep -q "DNS:todo.home.arpa"; then
    pass "Zertifikat enthält SAN DNS:todo.home.arpa"
else
    fail "Zertifikat enthält SAN DNS:todo.home.arpa nicht"
fi
if openssl x509 -in "$CERT_PATH" -noout -text 2>/dev/null | grep -q "IP Address:10.120.5.42"; then
    pass "Zertifikat enthält SAN IP:10.120.5.42"
else
    fail "Zertifikat enthält SAN IP:10.120.5.42 nicht"
fi

t "Installation mit --https ohne --url"
reset_state
ec=$(run_installer --non-interactive --https --ctid=207); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=127.0.0.1:8080"
assert_fcontains "$ENV_PATH" "OPENTODO_BASE_URL=https://10.120.5.42"
assert_file "$CERT_PATH"
assert_out "https://10.120.5.42"

# ════════════════ E. Setup-Token-Optionen ════════════════
t "Installation mit --no-setup-token"
reset_state
ec=$(run_installer --non-interactive --no-setup-token); assert_exit 0 "$ec"
assert_no_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN"
assert_out "erster Besucher wird Owner (--no-setup-token)"

# ════════════════ F. Version / Architektur / Checksumme ════════════════
t "API-Fehler → Fallback-Version"
reset_state
touch "$HS/version_api_fail"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "nutze Fallback v1.22.1"
assert_calls 1 "releases/download/v1.22.1/opentodo-linux-amd64"

t "ARM64-Architektur"
reset_state
echo "aarch64" > "$HS/host_arch"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Template: local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst"
assert_calls 1 "pveam download local debian-13-standard_13.6-1_arm64.tar.zst"
assert_calls 1 "releases/download/v1.22.2/opentodo-linux-arm64"

t "SHA256-Mismatch bricht ab"
reset_state
touch "$HS/checksum_mismatch"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "SHA256-Mismatch"
assert_out "Phase     : Setup im Container"
assert_out "FEHLER"
assert_no_calls "systemctl restart opentodo"

t "Download-Fehler bricht ab"
reset_state
touch "$HS/download_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Download fehlgeschlagen"
assert_out "FEHLER"

# ════════════════ G. Storage / SSH-Key ════════════════
t "Storage explizit (--storage local)"
reset_state
ec=$(run_installer --non-interactive --storage local); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "--rootfs local:4"

t "SSH-Key per Datei"
reset_state
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAImock test@mock\n' > "$MK/root/key.pub"
ec=$(run_installer --non-interactive --sshkey "$MK/root/key.pub"); assert_exit 0 "$ec"
assert_calls 1 "--ssh-public-keys $MK/root/key.pub"

t "Unbekannter Storage"
reset_state
ec=$(run_installer --non-interactive --storage gibtsnicht); assert_exit 1 "$ec"
assert_out "existiert nicht oder unterstützt kein rootdir"

# ════════════════ H. Interaktive Abfragen ════════════════
t "Interaktive Installation (stdin-Antworten)"
reset_state
ec=$(run_installer_stdin '207\n2\n1024\n6\nj\n\n\n'); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_207.create" "hostname opentodo"
assert_fcontains "$HS/ct_207.create" "--cores 2"
assert_fcontains "$HS/ct_207.create" "--memory 1024"
assert_fcontains "$HS/ct_207.create" "--rootfs local-lvm:6"
assert_fcontains "$HS/ct_207.create" "--unprivileged 1"
assert_out "OpenTodo v1.22.2 ist bereit!"

# ════════════════ I. Status ════════════════
t "Status ohne Container"
reset_state
ec=$(run_installer --status --non-interactive); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'opentodo' gefunden"

t "Status (seeded)"
reset_state
seed_ct
ec=$(run_installer --status --non-interactive); assert_exit 0 "$ec"
assert_out "Status OpenTodo – Installer v1.0.0"
assert_out "Container : 200 (opentodo) – running"
assert_out "Service   : active"
assert_out "Version   : opentodo old"
assert_out "URL       : http://10.120.5.42:8080"

t "Status (gestoppt)"
reset_state
seed_ct
echo "stopped" > "$HS/ct_200.status"
sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --status --non-interactive); assert_exit 0 "$ec"
assert_out "Container : 200 (opentodo) – stopped"
assert_out "Service   : (Container gestoppt)"

t "bash -c-Muster (--status als \$0)"
reset_state
seed_ct
ec=$(run_installer_bash_c "--status"); assert_exit 0 "$ec"
assert_out "Status OpenTodo"

# ════════════════ J. Update ════════════════
t "Update (Binary + Service, env bleibt)"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive); assert_exit 0 "$ec"
assert_out "Aktuelle Upstream-Version: v1.22.2"
assert_out "Update abgeschlossen"
assert_out "Service opentodo ist aktiv"
assert_out "Web-UI antwortet (http://10.120.5.42:8080/healthz)"
assert_calls 1 "releases/download/v1.22.2/opentodo-linux-amd64"
assert_no_calls "pct create"
assert_fcontains "$BIN_PATH" "opentodo stub"
assert_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN=seedtoken1234567890abcdef"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:8080"
assert_no_fcontains "$ENV_PATH" "OPENTODO_BASE_URL"
assert_fcontains "$UNIT_PATH" "ExecStart=$MK/usr/local/bin/opentodo"

t "Update startet gestoppten CT"
reset_state
seed_ct
echo "stopped" > "$HS/ct_200.status"
sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update --non-interactive); assert_exit 0 "$ec"
assert_out "Starte Container 200"
assert_calls 1 "pct start 200"

t "Update mit --https aktivieren"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --https); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=127.0.0.1:8080"
assert_fcontains "$ENV_PATH" "OPENTODO_BASE_URL=https://10.120.5.42"
assert_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN=seedtoken1234567890abcdef"
assert_calls 1 "systemctl restart nginx"
assert_calls 1 "curl -fsS -k --max-time 5 https://10.120.5.42/healthz"
assert_out "HTTPS        : nginx + selbstsigniertes Zertifikat"
assert_out "https://10.120.5.42"

t "Update mit --http deaktiviert TLS wieder"
ec=$(run_installer --update --non-interactive --http); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:8080"
assert_no_fcontains "$ENV_PATH" "OPENTODO_BASE_URL"
assert_no_file "$NGINX_LINK"
assert_out "nginx-TLS deaktiviert"
assert_out "http://10.120.5.42:8080"

t "Update mit --url und --version"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --url https://new.example.com --version v1.21.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_BASE_URL=https://new.example.com"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:8080"
assert_calls 1 "releases/download/v1.21.0/opentodo-linux-amd64"
assert_out "Base-URL     : https://new.example.com"

t "Update mit --no-setup-token entfernt Token"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --no-setup-token); assert_exit 0 "$ec"
assert_no_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN"

t "Update mit neuem --setup-token"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --setup-token 9999999999999999new); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_SETUP_TOKEN=9999999999999999new"

t "Update behält Custom-Port bei"
reset_state
seed_ct
sed -i 's/^OPENTODO_ADDR=.*/OPENTODO_ADDR=0.0.0.0:9090/' "$ENV_PATH"
ec=$(run_installer --update --non-interactive); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "OPENTODO_ADDR=0.0.0.0:9090"
assert_calls 1 "http://10.120.5.42:9090/healthz"
assert_out "http://10.120.5.42:9090"

t "Update verweigert Port-Wechsel"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --port 9999); assert_exit 1 "$ec"
assert_out "Port-Änderung wird von --update nicht unterstützt"

t "Update ohne Container"
reset_state
ec=$(run_installer --update --non-interactive); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'opentodo' gefunden"

t "Update mit --id findet CT"
reset_state
seed_ct
ec=$(run_installer --update --non-interactive --id 200); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"

# ════════════════ K. Uninstall ════════════════
t "Uninstall (non-interactive)"
reset_state
seed_ct
ec=$(run_installer --uninstall --non-interactive); assert_exit 0 "$ec"
assert_out "wurde gelöscht"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
if grep -qF "200" "$HS/ct_list"; then fail "CT 200 noch in ct_list"; else pass "CT 200 aus ct_list entfernt"; fi

t "Uninstall ohne Container"
reset_state
ec=$(run_installer --uninstall --non-interactive); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'opentodo' gefunden"

# ════════════════ L. Fehlerkette & Diagnose ════════════════
t "Healthcheck-Fehler im Container zeigt Fehlerkette"
reset_state
touch "$HS/fail_health"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "OpenTodo antwortet nicht auf http://127.0.0.1:8080/healthz"
assert_out "Setup-Fehler"
assert_out "FEHLER"
assert_out "Phase     : Setup im Container"

t "Service-Start-Fehler zeigt Fehlerkette"
reset_state
touch "$HS/fail_service"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "FEHLER"
assert_out "Phase     : Setup im Container"

t "Host-Healthcheck-Fehler zeigt Verifikations-Diagnose"
reset_state
touch "$HS/host_curl_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nicht (http://10.120.5.42:8080/healthz)"
assert_out "Installation unvollständig"
assert_out "Phase     : Verifikation"
assert_out "FEHLER"

t "nginx-Konfigtest-Fehler bricht ab"
reset_state
touch "$HS/fail_nginx_test"
ec=$(run_installer --non-interactive --https); assert_exit 1 "$ec"
assert_out "nginx-Konfiguration ist ungültig"
assert_out "FEHLER"

t "DNS-Fehler im Container bricht mit Hinweis ab"
reset_state
touch "$HS/dns_fail"
ec=$(run_installer --non-interactive); assert_exit 1 "$ec"
assert_out "Kein DNS im Container"
assert_out "FEHLER"

t "Kein Thin-Pool → Fallback auf dir mit Warnung"
reset_state
touch "$HS/no_thin"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Kein Thin-Pool verfügbar – nutze 'local'"
assert_fcontains "$HS/ct_200.create" "--rootfs local:4"

t "--debug setzt Trace"
reset_state
seed_ct
ec=$(run_installer --status --non-interactive --debug); assert_exit 0 "$ec"
if grep -qF "+ " "$CUR_DIR/out.log"; then pass "Bash-Trace vorhanden"; else fail "Bash-Trace fehlt"; fi

echo
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
