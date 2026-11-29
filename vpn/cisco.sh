#!/bin/bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SRC="${BASH_SOURCE[0]}"
while [[ -L "$SRC" ]]; do
    DIR="$(cd -P "$(dirname "$SRC")" && pwd)"
    SRC="$(readlink "$SRC")"
    [[ "$SRC" != /* ]] && SRC="$DIR/$SRC"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SRC")" && pwd)"
ENV_FILE="$SCRIPT_DIR/../.env"

VPN=/opt/cisco/secureclient/bin/vpn
CONNECT_TIMEOUT=120
LAST_OTP_STEP="${HOME}/.cisco/.last_otp_step"
GLOBAL_PREFS=/opt/cisco/secureclient/vpn/.anyconnect_global

[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

load_legacy_config() {
    local cfg="${CISCO_CONFIG:-$HOME/.cisco/config}"
    [[ -f "$cfg" ]] || return 0
    local HOST="" USER="" PASSWORD="" OTP_SECRET=""
    # shellcheck disable=SC1090
    source "$cfg"
    CISCO_HOST="${CISCO_HOST:-$HOST}"
    CISCO_USER="${CISCO_USER:-$USER}"
    CISCO_PASS="${CISCO_PASS:-$PASSWORD}"
    CISCO_TOTP_SECRET="${CISCO_TOTP_SECRET:-$OTP_SECRET}"
}

if [[ -z "${CISCO_HOST:-}" || -z "${CISCO_USER:-}" || -z "${CISCO_PASS:-}" || -z "${CISCO_TOTP_SECRET:-}" ]]; then
    load_legacy_config
fi

# Detach from the terminal: with a tty, the vpn CLI reads the password from /dev/tty and hangs
vpncli() { /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$VPN" "$@"; }

quit_gui() { pkill -x "Cisco Secure Client" 2>/dev/null || true; }
state() { vpncli state | grep -E 'state:' | tail -1 | sed 's/.*state: //'; }

# The server rejects a TOTP code it has already seen, so never reuse the last window
fresh_otp_window() {
    local now step last
    now=$(date +%s); step=$(( now / 30 ))
    last=$(cat "$LAST_OTP_STEP" 2>/dev/null || echo 0)
    if [[ "$step" -le "$last" || $(( 30 - now % 30 )) -lt 5 ]]; then
        echo "waiting $(( 30 - now % 30 + 1 ))s for a fresh OTP..."
        sleep $(( 30 - now % 30 + 1 ))
    fi
}

# Cisco reuses the last IP for an exact DefaultHostName match and skips DNS, but the
# gateway flips between IPs — so always ask with a spelling that does not match
uncached_host() {
    local cached
    cached=$(sed -n 's:.*<DefaultHostName>\(.*\)</DefaultHostName>.*:\1:p' "$GLOBAL_PREFS" 2>/dev/null || true)
    if [[ "$cached" = "$CISCO_HOST" ]]; then
        echo "$CISCO_HOST" | tr '[:lower:]' '[:upper:]'
    else
        echo "$CISCO_HOST"
    fi
}

connect() {
    command -v oathtool >/dev/null 2>&1 || { echo "error: oathtool not found — run: brew install oath-toolkit" >&2; return 1; }
    command -v timeout  >/dev/null 2>&1 || { echo "error: timeout not found — run: brew install coreutils" >&2; return 1; }
    if [[ -z "${CISCO_HOST:-}" || -z "${CISCO_USER:-}" || -z "${CISCO_PASS:-}" || -z "${CISCO_TOTP_SECRET:-}" ]]; then
        echo "error: missing Cisco credentials — set CISCO_HOST, CISCO_USER, CISCO_PASS, CISCO_TOTP_SECRET in .env (or ~/.cisco/config)" >&2
        return 1
    fi
    if [[ "$(state)" = "Connected" ]]; then
        echo "already connected"
        return
    fi
    if ! nc -z -G 5 "$CISCO_HOST" 443 2>/dev/null; then
        echo "error: $CISCO_HOST:443 unreachable (resolves to: $(dscacheutil -q host -a name "$CISCO_HOST" | awk '/ip_address/{print $2}' | head -1))"
        return 1
    fi
    quit_gui
    fresh_otp_window
    local otp
    otp=$(oathtool -b --totp "$CISCO_TOTP_SECRET")
    mkdir -p "$(dirname "$LAST_OTP_STEP")"
    echo $(( $(date +%s) / 30 )) > "$LAST_OTP_STEP"
    printf 'connect %s\n%s\n%s\n%s\n' "$(uncached_host)" "$CISCO_USER" "$CISCO_PASS" "$otp" \
        | timeout "$CONNECT_TIMEOUT" /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' "$VPN" -s 2>/dev/null \
        | grep --line-buffered -oE '(notice|error|warning): .*|Authentication failed.*|Login failed.*' \
        | grep --line-buffered -vE 'Downloading .* - [0-9]+%' \
        | uniq || true
    local now
    now=$(state)
    echo "state: $now"
    [[ "$now" = "Connected" ]]
}

[[ -x "$VPN" ]] || { echo "error: Cisco Secure Client not found at $VPN" >&2; exit 1; }

case "${1:-up}" in
    up)     connect ;;
    down)   vpncli disconnect >/dev/null; echo "state: $(state)" ;;
    status) echo "state: $(state)"; vpncli stats | grep -E 'Client Address \(IPv4\)|Duration|Bytes (Sent|Received)' || true ;;
    *)      echo "usage: cisco [up|down|status]"; exit 1 ;;
esac
