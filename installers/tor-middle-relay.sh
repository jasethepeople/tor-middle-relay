#!/usr/bin/env bash
set -Eeuo pipefail

APP="local-server-toolkit-tor-middle-relay"
STATE_DIR="/var/lib/${APP}"
TORRC="/etc/tor/torrc"
SOURCE_FILE="/etc/apt/sources.list.d/${APP}.sources"
KEYRING="/usr/share/keyrings/deb.torproject.org-keyring.gpg"
UPDATES_FILE="/etc/apt/apt.conf.d/52${APP}"
BEGIN_MARKER="# BEGIN ${APP}"
END_MARKER="# END ${APP}"
KEY_FINGERPRINT="A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89"
ORIGINAL_ARGS=("$@")

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

validate_values() {
    local nickname="$1" contact="$2" port="$3" rate="$4" burst="$5" monthly="$6"
    [[ "$nickname" =~ ^[A-Za-z0-9]{1,19}$ ]] || fail "Nickname must be 1–19 ASCII letters or numbers."
    [[ "$contact" =~ ^[A-Za-z0-9._+@-]{3,254}$ && "$contact" == *@*.* ]] || fail "Enter a valid public contact email using letters, numbers, and . _ + @ -."
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || fail "ORPort must be a TCP port from 1 to 65535."
    [[ "$rate" =~ ^[0-9]{1,4}$ ]] && ((10#$rate >= 1 && 10#$rate <= 1000)) || fail "Rate must be 1–1000 MB/s."
    [[ "$burst" =~ ^[0-9]{1,4}$ ]] && ((10#$burst >= 1 && 10#$burst <= 1000)) || fail "Burst must be 1–1000 MB."
    [[ "$monthly" =~ ^[0-9]{1,6}$ ]] && ((10#$monthly >= 1 && 10#$monthly <= 100000)) || fail "Monthly cap must be 1–100000 GB per direction."
    ((10#$burst >= 10#$rate)) || fail "Burst bandwidth must be at least the average relay rate."
}

render_config() {
    local nickname="$1" contact="$2" port="$3" rate="$4" burst="$5" monthly="$6"
    validate_values "$nickname" "$contact" "$port" "$rate" "$burst" "$monthly"
    cat <<CONFIG
${BEGIN_MARKER}
Nickname ${nickname}
ContactInfo ${contact}
ORPort ${port}
ExitRelay 0
ExitPolicy reject *:*
SocksPort 0
RelayBandwidthRate ${rate} MB
RelayBandwidthBurst ${burst} MB
AccountingMax ${monthly} GB
AccountingStart month 1 00:00
${END_MARKER}
CONFIG
}

read_value() {
    local prompt="$1" default="$2" value
    [[ -t 0 ]] || fail "${prompt} is required in a terminal."
    read -r -p "${prompt} [${default}]: " value
    printf '%s' "${value:-$default}"
}

prompt_public_warning() {
    printf '%s\n' \
        "This configures a public Tor middle relay. The relay IP and nickname are listed in Tor's public directory." \
        "Your contact email will be public. Some hosting providers prohibit Tor relays; some websites block Tor IPs." \
        "It is explicitly not an exit relay: ExitRelay 0, reject-all ExitPolicy, and SocksPort 0 are mandatory."
    [[ -t 0 ]] || fail "Interactive confirmation is required. Run this installer from a terminal."
    local answer
    read -r -p "Type PUBLIC-TOR-RELAY to confirm your provider permits this and you accept the disclosures: " answer
    [[ "$answer" == "PUBLIC-TOR-RELAY" ]] || fail "Installation cancelled; no relay was configured."
}

active_directive() {
    local option="$1" file
    [[ -d /etc/tor ]] || return 1
    while IFS= read -r -d '' file; do
        if python3 - "$file" "$option" <<'PY'
import sys
path, wanted = sys.argv[1], sys.argv[2].casefold()
try:
    rows = open(path, encoding="utf-8", errors="replace").read().splitlines()
except OSError:
    raise SystemExit(1)
for row in rows:
    value = row.lstrip()
    if not value or value.startswith("#"):
        continue
    name = value.split(None, 1)[0].split("=", 1)[0].casefold()
    if name == wanted:
        raise SystemExit(0)
raise SystemExit(1)
PY
        then
            return 0
        fi
    done < <(find /etc/tor -type f \( -name torrc -o -name '*.conf' \) -print0 2>/dev/null)
    return 1
}

check_fresh_host() {
    if active_directive HiddenServiceDir || active_directive HiddenServicePort; then
        fail "An active onion-service directive was found. This installer will not touch a server hosting an onion service."
    fi
    if find /var/lib/tor -type f \( -name hostname -o -name hs_ed25519_secret_key \) -print -quit 2>/dev/null | grep -q .; then
        fail "Tor onion-service identity files already exist under /var/lib/tor. Nothing was changed."
    fi
    if dpkg-query -W -f='${Status}' tor 2>/dev/null | grep -q 'install ok installed'; then
        fail "Tor is already installed. Review its current configuration manually; nothing was changed."
    fi
    if systemctl is-active --quiet tor.service 2>/dev/null || systemctl is-active --quiet tor@default.service 2>/dev/null; then
        fail "A Tor service is already active. Nothing was changed."
    fi
    [[ ! -e "$STATE_DIR/state" ]] || fail "A managed relay state already exists. Run status or uninstall."
}

prepare_repository() {
    . /etc/os-release
    local codename="${VERSION_CODENAME:-}" key_tmp fingerprint
    [[ -n "$codename" ]] || fail "Could not determine the OS codename."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg
    key_tmp="$(mktemp)"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        "https://deb.torproject.org/torproject.org/${KEY_FINGERPRINT}.asc" -o "$key_tmp"
    fingerprint="$(gpg --batch --show-keys --with-colons "$key_tmp" | awk -F: '$1 == "fpr" {print toupper($10); exit}')"
    [[ "$fingerprint" == "$KEY_FINGERPRINT" ]] || fail "Tor Project signing-key fingerprint mismatch. Refusing installation."
    if [[ -e "$KEYRING" ]]; then
        fingerprint="$(gpg --batch --show-keys --with-colons "$KEYRING" | awk -F: '$1 == "fpr" {print toupper($10); exit}')"
        [[ "$fingerprint" == "$KEY_FINGERPRINT" ]] || fail "An existing Tor signing keyring differs. It was not replaced."
    else
        gpg --batch --dearmor --output "${key_tmp}.gpg" "$key_tmp"
        install -D -m 0644 "${key_tmp}.gpg" "$KEYRING"
        rm -f -- "${key_tmp}.gpg"
    fi
    rm -f -- "$key_tmp"
    [[ ! -e "$SOURCE_FILE" ]] || fail "${SOURCE_FILE} already exists. Nothing was overwritten."
    cat > "$SOURCE_FILE" <<SOURCE
# managed-by ${APP}
Types: deb
URIs: https://deb.torproject.org/torproject.org/
Suites: ${codename}
Components: main
Signed-By: ${KEYRING}
SOURCE
    chmod 0644 "$SOURCE_FILE"
    apt-get update
    apt-cache policy tor | grep -Fq 'deb.torproject.org/torproject.org' || fail "APT did not offer Tor from the official Tor Project repository."
    DEBIAN_FRONTEND=noninteractive apt-get install -y tor deb.torproject.org-keyring unattended-upgrades apt-listchanges
}

configure_updates() {
    . /etc/os-release
    [[ ! -e "$UPDATES_FILE" ]] || fail "${UPDATES_FILE} already exists. Nothing was overwritten."
    {
        printf '# managed-by %s\n' "$APP"
        if [[ "$ID" == debian ]]; then
            cat <<'DEBIAN'
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename},label=Debian-Security";
    "origin=TorProject";
};
DEBIAN
        else
            cat <<'UBUNTU'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "TorProject:${distro_codename}";
};
UBUNTU
        fi
        cat <<'COMMON'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::AutocleanInterval "5";
APT::Periodic::Unattended-Upgrade "1";
COMMON
    } > "$UPDATES_FILE"
    chmod 0644 "$UPDATES_FILE"
}

prepare_torrc() {
    local nickname="$1" contact="$2" port="$3" rate="$4" burst="$5" monthly="$6" file
    [[ -f "$TORRC" ]] || fail "The official Tor package did not create ${TORRC}."
    mkdir -p -m 0700 "$STATE_DIR"
    [[ ! -e "$STATE_DIR/torrc.original" ]] || fail "A saved torrc already exists. No file was replaced."
    cp -a -- "$TORRC" "$STATE_DIR/torrc.original"
    for file in HiddenServiceDir HiddenServicePort ORPort DirPort ExitPolicy ExitRelay BridgeRelay ControlPort; do
        if active_directive "$file"; then
            cp -a -- "$STATE_DIR/torrc.original" "$TORRC"
            fail "An active onion-service, relay, exit, or control directive was found in torrc. The original file was restored."
        fi
    done
    python3 - "$TORRC" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
out = []
for line in lines:
    stripped = line.lstrip()
    if stripped and not stripped.startswith("#") and stripped.split(None, 1)[0].split("=", 1)[0].casefold() == "socksport":
        out.append("# disabled-by-local-server-toolkit-tor-middle-relay: " + line)
    else:
        out.append(line)
path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
    if grep -qF "$BEGIN_MARKER" "$TORRC" || grep -qF "$END_MARKER" "$TORRC"; then
        cp -a -- "$STATE_DIR/torrc.original" "$TORRC"
        fail "Managed markers already exist without matching state. The original torrc was restored."
    fi
    render_config "$nickname" "$contact" "$port" "$rate" "$burst" "$monthly" >> "$TORRC"
    chmod 0644 "$TORRC"
    tor --verify-config -f "$TORRC" || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Tor rejected this config; original torrc was restored."; }
    local dump
    dump="$(tor --dump-config short -f "$TORRC" 2>/dev/null)" || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Tor could not read the effective config; original torrc was restored."; }
    grep -Fxq 'ExitRelay 0' <<< "$dump" || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Effective config is not explicitly non-exit."; }
    grep -Fxq 'ExitPolicy reject *:*' <<< "$dump" || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Effective config does not reject all exits."; }
    grep -Fxq 'SocksPort 0' <<< "$dump" || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Effective config does not disable SOCKS."; }
    [[ "$(grep -c '^ORPort ' <<< "$dump")" -eq 1 ]] || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Effective config has an unexpected ORPort count."; }
    [[ "$(grep -c '^ExitPolicy ' <<< "$dump")" -eq 1 ]] || { cp -a -- "$STATE_DIR/torrc.original" "$TORRC"; fail "Effective config has an unexpected exit-policy count."; }
    sha256sum "$TORRC" | awk '{print $1}' > "$STATE_DIR/torrc-installed.sha256"
    chmod 0600 "$STATE_DIR/torrc-installed.sha256"
}

ask_ufw_consent() {
    local port="$1" explicitly_requested="$2" answer
    UFW_ADDED=false
    if ! command -v ufw >/dev/null 2>&1 || ! ufw status 2>/dev/null | grep -q '^Status: active'; then
        printf 'UFW is not active. No firewall rule was changed; permit only TCP %s at your provider firewall if needed.\n' "$port"
        return
    fi
    if ufw status numbered | grep -Eq "${port}/tcp[[:space:]]+ALLOW"; then
        printf 'UFW already has an allow rule for TCP %s; it was left unchanged.\n' "$port"
        return
    fi
    [[ "$explicitly_requested" == true ]] || { printf '%s\n' "No UFW rule was added. The relay may be unreachable until TCP ${port} is allowed."; return; }
    read -r -p "Add only an inbound TCP ${port} UFW rule? Type OPEN-ONLY-${port}: " answer
    if [[ "$answer" == "OPEN-ONLY-${port}" ]]; then
        ufw allow "${port}/tcp" comment "$APP"
        UFW_ADDED=true
    else
        printf '%s\n' "No UFW rule was added."
    fi
}

remove_ufw_rule() {
    command -v ufw >/dev/null 2>&1 || return 0
    ufw status 2>/dev/null | grep -q '^Status: active' || return 0
    local indices index
    indices="$(ufw status numbered | sed -n "/${APP}/s/^[[:space:]]*\[\([0-9][0-9]*\)\].*/\1/p" | sort -rn)"
    while IFS= read -r index; do
        [[ -n "$index" ]] && ufw --force delete "$index"
    done <<< "$indices"
}

verify_effective_config() {
    local dump
    tor --verify-config -f "$TORRC"
    dump="$(tor --dump-config short -f "$TORRC" 2>/dev/null)" || fail "Tor effective configuration is unavailable."
    grep -Fxq 'ExitRelay 0' <<< "$dump" || fail "Effective config is not explicitly non-exit."
    grep -Fxq 'ExitPolicy reject *:*' <<< "$dump" || fail "Effective config does not reject all exits."
    grep -Fxq 'SocksPort 0' <<< "$dump" || fail "Effective config exposes a local SOCKS proxy."
    [[ "$(grep -c '^ORPort ' <<< "$dump")" -eq 1 ]] || fail "Unexpected ORPort count."
    [[ "$(grep -c '^ExitPolicy ' <<< "$dump")" -eq 1 ]] || fail "Unexpected exit-policy count."
}

show_reachability() {
    local logs
    logs="$(journalctl -u tor@default.service --no-pager -n 250 2>/dev/null || true)"
    if grep -Fq 'Self-testing indicates your ORPort is reachable from the outside' <<< "$logs"; then
        printf '%s\n' "Tor reports the ORPort is reachable from outside."
    else
        printf '%s\n' "External reachability could not be confirmed locally. Check the host firewall, provider firewall, NAT, and Tor journal after the self-test."
    fi
}

status() {
    [[ -f "$STATE_DIR/state" ]] || fail "No managed Tor middle relay was found."
    . "$STATE_DIR/state"
    printf 'Nickname: %s\nPublic contact: %s\nInbound TCP ORPort: %s\n' "$nickname" "$contact" "$port"
    systemctl --no-pager --full status tor@default.service 2>/dev/null | sed -n '1,9p' || true
    verify_effective_config
    show_reachability
}

install_relay() {
    local nickname="${NICKNAME:-}" contact="${CONTACT:-}" port="${PORT:-}" rate="${RATE:-}" burst="${BURST:-}" monthly="${MONTHLY:-}" ufw_requested="${OPEN_UFW:-false}" was_active=false
    . /etc/os-release
    case "$ID" in
        debian) dpkg --compare-versions "${VERSION_ID%%.*}" ge 12 || fail "Debian 12 or newer is required." ;;
        ubuntu) dpkg --compare-versions "${VERSION_ID%%.*}" ge 22 || fail "Ubuntu 22.04 or newer is required." ;;
        *) fail "This installer supports Debian 12+ and Ubuntu 22.04+ only." ;;
    esac
    case "$(dpkg --print-architecture)" in amd64|arm64) ;; *) fail "The official Tor repository supports amd64 and arm64 only." ;; esac
    command -v systemctl >/dev/null 2>&1 || fail "A systemd-based Debian or Ubuntu server is required."
    check_fresh_host
    nickname="${nickname:-$(read_value 'Public Tor nickname' 'LocalSrvToolkit')}"
    contact="${contact:-$(read_value 'Public contact email' '')}"
    port="${port:-$(read_value 'Inbound TCP ORPort' '443')}"
    rate="${rate:-$(read_value 'Average bandwidth in MB/s' '5')}"
    burst="${burst:-$(read_value 'Burst limit in MB' '10')}"
    monthly="${monthly:-$(read_value 'Monthly cap in GB per direction' '100')}"
    validate_values "$nickname" "$contact" "$port" "$rate" "$burst" "$monthly"
    if ss -ltnH "sport = :${port}" 2>/dev/null | grep -q .; then
        fail "TCP port ${port} is already in use. Choose another ORPort; no relay config was changed."
    fi
    prompt_public_warning
    if [[ "$ufw_requested" == true ]]; then
        [[ -t 0 ]] || fail "UFW changes require interactive confirmation."
    fi
    prepare_repository
    configure_updates
    if ! prepare_torrc "$nickname" "$contact" "$port" "$rate" "$burst" "$monthly"; then
        rm -rf -- "$STATE_DIR"
        fail "Tor configuration failed; the original configuration was restored. Installed packages and repository were left in place."
    fi
    ask_ufw_consent "$port" "$ufw_requested"
    install -d -m 0700 "$STATE_DIR"
    printf 'nickname=%q\ncontact=%q\nport=%q\nufw_added=%q\nwas_active=%q\n' \
        "$nickname" "$contact" "$port" "$UFW_ADDED" "$was_active" > "$STATE_DIR/state"
    chmod 0600 "$STATE_DIR/state"
    if ! systemctl enable --now tor@default.service; then
        fail "Tor did not start. The verified configuration and packages were preserved for inspection."
    fi
    verify_effective_config
    status
}

