#!/usr/bin/env python3
"""
Tester EOD Failsafe for the Tradovate Connector.

Runs hourly from a systemd timer. On weekdays, inside a one-hour window that
opens at FAILSAFE_TIME (America/Chicago), it:

    1. cancels every non-terminal order on the configured account
    2. waits for those cancels to confirm
    3. market-closes every open position on that account
    4. verifies from the broker that the book is actually flat
    5. sends an ntfy notification if it did anything

Outside that window it exits silently. It is idempotent (once per day) and
weekend-aware. It reads all state from the broker, never from the connector's
database, so that it still works when the connector is the thing that's broken.

Design document: tester-failsafe-design.md (v2)

Usage:
    eod_failsafe.py                      # normal scheduled invocation
    eod_failsafe.py --dry-run --force    # exercise every read path, place nothing
    eod_failsafe.py --force              # flatten NOW, bypassing all time gates
"""

from __future__ import annotations

import argparse
import json
import logging
import logging.handlers
import os
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

import requests
from dotenv import dotenv_values

# --------------------------------------------------------------------------
# Constants
# --------------------------------------------------------------------------

EXCHANGE_TZ = ZoneInfo("America/Chicago")

# Where the connector-installer puts things. Overridable for testing only.
CONNECTOR_DIR = Path(os.environ.get("FAILSAFE_CONNECTOR_DIR", Path.home() / "tradovate"))
ENV_PATH = CONNECTOR_DIR / ".env"
STATE_PATH = CONNECTOR_DIR / ".failsafe_state"
LOG_PATH = CONNECTOR_DIR / "failsafe.log"

DEFAULT_FAILSAFE_TIME = "15:10"
WINDOW_MINUTES = 60  # how long after FAILSAFE_TIME we will still act

# Order statuses we consider finished. Anything NOT in this set gets cancelled,
# including Pending/PendingNew/Suspended/Unknown and any status Tradovate adds
# later. A pending order left resting can activate and fill overnight.
TERMINAL_ORDER_STATUSES = {"Filled", "Canceled", "Rejected", "Expired"}

# Broker protection: pace cancels, retry rate-limited calls once.
CANCEL_PACING_SEC = 0.35
RATE_LIMIT_RETRY_SEC = 2.0

CANCEL_CONFIRM_POLL_SEC = 3
CANCEL_CONFIRM_TIMEOUT_SEC = 30

FLATTEN_SETTLE_SEC = 5  # wait after market orders before verifying

HTTP_TIMEOUT = 15

log = logging.getLogger("eod_failsafe")


class FailsafeError(Exception):
    """Fatal condition — alert and stop, having touched nothing we shouldn't."""


# --------------------------------------------------------------------------
# Pure helpers (no network, no side effects — these are what the tests cover)
# --------------------------------------------------------------------------

def parse_failsafe_time(raw: str) -> tuple[int, int]:
    """Parse HH:MM. A typo must stop the service, not become a different time."""
    try:
        hh_s, mm_s = raw.strip().split(":")
        hh, mm = int(hh_s), int(mm_s)
    except (ValueError, AttributeError):
        raise FailsafeError(
            f"FAILSAFE_TIME is malformed: {raw!r}. Expected HH:MM, e.g. 15:10."
        )
    if not (0 <= hh <= 23 and 0 <= mm <= 59):
        raise FailsafeError(
            f"FAILSAFE_TIME out of range: {raw!r}. Expected HH:MM, e.g. 15:10."
        )
    return hh, mm


def window_state(now_ct: datetime, hh: int, mm: int,
                 window_minutes: int = WINDOW_MINUTES) -> str:
    """Return 'before', 'inside' or 'after' relative to today's action window.

    The window is [FAILSAFE_TIME, FAILSAFE_TIME + window_minutes). It is bounded
    on purpose: without an upper bound, an API outage at 15:10 could result in a
    flatten firing at 21:10, into positions the tester opened deliberately after
    the failsafe window had passed.
    """
    opens = now_ct.replace(hour=hh, minute=mm, second=0, microsecond=0)
    closes = opens + timedelta(minutes=window_minutes)
    if now_ct < opens:
        return "before"
    if now_ct < closes:
        return "inside"
    return "after"


def is_weekday(now_ct: datetime) -> bool:
    """Monday=0 .. Sunday=6. Weekday in the EXCHANGE's timezone, not the server's."""
    return now_ct.weekday() < 5


