#!/bin/bash
#
# Tradovate Connector Installer
# https://github.com/The-Dean-Andrikut-1/connector-installer
#
# Automates the setup of the Tradovate Connector on a fresh Ubuntu server.
# Run this on your Lightsail instance after completing prerequisites.md.
#
# Usage:
#   curl -sSL https://raw.githubusercontent.com/The-Dean-Andrikut-1/connector-installer/main/install.sh | bash

set -e  # Exit on any error

# ── Colors for output ────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'  # No color

# ── Helper functions ─────────────────────────────────────────────────────────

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

# Prompt for a value with a default. Empty input keeps the default.
prompt_with_default() {
    local prompt="$1"
    local default="$2"
    local varname="$3"
    read -p "$(echo -e ${BOLD}${prompt}${NC} [${default}]: )" input
    if [ -z "$input" ]; then
        eval "$varname='$default'"
    else
        eval "$varname='$input'"
    fi
}

# Prompt for a required value. Loop until they provide something.
prompt_required() {
    local prompt="$1"
    local varname="$2"
    local input=""
    while [ -z "$input" ]; do
        read -p "$(echo -e ${BOLD}${prompt}${NC}: )" input
        if [ -z "$input" ]; then
            warn "This field is required."
        fi
    done
    eval "$varname='$input'"
}

# Prompt for a password (hidden input).
prompt_password() {
    local prompt="$1"
    local varname="$2"
    local input=""
    while [ -z "$input" ]; do
        read -s -p "$(echo -e ${BOLD}${prompt}${NC}: )" input
        echo ""
        if [ -z "$input" ]; then
            warn "This field is required."
        fi
    done
    eval "$varname='$input'"
}

# ── Preflight checks ─────────────────────────────────────────────────────────

preflight() {
    banner "Preflight Checks"

    if [ "$(id -u)" -eq 0 ]; then
        error "Do not run this script as root. Run as the 'ubuntu' user."
        exit 1
    fi

    if [ ! -f /etc/os-release ] || ! grep -q "Ubuntu" /etc/os-release; then
        error "This installer is for Ubuntu only."
        exit 1
    fi

    if ! command -v sudo &> /dev/null; then
        error "sudo is not installed. Cannot continue."
        exit 1
    fi

    if ! sudo -n true 2>/dev/null; then
        info "You may be prompted for your sudo password."
    fi

    if [ -d "$HOME/tradovate" ]; then
        warn "A ~/tradovate directory already exists."
        read -p "Delete it and continue with a fresh install? (yes/no): " confirm
        if [ "$confirm" = "yes" ]; then
            sudo systemctl stop tradovate 2>/dev/null || true
            sudo systemctl disable tradovate 2>/dev/null || true
            rm -rf "$HOME/tradovate"
            success "Removed existing installation."
        else
            error "Cannot continue with existing ~/tradovate. Aborting."
            exit 1
        fi
    fi

    success "Preflight checks passed."
}

# ── System setup ─────────────────────────────────────────────────────────────

update_system() {
    banner "Updating System (2-3 minutes)"

    info "Refreshing package lists..."
    sudo apt-get update -qq

    info "Installing available updates..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq

    info "Disabling firmware services (not needed on cloud instances)..."
    sudo systemctl disable --now fwupd.service fwupd-refresh.service 2>/dev/null || true
    sudo systemctl reset-failed 2>/dev/null || true

    success "System updated."
}

install_dependencies() {
    banner "Installing Dependencies"

    info "Installing Python, nginx, sqlite, git..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        python3.12-venv python3-pip nginx sqlite3 git

    info "Verifying installations..."
    python3 --version || { error "Python not found"; exit 1; }
    nginx -v 2>&1 || { error "nginx not found"; exit 1; }
    sqlite3 --version || { error "sqlite3 not found"; exit 1; }
    git --version || { error "git not found"; exit 1; }

    success "All dependencies installed."
}