uninstall_relay() {
    [[ -f "$STATE_DIR/state" && -f "$STATE_DIR/torrc.original" && -f "$STATE_DIR/torrc-installed.sha256" ]] || fail "Managed state is incomplete. Nothing was removed."
    . "$STATE_DIR/state"
    local current
    current="$(sha256sum "$TORRC" | awk '{print $1}')"
    [[ "$current" == "$(cat "$STATE_DIR/torrc-installed.sha256")" ]] || fail "torrc changed after installation; all files were preserved for manual review."
    cp -a -- "$STATE_DIR/torrc.original" "$TORRC"
    if [[ -f "$UPDATES_FILE" ]] && grep -qF "managed-by ${APP}" "$UPDATES_FILE"; then rm -f -- "$UPDATES_FILE"; fi
    if [[ -f "$SOURCE_FILE" ]] && grep -qF "managed-by ${APP}" "$SOURCE_FILE"; then rm -f -- "$SOURCE_FILE"; fi
    if [[ "$ufw_added" == true ]]; then remove_ufw_rule; fi
    if [[ "$was_active" != true ]]; then systemctl disable --now tor@default.service 2>/dev/null || true; else systemctl restart tor@default.service 2>/dev/null || true; fi
    rm -rf -- "$STATE_DIR"
    printf '%s\n' "Only this installer's Tor config, its update-policy file, and its exact UFW rule (if added) were removed. Tor packages, signing keyring, and relay identity files were preserved."
}