def is_terminal(ord_status: str | None) -> bool:
    return (ord_status or "Unknown") in TERMINAL_ORDER_STATUSES


def closing_order(net_pos: int) -> tuple[str, int]:
    """Given a net position, return the (action, qty) that closes it."""
    if net_pos > 0:
        return "Sell", net_pos
    if net_pos < 0:
        return "Buy", -net_pos
    raise ValueError("closing_order() called on a flat position")


def read_state(path: Path = STATE_PATH) -> str | None:
    """Return the date string of the last completed run, or None."""
    try:
        return path.read_text(encoding="utf-8").strip() or None
    except FileNotFoundError:
        return None
    except OSError as exc:
        log.warning("Could not read state file %s: %s", path, exc)
        return None


def write_state(date_str: str, path: Path = STATE_PATH) -> None:
    """Record a completed run. Written only on completion, never on failure —
    a crash mid-run must leave the next hourly invocation free to re-fire."""
    try:
        path.write_text(date_str + "\n", encoding="utf-8")
    except OSError as exc:
        log.error("Could not write state file %s: %s", path, exc)


# --------------------------------------------------------------------------
# Notifications
# --------------------------------------------------------------------------

class Notifier:
    """ntfy push. A failed notification must never change trading behaviour."""

    def __init__(self, topic: str | None, server: str = "https://ntfy.sh"):
        self.topic = topic
        self.server = server.rstrip("/")

    def send(self, title: str, message: str, priority: int = 3,
             tags: str = "") -> None:
        log.info("NOTIFY [%s] %s | %s", priority, title, message.replace("\n", " / "))
        if not self.topic:
            log.warning("NTFY_TOPIC_FAILSAFE not set — notification not sent.")
            return
        headers = {"Title": title, "Priority": str(priority)}
        if tags:
            headers["Tags"] = tags
        try:
            requests.post(
                f"{self.server}/{self.topic}",
                data=message.encode("utf-8"),
                headers=headers,
                timeout=HTTP_TIMEOUT,
            )
        except requests.RequestException as exc:
            log.error("ntfy notification failed: %s", exc)

    def unprotected(self, detail: str) -> None:
        """The one alert in this system that is meant to wake someone up."""
        self.send(
            "Tester Failsafe — POSITION UNPROTECTED",
            f"POSITION OPEN AND UNPROTECTED — flatten manually.\n"
            f"{detail}\nBrackets were cancelled. Open Tradovate now.",
            priority=5,
            tags="rotating_light",
        )


# --------------------------------------------------------------------------
# Minimal self-contained Tradovate client
# --------------------------------------------------------------------------

