# FAILSAFE.md — the End-of-Day Failsafe

**In one sentence:** every weekday at 15:10 Chicago time, this cancels all
working orders and closes all open positions on your Tradovate account, so
nothing is left running overnight by accident.

---

## Why it exists

The connector places orders and brackets, but it does **not** close positions
when the AlKa indicator reaches its end-of-day settlement. The indicator's
settlement is internal bookkeeping — it updates its own records, but nothing
actually closes at the broker.

The practical consequence: a position can sit open all night while the
strategy believes it is flat. An overnight gap against that position is real
money, and nobody is watching at 3am.

The failsafe is the backstop. It is time-driven and unconditional — it fires
whether or not the connector is working, whether or not the indicator sent
anything, whether or not the network behaved. That independence is the point.

---

## What it actually does

At 15:10 Chicago time, Monday to Friday:

1. Cancels every working order on your account
2. Waits for the broker to confirm those cancellations
3. Market-closes every open position
4. Checks with the broker that you are actually flat
5. Sends a push notification saying what it did

If your account is already flat and has no working orders, it does nothing and
stays silent. Most days, that is what happens.

### ⚠️ It closes everything on the account

The failsafe does not know which trades came from the connector and which you
placed yourself. **If you have a manual position open at 15:10, it gets closed
too.** If you swing trade or hold anything overnight on the same account,
either change the time (below), turn the failsafe off (below), or use a
different account for those trades.

---

## Notifications — set this up

You get a push notification whenever the failsafe acts. Silence means it had
nothing to do.

1. Install the **ntfy** app (free, iOS and Android)
2. Tap **Subscribe to topic**
3. Paste the topic the installer printed. To find it again:

   ```bash
   grep NTFY_TOPIC_FAILSAFE ~/tradovate/.env
   ```

4. Test that it actually reaches your phone:

   ```bash
   curl -d "test buzz" ntfy.sh/$(grep NTFY_TOPIC_FAILSAFE ~/tradovate/.env | cut -d= -f2)
   ```

   If your phone doesn't buzz, fix it now. An alert channel nobody receives is
   worse than none, because you will believe you are being told.

### What the notifications mean

| Title | Meaning |
|---|---|
| **Tester Failsafe Fired** | Normal. It cancelled and/or closed things, and verified you are flat. |
| **Tester Failsafe Warning** | It acted, but something was untidy — e.g. a cancellation the broker didn't confirm in time. Worth a look at your account. |
| **Tester Failsafe Error** | It could not run. Usually credentials or a Tradovate outage. Check your account by hand. |
| **POSITION UNPROTECTED** | **Act now.** It cancelled your brackets but could not close the position, so you have an open position with no stop. Open Tradovate and close it yourself. |

That last one is the only alert designed to wake you up. If you see it, do not
wait for the next run — the protective orders are already gone.

---

## Changing the time

The default is 15:10 Chicago (CME's settle plus five minutes). To change it,
edit `~/tradovate/.env`:

```bash
nano ~/tradovate/.env
```

Find `FAILSAFE_TIME` and set it to any `HH:MM` in 24-hour Chicago time:

```
FAILSAFE_TIME=16:45
```

Save with Ctrl+O, Enter, then Ctrl+X. No restart needed — the next hourly
wake-up reads the new value.

Times are **always** Chicago time, whatever your server or your own timezone
is. This is deliberate: the exchange's clock is the one that matters, and it
handles daylight saving correctly on its own.

If the value is malformed, the failsafe refuses to run and alerts you rather
than guessing at a different time.

---

## Turning it off

```bash
nano ~/tradovate/.env
```

Set:

```
FAILSAFE_ENABLED=false
```

It stays installed but does nothing. To turn it back on, set `true` again.

To remove it entirely:

```bash
sudo systemctl disable --now eod-failsafe.timer
sudo rm /etc/systemd/system/eod-failsafe.{service,timer}
sudo systemctl daemon-reload
rm -rf ~/failsafe
```

---

## Checking it's working

**Is the timer scheduled?**

```bash
systemctl list-timers eod-failsafe.timer --no-pager
```

Shows the next wake-up. It wakes hourly; it only *acts* inside its window.

**What has it been doing?**

```bash
tail -30 ~/tradovate/failsafe.log
```

Most hours log a line and exit. A normal trading day shows one run that either
did something or said "nothing to do".

**Test it right now, without placing any orders:**

```bash
cd ~/tradovate && source venv/bin/activate
python3 ~/failsafe/eod_failsafe.py --dry-run --force
```

`--dry-run` places nothing; `--force` skips the day/time checks so it runs
immediately. It will print exactly what it *would* cancel and close. This is
completely safe at any time, on any account, and it is the best way to confirm
your credentials and account name are right.

**Test it for real** (do this once, on demo): leave one small position open,
then run the same command **without** `--dry-run`. Watch the position close.
An untested failsafe is not a failsafe — its entire value is certainty.

---

## Why it wakes up every hour

The timer fires hourly at :10; the script checks the Chicago clock and exits
silently unless it is between 15:10 and 16:10. Two reasons it works this way:

- **Daylight saving.** A fixed UTC alarm drifts an hour twice a year. Waking
  often and checking the real Chicago time is correct year-round.
- **Retry.** If Tradovate is unreachable at 15:10, the 16:10 wake-up tries
  again while the window is still open.

After 16:10 it stops trying for the day, and tells you it didn't complete. It
will not fire at 9pm into a position you opened deliberately at 6pm.

---

## When something goes wrong

**No notification ever arrives.** Test the topic with the `curl` command above.
If that buzzes but the failsafe doesn't, check `~/tradovate/failsafe.log`.

**"Connector .env not found".** The failsafe expects the connector at
`~/tradovate`. If you moved it, move it back or point `FAILSAFE_CONNECTOR_DIR`
at the new location in `/etc/systemd/system/eod-failsafe.service`.

**"TRVT_ACCOUNT_NAME matched no account" / "matched N accounts".** The account
name in your `.env` doesn't resolve to exactly one Tradovate account. The
error message lists the account names available on your login — copy the right
one into `.env`. The failsafe refuses to guess, on purpose.

**Authentication fails.** Same credentials the connector uses, so if the
connector is also failing, fix that first. If Tradovate mentions a captcha, log
into trader.tradovate.com once in a browser, wait an hour, and try again.

**It closed a trade I wanted to keep.** It is working as designed — it closes
everything on the account. Change `FAILSAFE_TIME`, disable it, or move
discretionary trades to a different account.

Still stuck after a couple of tries? Open an issue on the connector-installer
repo with the relevant lines from `~/tradovate/failsafe.log`. Never paste your
`.env` — it contains your credentials.