usage() {
    cat <<'USAGE'
tor-middle-relay.sh install [--nickname NAME] [--contact EMAIL] [--port PORT] [--rate-mb MB] [--burst-mb MB] [--monthly-gb GB] [--open-ufw]
tor-middle-relay.sh render-config --nickname NAME --contact EMAIL --port PORT --rate-mb MB --burst-mb MB --monthly-gb GB
tor-middle-relay.sh status
tor-middle-relay.sh uninstall

The installer targets fresh Debian 12+ and Ubuntu 22.04+ servers. It never configures an exit or an onion service.
USAGE
}

main() {
    local command="${1:-install}"
    if [[ ${EUID} -ne 0 && "$command" != render-config && "$command" != -h && "$command" != --help && "$command" != help ]]; then
        exec sudo bash "$SCRIPT_DIR/tor-middle-relay.sh" "${ORIGINAL_ARGS[@]}"
    fi
    shift || true
    NICKNAME=""; CONTACT=""; PORT=""; RATE=""; BURST=""; MONTHLY=""; OPEN_UFW=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --nickname) NICKNAME="${2:-}"; shift 2 ;;
            --contact) CONTACT="${2:-}"; shift 2 ;;
            --port) PORT="${2:-}"; shift 2 ;;
            --rate-mb) RATE="${2:-}"; shift 2 ;;
            --burst-mb) BURST="${2:-}"; shift 2 ;;
            --monthly-gb) MONTHLY="${2:-}"; shift 2 ;;
            --open-ufw) OPEN_UFW=true; shift ;;
            *) break ;;
        esac
    done
    case "$command" in
        install) [[ $# -eq 0 ]] || fail "Unknown install option: $*"; install_relay ;;
        render-config)
            [[ "$NICKNAME" && "$CONTACT" && "$PORT" && "$RATE" && "$BURST" && "$MONTHLY" ]] || fail "render-config needs all six config values."
            render_config "$NICKNAME" "$CONTACT" "$PORT" "$RATE" "$BURST" "$MONTHLY"
            ;;
        status) [[ $# -eq 0 ]] || fail "status takes no options."; status ;;
        uninstall) [[ $# -eq 0 ]] || fail "uninstall takes no options."; uninstall_relay ;;
        -h|--help|help) usage ;;
        *) usage >&2; exit 2 ;;
    esac
}

main "$@"