class Tradovate:
    """A small client written for this script alone.

    Deliberately does NOT import the connector's app.tradovate_client: the
    failsafe must keep working when the connector is broken, which is exactly
    when it matters. The cost is some duplicated HTTP code.
    """

    def __init__(self, cfg: dict[str, str]):
        self.base = cfg["TRVT_BASE_URL"].rstrip("/")
        self.cfg = cfg
        self.token: str | None = None
        self.session = requests.Session()
        # Per-run only. Deliberately NOT persisted: contracts roll quarterly and
        # a stale contractId->symbol mapping would flatten the wrong instrument.
        self._contract_names: dict[int, str] = {}

    # -- auth -------------------------------------------------------------

    def authenticate(self) -> None:
        payload = {
            "name": self.cfg["TRVT_USER"],
            "password": self.cfg["TRVT_PASS"],
            "appId": self.cfg.get("TRVT_APP_ID", "Tradovate Connector"),
            "appVersion": self.cfg.get("TRVT_APP_VER", "1.0"),
            # Same device id as the connector: a new one trips Tradovate's
            # new-device captcha gate, which would fail auth at the worst moment.
            "deviceId": self.cfg["TRVT_DEVICE_ID"],
            "cid": int(self.cfg["TRVT_CID"]),
            "sec": self.cfg["TRVT_SECRET"],
        }
        try:
            resp = self.session.post(
                f"{self.base}/auth/accessTokenRequest",
                json=payload,
                timeout=HTTP_TIMEOUT,
            )
            data = resp.json()
        except (requests.RequestException, ValueError) as exc:
            raise FailsafeError(f"Tradovate auth request failed: {exc}") from exc

        if data.get("errorText"):
            raise FailsafeError(f"Tradovate auth rejected: {data['errorText']}")
        if data.get("p-captcha"):
            raise FailsafeError(
                "Tradovate returned a captcha challenge (p-captcha). Log into "
                "trader.tradovate.com once with these credentials, wait 60 "
                "minutes, then retry."
            )
        token = data.get("accessToken")
        if not token:
            raise FailsafeError(f"Tradovate auth returned no token: {data}")
        self.token = token
        log.info("Authenticated to Tradovate (%s)", self.base)

    def _headers(self) -> dict[str, str]:
        return {
            "Authorization": f"Bearer {self.token}",
            "Content-Type": "application/json",
        }

    # -- raw calls --------------------------------------------------------

    def _get(self, path: str, params: dict | None = None):
        resp = self.session.get(
            f"{self.base}{path}", headers=self._headers(),
            params=params, timeout=HTTP_TIMEOUT,
        )
        resp.raise_for_status()
        return resp.json()

    def _post(self, path: str, body: dict, retry_rate_limit: bool = True):
        resp = self.session.post(
            f"{self.base}{path}", headers=self._headers(),
            json=body, timeout=HTTP_TIMEOUT,
        )
        if resp.status_code == 429 and retry_rate_limit:
            log.warning("Rate limited on %s — retrying once in %.1fs",
                        path, RATE_LIMIT_RETRY_SEC)
            time.sleep(RATE_LIMIT_RETRY_SEC)
            return self._post(path, body, retry_rate_limit=False)
        resp.raise_for_status()
        return resp.json()

    # -- account ----------------------------------------------------------

    def resolve_account(self, name: str) -> int:
        """Resolve TRVT_ACCOUNT_NAME to exactly one account id.

        Zero or multiple matches is fatal. Many testers have several demo
        accounts; operating on the wrong one — or on all of them — is not
        an acceptable failure mode.
        """
        accounts = self._get("/account/list")
        matches = [a for a in accounts if a.get("name") == name]
        if not matches:
            available = ", ".join(sorted(str(a.get("name")) for a in accounts)) or "(none)"
            raise FailsafeError(
                f"TRVT_ACCOUNT_NAME={name!r} matched no account. "
                f"Accounts on this login: {available}"
            )
        if len(matches) > 1:
            raise FailsafeError(
                f"TRVT_ACCOUNT_NAME={name!r} matched {len(matches)} accounts. "
                "Refusing to guess which one to flatten."
            )
        acct_id = matches[0]["id"]
        log.info("Resolved account %r to id=%s", name, acct_id)
        return acct_id

    # -- reads ------------------------------------------------------------

    def open_orders(self, account_id: int) -> list[dict]:
        orders = self._get("/order/list")
        return [
            o for o in orders
            if o.get("accountId") == account_id and not is_terminal(o.get("ordStatus"))
        ]

    def open_positions(self, account_id: int) -> list[dict]:
        positions = self._get("/position/list")
        return [
            p for p in positions
            if p.get("accountId") == account_id and (p.get("netPos") or 0) != 0
        ]

    def contract_name(self, contract_id: int) -> str:
        """contractId -> symbol, cached for this run only.

        Positions identify the instrument by integer id; order placement needs
        the symbol string. This lookup sits inside the flatten path, after
        brackets have already been cancelled, so a failure here is an
        UNPROTECTED-class event, not a warning.
        """
        if contract_id in self._contract_names:
            return self._contract_names[contract_id]
        data = self._get("/contract/item", params={"id": contract_id})
        name = data.get("name")
        if not name:
            raise FailsafeError(f"Contract id {contract_id} has no name: {data}")
        self._contract_names[contract_id] = name
        return name

    # -- writes -----------------------------------------------------------

    def cancel_order(self, order_id: int) -> None:
        self._post("/order/cancelorder", {"orderId": order_id})

    def market_close(self, account_id: int, account_name: str,
                     symbol: str, action: str, qty: int) -> dict:
        return self._post("/order/placeorder", {
            "accountSpec": account_name,
            "accountId": account_id,
            "action": action,
            "symbol": symbol,
            "orderQty": qty,
            "orderType": "Market",
            "timeInForce": "Day",
            "isAutomated": True,
        })


# --------------------------------------------------------------------------
# The failsafe itself
# --------------------------------------------------------------------------

