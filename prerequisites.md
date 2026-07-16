# Prerequisites

Before running the installer, you need to complete two things that can't be automated: creating an AWS Lightsail server and getting Tradovate API credentials.

This checklist walks through both. Budget about 30 minutes for the first time.

---

## Part 1 — AWS Lightsail Instance

### 1.1 Create an AWS account

If you already have one, skip to 1.2.

Go to **https://aws.amazon.com** and click **Create an AWS Account**. You'll need:
- An email address
- A credit card (required even for free tier)
- A phone number for verification

Choose the **Basic Support** plan (free).

### 1.2 Create a Lightsail instance

1. Log in to AWS and search for **Lightsail** in the top search bar
2. Click **Create instance**
3. Settings:
   - **Region:** US East (N. Virginia) — us-east-1
   - **Platform:** Linux/Unix
   - **Blueprint:** OS Only → Ubuntu 24.04 LTS
   - **Plan:** $5/month (1 GB RAM, 2 vCPU, 40 GB SSD)
   - **Name:** `tradovate-connector` (or any name you'll recognize)
4. Click **Create instance**
5. Wait 60-90 seconds until the instance shows a green dot and "Running"

### 1.3 Attach a static IP

Static IPs stay the same forever. Without one, your webhook URL would change if the instance restarted.

1. Click on your instance name to open its detail page
2. Click the **Networking** tab
3. Find the **Public IPv4** section
4. Click **Create static IP** and name it (e.g., `tradovate-static-ip`)
5. Attach it to your instance

**Write down the static IP address.** You'll need it later for TradingView.

### 1.4 Open the firewall for webhooks

1. Still on the Networking tab, scroll to **IPv4 Firewall**
2. Click **Add rule**
3. Settings:
   - **Application:** HTTP
   - **Protocol:** TCP
   - **Port:** 80
   - **Source:** Any IPv4
4. Click **Create**

You should now see two rules: SSH (port 22) and HTTP (port 80).

### 1.5 Connect via SSH

1. Go back to the **Connect** tab
2. Click the orange **Connect using SSH** button
3. A terminal opens in your browser with the `ubuntu@ip-...:~$` prompt

You're in. This is where you'll run the installer.

---

## Part 2 — Tradovate API Access

### 2.1 Fund your Tradovate account

Tradovate requires your account to be funded with at least **$1,000** before they'll enable API Access. This is their rule, not something the installer can change.

- Log into your Tradovate account
- Fund it with at least $1,000

### 2.2 Enable API Access

1. In the Tradovate web app, go to **Settings**
2. Click **API Access**
3. Subscribe to the $25/month API Access add-on
4. Wait for it to show as **Active**

### 2.3 Generate an API key

1. Still under Settings → API Access, click **Generate API Key**
2. Name the key (e.g., `tradovate-connector`)
3. On the popup, you'll see:
   - **CID** (an integer like 12345)
   - **Secret** (a UUID like 00000000-0000-0000-0000-000000000000)

**CRITICAL:** The Secret is shown ONLY ONCE. Save both the CID and Secret somewhere safe immediately. If you lose the Secret, you must revoke the key and generate a new one.

### 2.4 About the password

The installer will ask for your Tradovate password. Use your **regular Tradovate login password** — the same one you use to log into trader.tradovate.com. There is no separate "API password" to set up.

**Note when running the installer:** When the installer prompts for your password, your typing will not appear on screen. This is normal — a security feature. Just type carefully and press Enter.

### 2.5 Set API key permissions

Newly generated keys have all permissions denied. You must enable them.

1. Click **Edit** next to your API key
2. Click **Change Permissions**
3. Set these dropdowns:
   - **Contract Library:** Read
   - **Orders:** Full Access
   - **Positions:** Read
   - **Account Information:** Read
   - **Your User Information:** Read
   - **Account Risk Settings:** Read

   Leave Alerts, Market Data, and Chat as Denied.
4. Click **Update**

### 2.6 Find your account name

You need to know your Tradovate account name (the string that appears in the account switcher).

- **Demo accounts** look like: `DEMO12345678`
- **Live accounts** have your custom name

Find it in the Tradovate app - it's shown in the top-right account selector.

---

## Part 3 — TradingView Configuration

Before the connector can receive alerts, you need to configure the AlKa Systems Trader indicator on your TradingView chart.

### 3.1 Enable Broker Execution mode in AlKa

In the AlKa indicator settings, find the section called **Order Signal Setup**. Set the **Order Signal Setup** dropdown to **Broker Execution** (not Disabled, not Indicator Compute).

This is what tells AlKa to emit the full JSON webhook payload the connector needs. If this is not set correctly, no orders will flow through even if everything else works.

### 3.2 Configure your TradingView alert

Create an alert on your chart with the AlKa indicator selected. In the alert's Notification settings:

- Check the **Webhook URL** box
- Paste your webhook URL: `http://YOUR_STATIC_IP/webhook` (replace YOUR_STATIC_IP with your actual Lightsail IP)

**You do NOT need to paste the API key anywhere in the alert.** The AlKa indicator constructs the full JSON payload automatically, including the API key, when Broker Execution mode is enabled.

Set the alert's expiration to **Open-ended** if your TradingView plan supports it (Pro and above).


---

## Summary — What You Need Before Running the Installer

Have these ready:

- [ ] Static IP address of your Lightsail instance
- [ ] SSH access to the instance (browser SSH is fine)
- [ ] Tradovate login username
- [ ] Tradovate login password (same one you use to log into trader.tradovate.com)
- [ ] Tradovate CID (integer)
- [ ] Tradovate Secret (UUID)
- [ ] Tradovate account name (e.g. DEMO12345678)
- [ ] Chosen: demo or live account for testing (demo recommended)
- [ ] AlKa Systems Trader indicator loaded on your TradingView chart with **Order Signal Setup** set to **Broker Execution**

Once you have all of these, connect via SSH and run:
