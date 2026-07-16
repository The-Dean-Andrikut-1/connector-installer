# Troubleshooting

Common issues and how to fix them.

---

## Installer Issues

### The installer stopped with "Tradovate authentication failed"

This is almost always one of three things.

**Cause 1: API key permissions not set.**

Go to Tradovate → Settings → API Access → click Edit on your key → Change Permissions. Confirm these are set:
- Contract Library: Read
- Orders: Full Access
- Positions: Read
- Account Information: Read
- Your User Information: Read
- Account Risk Settings: Read

Click Update. Re-run the installer.

**Cause 2: Wrong password.**

The installer needs your regular Tradovate login password — the same one you use to log into trader.tradovate.com. There is no separate API password to set up. If the login fails, reset your Tradovate password using the normal password reset flow.

**Cause 3: Wrong account name.**

The account name must match EXACTLY. If your demo account is `DEMO12345678`, you can't enter `demo12345678` (case-sensitive) or `12345678`.

Find your account name in the Tradovate app top-right account selector, and copy it exactly.

---

### The installer stopped with "logs directory... isn't writable"

The systemd service tried to start before the logs directory was created. This usually resolves itself when you re-run the installer, since it creates the logs directory before starting the service.

If it still fails, manually create the directory and restart:---

### The installer stopped with a nginx error

Run this to see the exact error:The output will tell you which line of the config is broken. Usually it's a syntax typo. Compare against the reference config at:---

## Post-Installation Issues

### The service isn't running

Check the status:If it says `failed`, look at the recent logs:The last few lines usually show what went wrong.

**Common fix:** restart the service.---

### Webhooks aren't arriving from TradingView

Check nginx to see if TradingView is reaching your server at all:Look for entries with `POST /webhook` from IPs like `52.32.178.7` or `34.212.75.30` — those are TradingView.

**If you see them:** webhooks are arriving. Check the connector journal to see what the connector did with them:**If you don't see them:** TradingView isn't sending. Check the TradingView side:
- Is the alert active (not paused or expired)?
- Is the webhook URL exactly `http://<your-static-ip>/webhook`?
- Does the alert message body include your API key?

---

### The health check says `tradovate_auth: false`

Tradovate's API is temporarily unreachable, or your credentials expired.

First, try restarting:Then check the logs for the specific error:If you see repeated `Failed to resolve 'demo.tradovateapi.com'` errors, it's an AWS DNS glitch — stop and start the instance from the Lightsail console to reset it.

If you see `401 Access is denied`, your Tradovate API permissions have been changed or the key has been revoked. Log into Tradovate, verify the key is still there, and check its permissions.

---

### Browser SSH shows "UPSTREAM_ERROR"

The Lightsail browser SSH gateway occasionally fails. Two ways to fix:

**Quick fix:** stop and start the instance from the Lightsail console. Wait 60 seconds after it's Running, then try SSH again.

**Better fix:** set up direct SSH from your PC using PowerShell (Windows) or Terminal (Mac). See the main installer README for the setup instructions.

---

### DNS failures on the server

If the connector logs show "Temporary failure in name resolution" for demo.tradovateapi.com:

**Quick fix:** stop and start the instance from Lightsail console. Wait 60 seconds. Reconnect.

**If it keeps happening:** the AWS instance networking is unstable. Consider migrating to a different region or opening an AWS support ticket.

---

### The MES contract expired — I need to roll

Edit the .env file:Find the line `SYMBOL_MES=` and change it to the new contract (e.g., `MESZ6` for December 2026).

Save (Ctrl+O, Enter, Ctrl+X), then restart:Verify the restart succeeded:Look for the five startup lines: token refreshed, account, auth OK, fill monitor, coverage watchdog.

---

## Getting Help

For issues with the installer itself, open an issue at:
https://github.com/The-Dean-Andrikut-1/connector-installer

For issues with the connector code, contact the middleware group directly.