class Failsafe:
    def __init__(self, cfg: dict[str, str], notifier: Notifier,
                 dry_run: bool = False):
        self.cfg = cfg
        self.notifier = notifier
        self.dry_run = dry_run
        self.broker = Tradovate(cfg)
        self.account_id: int | None = None
        self.account_name = cfg["TRVT_ACCOUNT_NAME"]
        self.cancelled = 0
        self.unconfirmed = 0
        self.flattened = 0
        self.errors: list[str] = []

    # -- connect ----------------------------------------------------------

    def connect(self) -> None:
        try:
            self.broker.authenticate()
        except FailsafeError as first:
            log.warning("Auth failed (%s) — retrying once in 10s", first)
            time.sleep(10)
            self.broker.authenticate()  # second failure propagates
        self.account_id = self.broker.resolve_account(self.account_name)

    # -- step 1: cancel ---------------------------------------------------

    def cancel_all(self) -> None:
        orders = self.broker.open_orders(self.account_id)
        if not orders:
            log.info("No non-terminal orders to cancel.")
            return

        log.info("Cancelling %d non-terminal order(s).", len(orders))
        target_ids = []
        for order in orders:
            oid = order.get("id")
            log.info("  cancel id=%s status=%s contractId=%s",
                     oid, order.get("ordStatus"), order.get("contractId"))
            if self.dry_run:
                continue
            try:
                self.broker.cancel_order(oid)
                self.cancelled += 1
                target_ids.append(oid)
            except requests.RequestException as exc:
                msg = f"cancel failed for order {oid}: {exc}"
                log.error(msg)
                self.errors.append(msg)
            # Pace the batch: EOD sweeps can be 20+ ids and back-to-back calls
            # trip the broker's rate limit, silently stranding orders.
            time.sleep(CANCEL_PACING_SEC)

        if self.dry_run:
            log.info("[dry-run] %d cancel(s) not sent.", len(orders))
            return

        self._confirm_cancels(target_ids)

    def _confirm_cancels(self, order_ids: list[int]) -> None:
        """Poll until the broker agrees the orders are gone, or we time out.

        We never mark an order cancelled locally ahead of the broker — an order
        can fill in the same second it is cancelled.
        """
        deadline = time.monotonic() + CANCEL_CONFIRM_TIMEOUT_SEC
        outstanding = set(order_ids)
        while outstanding and time.monotonic() < deadline:
            time.sleep(CANCEL_CONFIRM_POLL_SEC)
            try:
                still_open = {o.get("id") for o in self.broker.open_orders(self.account_id)}
            except requests.RequestException as exc:
                log.warning("Could not poll orders during confirmation: %s", exc)
                continue
            outstanding &= still_open
        if outstanding:
            self.unconfirmed = len(outstanding)
            msg = (f"{self.unconfirmed} cancel(s) unconfirmed after "
                   f"{CANCEL_CONFIRM_TIMEOUT_SEC}s: {sorted(outstanding)}")
            log.warning(msg)
            self.errors.append(msg)
        else:
            log.info("All cancels confirmed by the broker.")

    # -- step 2: flatten --------------------------------------------------

    def flatten_all(self) -> None:
        positions = self.broker.open_positions(self.account_id)
        if not positions:
            log.info("No open positions to flatten.")
            return

        log.info("Flattening %d open position(s).", len(positions))
        self._submit_closes(positions)

        if self.dry_run:
            return

        time.sleep(FLATTEN_SETTLE_SEC)
        residual = self._verify_flat()
        if not residual:
            return

        # One retry, on a freshly-read quantity. Never reuse the earlier number:
        # a partial fill means the old quantity would over-close into a position
        # the other way.
        log.warning("Still open after first pass — retrying: %s",
                    [(p.get("contractId"), p.get("netPos")) for p in residual])
        self._submit_closes(residual)
        time.sleep(FLATTEN_SETTLE_SEC)

        still_open = self._verify_flat()
        for pos in still_open:
            detail = self._describe(pos)
            self.errors.append(f"UNPROTECTED: {detail}")
            self.notifier.unprotected(detail)

    def _submit_closes(self, positions: list[dict]) -> None:
        for pos in positions:
            net = pos.get("netPos") or 0
            contract_id = pos.get("contractId")
            try:
                action, qty = closing_order(net)
                symbol = self.broker.contract_name(contract_id)
            except (ValueError, FailsafeError, requests.RequestException) as exc:
                # We cannot construct the closing order. Brackets are already
                # gone, so this position is naked.
                detail = f"contractId={contract_id} netPos={net} ({exc})"
                log.error("Cannot build closing order: %s", detail)
                self.errors.append(f"UNPROTECTED: {detail}")
                self.notifier.unprotected(detail)
                continue

            log.info("  close %s netPos=%+d -> %s %d MKT", symbol, net, action, qty)
            if self.dry_run:
                continue
            try:
                self.broker.market_close(
                    self.account_id, self.account_name, symbol, action, qty
                )
                self.flattened += 1
            except requests.RequestException as exc:
                msg = f"close order rejected for {symbol} (netPos {net:+d}): {exc}"
                log.error(msg)
                self.errors.append(msg)

    def _verify_flat(self) -> list[dict]:
        """Re-read from the broker. Local belief is not evidence."""
        try:
            return self.broker.open_positions(self.account_id)
        except requests.RequestException as exc:
            log.error("Could not verify flat: %s", exc)
            self.errors.append(f"verification read failed: {exc}")
            # Treat an unverifiable book as not-flat: we would rather raise a
            # false alarm than stay quiet about a possibly naked position.
            return [{"contractId": None, "netPos": None,
                     "_note": "verification read failed"}]

    @staticmethod
    def _describe(pos: dict) -> str:
        return (f"contractId={pos.get('contractId')} "
                f"netPos={pos.get('netPos')}"
                + (f" ({pos['_note']})" if pos.get("_note") else ""))

    # -- orchestration ----------------------------------------------------

    def run(self) -> bool:
        """Returns True if the run completed (and the day should be marked done)."""
        self.connect()

        orders = self.broker.open_orders(self.account_id)
        positions = self.broker.open_positions(self.account_id)
        if not orders and not positions:
            log.info("Nothing to do — book is flat and no working orders.")
            return True

        self.cancel_all()
        self.flatten_all()

        if self.dry_run:
            log.info("[dry-run] complete — nothing was sent to the broker.")
            return False  # a dry run must never consume the day's state

        self._notify_summary()
        return True

    def _notify_summary(self) -> None:
        stamp = datetime.now(EXCHANGE_TZ).strftime("%Y-%m-%d %H:%M %Z")
        body = (f"{stamp}\n"
                f"cancelled {self.cancelled} order(s), "
                f"flattened {self.flattened} position(s)")
        if any(e.startswith("UNPROTECTED") for e in self.errors):
            return  # the priority-5 alert already went out; don't dilute it
        if self.errors:
            self.notifier.send(
                "Tester Failsafe Warning",
                body + "\n" + "\n".join(self.errors),
                priority=4, tags="warning",
            )
        else:
            self.notifier.send("Tester Failsafe Fired", body, tags="white_check_mark")