configure_auto_updates() {
    banner "Configuring Automatic Security Updates"

    info "Enabling unattended-upgrades..."
    sudo dpkg-reconfigure -f noninteractive -plow unattended-upgrades

    info "Setting reboot window to 08:00 UTC (during futures maintenance)..."
    sudo sed -i 's|//Unattended-Upgrade::Automatic-Reboot "false";|Unattended-Upgrade::Automatic-Reboot "true";|' /etc/apt/apt.conf.d/50unattended-upgrades
    sudo sed -i 's|//Unattended-Upgrade::Automatic-Reboot-Time "02:00";|Unattended-Upgrade::Automatic-Reboot-Time "08:00";|' /etc/apt/apt.conf.d/50unattended-upgrades

    success "Automatic updates configured."
}

# ── Collect credentials from the user ────────────────────────────────────────

collect_credentials() {
    banner "Tradovate Credentials"

    echo "You will need the following from Tradovate (see prerequisites.md if you don't have them yet):"
    echo "  - Tradovate login username"
    echo "  - Tradovate login password (same one you use to log into trader.tradovate.com)"
    echo "  - CID (integer)"
    echo "  - Secret (UUID, shown only once when the key was generated)"
    echo "  - Account name (e.g. DEMO12345678)"
    echo ""

    prompt_required "Tradovate login username" TRVT_USER
    prompt_password "Tradovate login password" TRVT_PASS
    prompt_required "Tradovate CID (integer)" TRVT_CID
    prompt_required "Tradovate Secret (UUID)" TRVT_SECRET
    prompt_required "Tradovate account name (e.g. DEMO12345678)" TRVT_ACCOUNT_NAME

    echo ""
    echo "Are you connecting to a demo or live account?"
    echo "  1) demo (recommended for first setup)"
    echo "  2) live"
    read -p "Choice [1]: " account_type
    account_type=${account_type:-1}

    if [ "$account_type" = "2" ]; then
        TRVT_BASE_URL="https://live.tradovateapi.com/v1"
        warn "You selected LIVE account. Real money will be at risk."
    else
        TRVT_BASE_URL="https://demo.tradovateapi.com/v1"
        info "Using demo account."
    fi

    banner "Contract Configuration"

    echo "The connector needs to know the current MES futures contract symbol."
    echo "Current front-month contracts (as of 2026):"
    echo "  MESU6 - September 2026 (expires Sep 18)"
    echo "  MESZ6 - December 2026 (expires Dec 18)"
    echo "  MESH7 - March 2027 (expires Mar 20)"
    echo ""
    prompt_with_default "MES contract symbol" "MESU6" SYMBOL_MES

    banner "Generating Webhook API Key"

    WEBHOOK_API_KEY=$(python3 -c "import secrets; print(secrets.token_hex(32))")
    success "Generated random webhook API key."
    info "You'll need this key to configure your TradingView alert (shown at the end)."
}

# ── Clone connector and set up Python environment ────────────────────────────

install_connector() {
    banner "Installing Connector Software"

    info "Cloning connector repository..."
    cd "$HOME"
    git clone https://github.com/david-4120/tradovate-connector.git tradovate

    cd "$HOME/tradovate"

    info "Creating Python virtual environment..."
    python3 -m venv venv

    info "Activating virtual environment..."
    source venv/bin/activate

    info "Upgrading pip..."
    pip install --upgrade pip -q

    info "Installing Python dependencies..."
    pip install -r requirements.txt -q

    info "Creating logs directory..."
    mkdir -p logs

    success "Connector code installed."
}

# ── Write .env file with collected credentials ───────────────────────────────

write_env_file() {
    banner "Writing Configuration File"

    cd "$HOME/tradovate"
    cp .env.example .env
    chmod 600 .env

    info "Populating .env with your credentials..."

    sed -i "s#TRVT_USER=.*#TRVT_USER=${TRVT_USER}#" .env
    sed -i "s#TRVT_PASS=.*#TRVT_PASS=${TRVT_PASS}#" .env
    sed -i "s#TRVT_CID=.*#TRVT_CID=${TRVT_CID}#" .env
    sed -i "s#TRVT_SECRET=.*#TRVT_SECRET=${TRVT_SECRET}#" .env
    sed -i "s#TRVT_ACCOUNT_NAME=.*#TRVT_ACCOUNT_NAME=${TRVT_ACCOUNT_NAME}#" .env
    sed -i "s#TRVT_DEVICE_ID=.*#TRVT_DEVICE_ID=tradovate-connector#" .env
    sed -i "s#TRVT_BASE_URL=.*#TRVT_BASE_URL=${TRVT_BASE_URL}#" .env
    sed -i "s#TRVT_APP_ID=.*#TRVT_APP_ID=Tradovate Connector#" .env
    sed -i "s#TRVT_APP_VER=.*#TRVT_APP_VER=1.0#" .env
    sed -i "s#SYMBOL_MES=.*#SYMBOL_MES=${SYMBOL_MES}#" .env
    sed -i "s#WEBHOOK_API_KEY=.*#WEBHOOK_API_KEY=${WEBHOOK_API_KEY}#" .env
    sed -i "s#FILL_POLL_INTERVAL_SEC=.*#FILL_POLL_INTERVAL_SEC=3#" .env

    success "Configuration file written."
}

