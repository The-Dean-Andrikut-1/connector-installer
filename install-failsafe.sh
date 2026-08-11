#!/bin/bash
#
# Tradovate Connector — EOD Failsafe Installer
# https://github.com/The-Dean-Andrikut-1/connector-installer
#
# Installs the End-of-Day failsafe: cancels working orders and flattens open
# positions at a fixed time each weekday.
#
# Run this AFTER install.sh has completed successfully.
#
# Usage:
#   curl -sSL https://raw.githubusercontent.com/The-Dean-Andrikut-1/connector-installer/main/install-failsafe.sh -o install-failsafe.sh && bash install-failsafe.sh

set -e

# ── Colors for output ────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[OK]${NC} $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }
banner() {
    echo ""
    echo -e "${BOLD}${BLUE}════════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${BLUE}  $1${NC}"
    echo -e "${BOLD}${BLUE}════════════════════════════════════════════════════════════════${NC}"
    echo ""
}

CONNECTOR_DIR="$HOME/tradovate"
FAILSAFE_DIR="$HOME/failsafe"
ENV_FILE="$CONNECTOR_DIR/.env"
VENV_PY="$CONNECTOR_DIR/venv/bin/python3"
RAW_BASE="https://raw.githubusercontent.com/The-Dean-Andrikut-1/connector-installer/main/failsafe"

# ── Preflight ────────────────────────────────────────────────────────────────
# Fail loudly and specifically. A half-installed failsafe is worse than none:
# the tester believes they are protected when they are not.

preflight() {
    banner "Preflight Checks"

    if [ "$(id -u)" -eq 0 ]; then
        error "Do not run this script as root. Run as the 'ubuntu' user."
        exit 1
    fi

    if [ ! -f "$ENV_FILE" ]; then
        error "Connector config not found at $ENV_FILE"
        error "Run install.sh first, then re-run this installer."
        exit 1
    fi

    if [ ! -x "$VENV_PY" ]; then
        error "Connector Python environment not found at $VENV_PY"
        error "Run install.sh first, then re-run this installer."
        exit 1
    fi

    success "Connector installation found."
}

# ── Download the failsafe files ──────────────────────────────────────────────

download_failsafe() {
    banner "Downloading Failsafe"

    mkdir -p "$FAILSAFE_DIR"
    cd "$FAILSAFE_DIR"

    info "Fetching failsafe script and service files..."
    curl -sSL --fail "$RAW_BASE/eod_failsafe.py"      -o eod_failsafe.py
    curl -sSL --fail "$RAW_BASE/eod-failsafe.service" -o eod-failsafe.service
    curl -sSL --fail "$RAW_BASE/eod-failsafe.timer"   -o eod-failsafe.timer

    chmod 755 eod_failsafe.py

    # Byte-compile as a smoke test: a truncated download fails here rather than
    # at 15:10 with positions open.
    info "Verifying the script is intact..."
    if ! "$VENV_PY" -m py_compile eod_failsafe.py; then
        error "The downloaded failsafe script is corrupted."
        error "Delete ~/failsafe and re-run this installer."
        exit 1
    fi

    success "Failsafe files downloaded and verified."
}

# ── Add settings to .env ─────────────────────────────────────────────────────
# Appends rather than sed-replaces: these keys are not in .env.example, so a
# sed substitution would silently match nothing and do nothing.

configure_env() {
    banner "Configuring Failsafe Settings"

    add_setting() {
        local key="$1" value="$2" comment="$3"
        if grep -qE "^${key}=" "$ENV_FILE"; then
            info "${key} already set — leaving your value alone."
            return
        fi
        printf '\n# %s\n%s=%s\n' "$comment" "$key" "$value" >> "$ENV_FILE"
        success "Added ${key}"
    }

    # A random topic, not a guessable one: ntfy topics are readable by anyone
    # who knows the name, and these messages say what is open on your account.
    local new_topic
    new_topic="tsf-$("$VENV_PY" -c 'import secrets; print(secrets.token_hex(8))')"

    add_setting NTFY_TOPIC_FAILSAFE "$new_topic" \
        "Push-notification topic for the EOD failsafe (subscribe to this in the ntfy app)"
    add_setting FAILSAFE_ENABLED "true" \
        "Set to false to disable the EOD failsafe without uninstalling it"
    add_setting FAILSAFE_TIME "15:10" \
        "When the failsafe fires, HH:MM America/Chicago. Change if you hold overnight."

    chmod 600 "$ENV_FILE"

    # Read back what is actually in the file — it may be a topic from an
    # earlier install rather than the one just generated.
    NTFY_TOPIC="$(grep -E '^NTFY_TOPIC_FAILSAFE=' "$ENV_FILE" | head -1 | cut -d= -f2-)"
}