# --------------------------------------------------------------------------
# Configuration and gates
# --------------------------------------------------------------------------

REQUIRED_KEYS = [
    "TRVT_USER", "TRVT_PASS", "TRVT_CID", "TRVT_SECRET",
    "TRVT_ACCOUNT_NAME", "TRVT_DEVICE_ID", "TRVT_BASE_URL",
]


def load_config() -> dict[str, str]:
    if not ENV_PATH.exists():
        raise FailsafeError(
            f"Connector .env not found at {ENV_PATH}.\n"
            "The failsafe expects the Tradovate Connector to be installed at "
            f"{CONNECTOR_DIR} (the installer's default location). If you moved "
            "the connector, either move it back or set FAILSAFE_CONNECTOR_DIR "
            "in the failsafe's systemd unit to point at the directory holding "
            "your .env file."
        )
    cfg = {k: v for k, v in dotenv_values(ENV_PATH).items() if v is not None}
    missing = [k for k in REQUIRED_KEYS if not cfg.get(k)]
    if missing:
        raise FailsafeError(
            f"{ENV_PATH} is missing required field(s): {', '.join(missing)}"
        )
    return cfg


def setup_logging() -> None:
    log.setLevel(logging.INFO)
    fmt = logging.Formatter("%(asctime)s %(levelname)s %(message)s")
    # stdout -> journald
    stream = logging.StreamHandler(sys.stdout)
    stream.setFormatter(fmt)
    log.addHandler(stream)
    try:
        CONNECTOR_DIR.mkdir(parents=True, exist_ok=True)
        rotating = logging.handlers.RotatingFileHandler(
            LOG_PATH, maxBytes=1_000_000, backupCount=3
        )
        rotating.setFormatter(fmt)
        log.addHandler(rotating)
    except OSError as exc:
        log.warning("Could not open log file %s: %s (journald only)", LOG_PATH, exc)


