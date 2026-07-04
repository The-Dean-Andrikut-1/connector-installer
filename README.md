# Tradovate Connector Installer

Automated installer for the [Tradovate Connector](https://github.com/david-4120/tradovate-connector) — a middleware service that routes TradingView webhook alerts to a Tradovate broker account.

This installer turns a 90-minute manual setup into a ~10-minute automated one on a fresh Ubuntu server.

## What This Installer Does

- Updates the Ubuntu system and installs required software
- Clones the Tradovate Connector code
- Sets up a Python environment and installs dependencies
- Prompts you for your Tradovate API credentials and writes them to a secure config file
- Verifies the credentials by connecting to Tradovate
- Installs the connector as a system service (auto-starts on boot)
- Sets up nginx as a reverse proxy with TradingView IP allowlist
- Runs a full health check and prints a green/red status summary

## Who This Is For

Testers deploying the Tradovate Connector on their own AWS Lightsail server for the first time. Assumes no Linux, AWS, or coding experience.

## Before You Start

You must complete two steps manually (they can't be automated):

1. **Create an AWS Lightsail instance** — see `prerequisites.md` for exact settings
2. **Set up your Tradovate API Access subscription and generate API credentials** — see `prerequisites.md`

Both are covered step-by-step in the prerequisites checklist.

## How to Run the Installer

Once your Lightsail instance is running and you've SSH'd into it, run this single command:

```bash
curl -sSL https://raw.githubusercontent.com/The-Dean-Andrikut-1/connector-installer/main/install.sh -o install.sh && bash install.sh
```

The installer will prompt you for your Tradovate credentials, then set up everything. Total time: 5-10 minutes.

## If Something Goes Wrong

See `troubleshooting.md` for common issues and fixes.

## What to Do After Installation

The installer prints a summary at the end with next steps, including how to configure your TradingView alerts to send webhooks to your new server.

## Support

This installer is provided as-is for testing. For issues with the connector itself, see the [main connector repo](https://github.com/david-4120/tradovate-connector).
