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