def confirm_live_force(cfg: dict[str, str], args) -> None:
    """Guard the manual --force path on a live account.

    This is NOT the demo/live guard we ruled out of scope: the scheduled
    failsafe fires on live accounts without complaint, by design. This covers
    only a human forcing an immediate flatten on real money.
    """
    if "live.tradovateapi.com" not in cfg["TRVT_BASE_URL"]:
        return
    if args.dry_run:
        return
    if args.yes_live:
        log.warning("--yes-live given: forcing a flatten on a LIVE account.")
        return
    if not sys.stdin.isatty():
        raise FailsafeError(
            "--force on a LIVE account requires --yes-live when run "
            "non-interactively. Refusing."
        )
    print(f"\n*** LIVE ACCOUNT: {cfg['TRVT_ACCOUNT_NAME']} ***")
    print("This will cancel all orders and market-close all positions NOW.")
    if input("Type FLATTEN to proceed: ").strip() != "FLATTEN":
        raise FailsafeError("Not confirmed — aborting.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Tester EOD failsafe.")
    parser.add_argument("--dry-run", action="store_true",
                        help="Read everything, place nothing.")
    parser.add_argument("--force", action="store_true",
                        help="Bypass the weekday, time-window and once-per-day "
                             "gates. Never set by anything but this flag.")
    parser.add_argument("--yes-live", action="store_true",
                        help="Non-interactive confirmation for --force on a "
                             "live account.")
    args = parser.parse_args()

    setup_logging()
    notifier = Notifier(None)  # replaced once config loads

    try:
        cfg = load_config()
        notifier = Notifier(
            cfg.get("NTFY_TOPIC_FAILSAFE"),
            cfg.get("NTFY_SERVER", "https://ntfy.sh"),
        )

        if cfg.get("FAILSAFE_ENABLED", "true").strip().lower() != "true":
            log.info("FAILSAFE_ENABLED is not true — exiting.")
            return 0

        hh, mm = parse_failsafe_time(cfg.get("FAILSAFE_TIME", DEFAULT_FAILSAFE_TIME))
        now_ct = datetime.now(EXCHANGE_TZ)
        today = now_ct.strftime("%Y-%m-%d")
        log.info("Now %s (%s), window opens %02d:%02d, dry_run=%s force=%s",
                 now_ct.strftime("%Y-%m-%d %H:%M:%S %Z"), EXCHANGE_TZ.key,
                 hh, mm, args.dry_run, args.force)

        if args.force:
            confirm_live_force(cfg, args)
            log.warning("--force: bypassing weekday, window and state gates.")
        else:
            if not is_weekday(now_ct):
                log.info("Weekend in %s — exiting.", EXCHANGE_TZ.key)
                return 0
            if read_state() == today:
                log.info("Already completed today (%s) — exiting.", today)
                return 0
            phase = window_state(now_ct, hh, mm)
            if phase == "before":
                log.info("Before the action window — exiting.")
                return 0
            if phase == "after":
                # The window closed and we never completed. Say so once, then
                # stop for the day rather than flattening into positions the
                # tester may have opened after the window.
                log.error("Action window closed without a completed run.")
                notifier.send(
                    "Tester Failsafe Error",
                    f"{today}: the failsafe did not complete inside its "
                    f"{WINDOW_MINUTES}-minute window. Check the account "
                    "manually for open orders or positions.",
                    priority=5, tags="rotating_light",
                )
                write_state(today)
                return 1

        failsafe = Failsafe(cfg, notifier, dry_run=args.dry_run)
        completed = failsafe.run()
        if completed and not args.force:
            write_state(today)
        return 0 if not failsafe.errors else 1

    except FailsafeError as exc:
        log.error("%s", exc)
        notifier.send("Tester Failsafe Error", str(exc), priority=5,
                      tags="rotating_light")
        return 1
    except Exception as exc:  # noqa: BLE001 - last-resort net
        log.exception("Unhandled error")
        notifier.send("Tester Failsafe Error",
                      f"Unhandled error: {exc!r}. State NOT recorded; the next "
                      "hourly run will retry if still inside the window.",
                      priority=5, tags="rotating_light")
        return 1


if __name__ == "__main__":
    sys.exit(main())