# ── Test Tradovate authentication ────────────────────────────────────────────

test_tradovate_auth() {
    banner "Testing Tradovate Authentication"

    cd "$HOME/tradovate"
    source venv/bin/activate

    info "Connecting to Tradovate..."
    AUTH_RESULT=$(python3 -c "
import sys
sys.path.insert(0, '.')
try:
    from app import tradovate_client as trvt
    token = trvt.get_token()
    acct_id, name = trvt.get_account()
    print(f'SUCCESS|id={acct_id}|name={name}')
except Exception as e:
    print(f'FAIL|{e}')
" 2>&1 | tail -1)

    if [[ "$AUTH_RESULT" == SUCCESS* ]]; then
        success "Tradovate authentication successful."
        echo "  ${AUTH_RESULT}"
    else
        error "Tradovate authentication failed."
        error "${AUTH_RESULT}"
        echo ""
        echo "Common causes:"
        echo "  1. API key permissions not set on Tradovate (see troubleshooting.md)"
        echo "  2. Wrong password (use your regular Tradovate login password)"
        echo "  3. Wrong account name (must match exactly, e.g. DEMO12345678)"
        echo ""
        error "Fix the issue on Tradovate's site, then re-run this script."
        exit 1
    fi
}

# ── Initialize database ──────────────────────────────────────────────────────

init_database() {
    banner "Initializing Database"

    cd "$HOME/tradovate"
    source venv/bin/activate

    python3 -c "from app.models import Base, engine; Base.metadata.create_all(engine)"

    tables=$(sqlite3 tradovate.db ".tables")
    if [[ "$tables" == *"alerts"* ]] && [[ "$tables" == *"fills"* ]] && [[ "$tables" == *"orders"* ]]; then
        success "Database initialized with tables: $tables"
    else
        error "Database initialization failed."
        exit 1
    fi
}
# ── Set up systemd service ───────────────────────────────────────────────────

setup_systemd() {
    banner "Setting Up System Service"

    info "Installing systemd service file..."
    sudo cp "$HOME/tradovate/deploy/tradovate.service" /etc/systemd/system/

    info "Reloading systemd..."
    sudo systemctl daemon-reload

    info "Enabling service (auto-start on boot)..."
    sudo systemctl enable tradovate

    success "Systemd service installed and enabled."
}

# ── Set up nginx ─────────────────────────────────────────────────────────────

setup_nginx() {
    banner "Setting Up nginx Reverse Proxy"

    info "Installing nginx site configuration..."
    sudo cp "$HOME/tradovate/deploy/nginx-tradovate.conf" /etc/nginx/sites-available/tradovate

    info "Enabling site..."
    sudo ln -sf /etc/nginx/sites-available/tradovate /etc/nginx/sites-enabled/
    sudo rm -f /etc/nginx/sites-enabled/default

    info "Testing nginx configuration..."
    if sudo nginx -t 2>&1 | grep -q "successful"; then
        success "nginx configuration valid."
    else
        error "nginx configuration test failed."
        sudo nginx -t
        exit 1
    fi

    info "Reloading nginx..."
    sudo systemctl reload nginx

    success "nginx configured and reloaded."
}

# ── Start the service ────────────────────────────────────────────────────────

start_service() {
    banner "Starting Connector Service"

    info "Starting tradovate service..."
    sudo systemctl start tradovate

    info "Waiting 5 seconds for service to initialize..."
    sleep 5

    if sudo systemctl is-active tradovate | grep -q "active"; then
        success "Service is running."
    else
        error "Service failed to start."
        sudo journalctl -u tradovate --no-pager -n 20
        exit 1
    fi
}

# ── Verification suite ───────────────────────────────────────────────────────

verify_installation() {
    banner "Final Verification"

    local all_passed=true

    info "Checking service status..."
    if sudo systemctl is-active tradovate | grep -q "active"; then
        success "Service: active (running)"
    else
        error "Service: not running"
        all_passed=false
    fi

    info "Checking health endpoint..."
    HEALTH=$(curl -s http://localhost/health 2>&1)
    if echo "$HEALTH" | grep -q '"status": *"ok"'; then
        success "Health endpoint: OK"
    else
        error "Health endpoint failed: $HEALTH"
        all_passed=false
    fi

    info "Checking Tradovate authentication..."
    if echo "$HEALTH" | grep -q '"tradovate_auth": *true'; then
        success "Tradovate auth: verified"
    else
        error "Tradovate auth: not verified"
        all_passed=false
    fi

    info "Checking startup logs..."
    LOGS=$(sudo journalctl -u tradovate --since "2 minutes ago" --no-pager)
    for check in "Tradovate token refreshed" "Tradovate account" "auth OK at startup" "fill monitor started" "coverage watchdog started"; do
        if echo "$LOGS" | grep -q "$check"; then
            success "Log: $check"
        else
            warn "Log missing: $check"
        fi
    done

    if [ "$all_passed" = true ]; then
        return 0
    else
        return 1
    fi
}

# ── Print final summary and next steps ───────────────────────────────────────

print_summary() {
    STATIC_IP=$(curl -s https://checkip.amazonaws.com 2>/dev/null || echo "YOUR_STATIC_IP")

    banner "Installation Complete"

    echo -e "${GREEN}${BOLD}Your Tradovate Connector is running.${NC}"
    echo ""
    echo -e "${BOLD}Your webhook URL for TradingView:${NC}"
    echo "  http://${STATIC_IP}/webhook"
    echo ""
    echo -e "${BOLD}Your webhook API key (save this - you'll need it for TradingView):${NC}"
    echo "  ${WEBHOOK_API_KEY}"
    echo ""
    echo -e "${BOLD}Next steps:${NC}"
    echo "  1. Save the webhook URL and API key somewhere safe."
    echo "  2. Go to TradingView and create a webhook alert on your indicator's chart:"
    echo "     - Webhook URL: http://${STATIC_IP}/webhook"
    echo "     - Message body: your indicator's JSON template, with"
    echo "       \"api_key\": \"${WEBHOOK_API_KEY}\" included in the JSON"
    echo "     - Set expiration to Open-ended (Pro plans and above)"
    echo "  3. Wait for the market to open. Alerts will flow through automatically."
    echo ""
    echo -e "${BOLD}Useful commands for daily use:${NC}"
    echo "  # Check service status:"
    echo "  sudo systemctl status tradovate"
    echo ""
    echo "  # Health check:"
    echo "  curl -s http://localhost/health | python3 -m json.tool"
    echo ""
    echo "  # Watch live activity:"
    echo "  sudo journalctl -u tradovate -f"
    echo ""
    echo -e "${BOLD}If something goes wrong:${NC}"
    echo "  See troubleshooting.md in the installer repo:"
    echo "  https://github.com/The-Dean-Andrikut-1/connector-installer"
    echo ""
    echo -e "${GREEN}${BOLD}Happy trading. Start on demo.${NC}"
    echo ""
}

# ── Main flow ────────────────────────────────────────────────────────────────

main() {
    banner "Tradovate Connector Installer"
    echo "This installer will set up the Tradovate Connector on your Ubuntu server."
    echo "You will be asked for your Tradovate API credentials during the process."
    echo ""
    echo "Estimated time: 5-10 minutes."
    echo ""
    read -p "Press Enter to continue, or Ctrl+C to abort..."

    preflight
    update_system
    install_dependencies
    configure_auto_updates
    collect_credentials
    install_connector
    write_env_file
    test_tradovate_auth
    init_database
    setup_systemd
    setup_nginx
    start_service

    if verify_installation; then
        print_summary
    else
        error "Installation completed but some verification checks failed."
        error "Review the output above and see troubleshooting.md."
        exit 1
    fi
}

main "$@"