# ── Install systemd units ────────────────────────────────────────────────────

setup_systemd() {
    banner "Setting Up Failsafe Timer"

    info "Installing systemd service and timer..."
    sudo cp "$FAILSAFE_DIR/eod-failsafe.service" /etc/systemd/system/
    sudo cp "$FAILSAFE_DIR/eod-failsafe.timer"   /etc/systemd/system/

    info "Reloading systemd..."
    sudo systemctl daemon-reload

    info "Enabling timer (wakes hourly, acts once a day)..."
    sudo systemctl enable --now eod-failsafe.timer

    success "Failsafe timer installed and enabled."
}

# ── Verify ───────────────────────────────────────────────────────────────────

verify_installation() {
    banner "Verifying Failsafe"

    local all_passed=true

    info "Checking timer is enabled..."
    if systemctl is-enabled --quiet eod-failsafe.timer; then
        success "Timer: enabled"
    else
        error "Timer: not enabled"
        all_passed=false
    fi

    info "Checking timer is active..."
    if systemctl is-active --quiet eod-failsafe.timer; then
        success "Timer: active"
        systemctl list-timers eod-failsafe.timer --no-pager | sed -n '2p'
    else
        error "Timer: not active"
        all_passed=false
    fi

    info "Running a dry-run test (reads only, places no orders)..."
    cd "$CONNECTOR_DIR"
    if "$VENV_PY" "$FAILSAFE_DIR/eod_failsafe.py" --dry-run --force; then
        success "Dry run completed — credentials and account name are valid."
    else
        error "Dry run failed. Read the error above."
        error "The most common cause is a wrong TRVT_ACCOUNT_NAME in .env."
        all_passed=false
    fi

    [ "$all_passed" = true ]
}

# ── Summary ──────────────────────────────────────────────────────────────────

print_summary() {
    banner "Failsafe Installed"

    echo -e "${GREEN}${BOLD}The EOD failsafe is active.${NC}"
    echo ""
    echo -e "${BOLD}What it does:${NC}"
    echo "  Every weekday at 15:10 Chicago time, it cancels ALL working orders"
    echo "  and closes ALL open positions on your Tradovate account."
    echo ""
    echo -e "${YELLOW}${BOLD}  This includes trades you placed by hand.${NC}"
    echo -e "${YELLOW}  If you hold positions overnight, read FAILSAFE.md before trading.${NC}"
    echo ""
    echo -e "${BOLD}Your notification topic (save this):${NC}"
    echo "  ${NTFY_TOPIC}"
    echo ""
    echo -e "${BOLD}Set up notifications now — do not skip this:${NC}"
    echo "  1. Install the 'ntfy' app on your phone (free, iOS and Android)"
    echo "  2. Tap Subscribe to topic"
    echo "  3. Paste: ${NTFY_TOPIC}"
    echo "  4. Test it buzzes your phone:"
    echo "     curl -d \"test\" ntfy.sh/${NTFY_TOPIC}"
    echo ""
    echo -e "${BOLD}Useful commands:${NC}"
    echo "  # When does it next wake up?"
    echo "  systemctl list-timers eod-failsafe.timer"
    echo ""
    echo "  # What has it been doing?"
    echo "  tail -30 ~/tradovate/failsafe.log"
    echo ""
    echo "  # Test it right now without placing any orders:"
    echo "  cd ~/tradovate && source venv/bin/activate"
    echo "  python3 ~/failsafe/eod_failsafe.py --dry-run --force"
    echo ""
    echo -e "${BOLD}To change the time or turn it off:${NC}"
    echo "  See FAILSAFE.md in the installer repo."
    echo ""
}

# ── Main ─────────────────────────────────────────────────────────────────────

main() {
    banner "Tradovate Connector — EOD Failsafe Installer"
    echo "This installs a safety feature that closes your positions at the end"
    echo "of each trading day, so nothing is left open overnight by accident."
    echo ""
    echo -e "${YELLOW}It closes EVERYTHING on the account in your .env — including"
    echo -e "trades you placed manually.${NC}"
    echo ""
    echo "Estimated time: under a minute."
    echo ""
    read -p "Press Enter to continue, or Ctrl+C to abort..."

    preflight
    download_failsafe
    configure_env
    setup_systemd

    if verify_installation; then
        print_summary
    else
        error "Installation completed but some checks failed."
        error "Review the output above. The failsafe may not fire correctly."
        exit 1
    fi
}

main "$@"
