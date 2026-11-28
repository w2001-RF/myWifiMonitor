# WiFi Monitor

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE) · Windows (full) · Linux/macOS (port in progress — see [docs/PORTING.md](docs/PORTING.md)) · English / Français / العربية

A local web dashboard that monitors your Wi-Fi networks on any Windows 10/11 laptop. It shows live KPIs, a health score, history, nearby networks and channel congestion.

It uses only what Windows already has (PowerShell 5.1, `netsh`, .NET), so there is nothing to install, no admin rights are needed, and it works offline. By default the dashboard is served on `http://localhost` only, so it is never exposed to the network — pass `-Lan` to share it with the whole local network (see [Share on the local network](#share-on-the-local-network)).

## Start it

1. Copy the `WifiMonitor` folder anywhere on the laptop (for example `Documents\WifiMonitor`).
2. Double-click **`Start-WifiMonitor.bat`**.
3. The dashboard opens at <http://localhost:8787>. Keep the black window open while you monitor, and press `Ctrl+C` in it to stop.

If Windows SmartScreen warns about the `.bat` file, click **More info → Run anyway**.

**Windows 11 (24H2 and later):** network names and the nearby scan need location access for desktop apps. Go to **Settings → Privacy & security → Location**, then turn on **Location services** and **Let desktop apps access your location**. The dashboard shows a banner when this setting is missing.

## What it measures (every 10 s by default)

| KPI | How it is measured | Good |
|---|---|---|
| Signal (dBm and %) | `netsh wlan show interfaces` | ≥ -67 dBm |
| Link rate rx/tx (Mbps) | negotiated PHY rate from netsh | ≥ 100 Mbps |
| Router latency, loss, jitter | 4 pings to the default gateway | < 30 ms, 0 % |
| Internet latency, loss, jitter | 4 pings to 1.1.1.1 (a TCP connection to port 443 is used instead when ping is blocked) | < 80 ms |
| DNS lookup time | lookup of a random name, which bypasses the local cache | < 100 ms |
| Band, channel, standard, security | netsh | 5/6 GHz, non-DFS, WPA2/3 |
| Nearby networks (every 60 s) | `netsh wlan show networks mode=bssid` | – |
| Speed test (on demand) | 25 MB download and 8 MB upload with speed.cloudflare.com | – |

**Health score (0–100):** a weighted mix of signal (25), packet loss (20), internet latency (15), router latency (10), jitter (10), link rate (10) and DNS (10).

**Events log:** disconnections, reconnections, roaming between access points, channel changes, weak signal, packet loss, slow router and DNS failures.

**Recommendations** are generated from these numbers. Examples: use 5 GHz, avoid an overlapping or DFS channel, move closer to the router, the bottleneck is the internet line rather than Wi-Fi, slow DNS.

**Your networks** compares every Wi-Fi network the laptop was connected to over the selected range, such as home, office and phone hotspot.

## Devices on this network

A card at the bottom of the dashboard inventories your LAN and lets you poke at any device on it. It is meant for a network you administer.

**Scan network** pings every address in your subnet, then reads the ARP table. Devices that ignore ping still show up, because answering ARP is not optional on a LAN — they are tagged `ARP only`. A /24 takes about two seconds. Opening the dashboard does *not* scan; nothing touches the network until you press the button.

Each row shows the address, the reverse-DNS name (many devices have none), the MAC, a vendor guess, round-trip time, and tags for `Router / gateway`, `This computer` and `random MAC`. That last one means a locally administered address — a randomized privacy MAC rather than a factory one, which phones and recent laptops use by default, so the same device may appear under a new MAC after it reconnects.

| Tool | What it does |
|---|---|
| **Ports** (per row) or **Port check** | Opens TCP connections to a list of ports and reports which answer. Blank means a common-service list; you can give your own, for example `22,80,443,8000-8100` (up to 1024 ports). With **Read banners** on, it reads the service's greeting — an SSH or FTP version string — and sends an HTTP `HEAD` to web ports. |
| **TCP connect** | A one-shot netcat: connect, optionally send a payload, read the reply, close. `\n`, `\r`, `\t` and `\xNN` in the payload are expanded, so an HTTP request fits on one line. Output switches between text and hex. For a genuinely interactive session, **Copy shell command** gives you the `ncat` line (and a PowerShell equivalent) to run in a terminal. |
| **Router admin** | Signs in to the admin page with a form POST using the credentials in `.env`, and reports the method it detected, whether the session was established, the page title and any message the router returned. |

**Targets are restricted to private address space** (RFC1918, CGNAT `100.64/10`, link-local, loopback). Pointing the port check or TCP tool at a public address returns an error. Pass `-AllowAnyTarget` if you need to reach beyond your own network, and `-NoLanTools` to remove the whole card and its endpoints.

Scans run in the web server's single thread, so the dashboard pauses for the second or two a scan takes.

**MAC vendors:** a short built-in list covers the brands common on a home or office LAN; everything else shows `–`. For full coverage, download the IEEE registry as CSV from <https://standards-oui.ieee.org/oui/oui.csv> and save it as `%LOCALAPPDATA%\WifiMonitor\oui.csv`. It is picked up at the next start.

## Traffic & bandwidth

When router credentials are present (see below), a **Traffic & bandwidth** panel appears in the device card. **Start monitoring** polls the router's admin session every 3 seconds and shows:

- **Internet total** — real download/upload throughput in bits per second, from the router's WAN interface byte counters differentiated between polls. This is all devices combined.
- **This PC** — this laptop's real throughput, from the Windows NIC counters.
- **Per Wi-Fi client** — host name, IP, MAC, band and 802.11 mode, signal (RSSI), SNR, the negotiated **link rate** down and up, and how long it has been connected. A client on an old standard or 20 MHz width is tagged `slow`, since it holds the shared airtime longer.

**What "bandwidth of each device" can and cannot mean here.** There is no honest way to show the live bytes-per-second of *another* device from this laptop:

- On a **switched** network (any modern router), a device's traffic to the internet never reaches your laptop's network card. Nothing your laptop runs — netcat included — can see it. netcat opens connections; it does not sniff other hosts' traffic.
- The **F6600P's web UI has no per-device byte counter.** It reports each client's *link rate* (what the radio negotiated — a ceiling), signal and connection time, but not how much that client has actually transferred. This is a firmware limit.
- **SNMP**, which on some routers exposes per-host counters, is **not enabled** on this unit (UDP/161 is closed), and turning it on would need router changes plus an SNMP client installed as administrator — against this tool's no-install premise.

So the panel is deliberately honest: a device's row shows its link rate clearly labelled as a rate, not usage, and the only true throughput figures are the internet total and this PC. A device on a weak signal or an old standard is usually the real cause of a slow shared network, and that the panel does show.

The monitoring holds one admin session open and reuses it; if the router times the session out, it signs in again automatically. Because it uses the admin login, the same single-session caveat applies as under **Router credentials** below.

## Router credentials (`.env`)

If a `.env` file sits next to `WifiMonitor.ps1`, it is read at start:

```
ADMIN_LOGIN=admin
ADMIN_PASSWORD=your-router-password
ROUTER_URL=http://192.168.1.1/
```

`ROUTER_URL` is optional; the default gateway is used when it is absent.

**Sign in to router** logs in with an HTML form POST, which is what consumer routers actually use. It detects the scheme from the login page and reports which one it took:

| Scheme | How it signs in |
|---|---|
| `form-zte` | The ZTE flow (F660, F6600P and relatives), reproduced in four steps: load `/` for the `SID` session cookie, read `sess_token` from `/?_type=loginData&_tag=login_entry`, fetch a short-lived nonce from `…&_tag=login_token`, then POST `Username`, `_sessionTOKEN` and `Password = sha256(password + nonce)`. The plaintext password never goes on the wire. |
| `form` | A generic form post: the form holding the password field is located, its hidden inputs are carried over, and the credentials are submitted under the field names found in the HTML. |
| `basic` | Only when the router answers `401` with a `WWW-Authenticate` header — there is no form to fill in that case. |

Success is confirmed by re-requesting the admin page over the authenticated session and checking that the login form's own password field is gone. A "logout link" test is not used: on the F6600P the string `logUser` appears in the stylesheet of *both* pages, and the admin pages carry password inputs of their own for the WLAN keys, so either of those would misreport.

If the router is rate-limiting sign-ins after earlier failures, it reports the remaining lockout and **sends nothing**, so the dashboard does not deepen a lockout you are already in. A refused sign-in shows the router's own message.

**Copy username** and **Copy password** put the value on the Windows clipboard *from the monitor's own process*. The password is never put in an API response and never reaches the browser, so it cannot leak through the page.

The sign-in opens a real admin session on the router. Many models allow only one at a time, so signing in here may end a session you have open in a browser tab, and the reverse.

Keep in mind that `.env` holds the password in plain text, readable by anything running as your user. If this folder ever becomes a git repository, the included `.gitignore` keeps `.env` out of it.

## Options

Pass options after the `.bat` file name, or run the `.ps1` directly:

```
Start-WifiMonitor.bat -IntervalSec 5 -InternetTarget 8.8.8.8 -Port 9000
```

| Option | Default | Meaning |
|---|---|---|
| `-Port` | 8787 | Local port. The next free port is used if this one is busy. |
| `-IntervalSec` | 10 | Seconds between samples |
| `-ScanIntervalSec` | 60 | Seconds between nearby-network scans |
| `-InternetTarget` | 1.1.1.1 | Host used to measure internet latency |
| `-DnsTestDomain` | example.com | Domain used for the DNS timing test |
| `-HistoryHours` | 24 | Hours of history loaded into the dashboard |
| `-RetentionDays` | 30 | CSV files older than this are deleted |
| `-NoBrowser` | off | Do not open the browser at start |
| `-AllowAnyTarget` | off | Allow the port check and TCP tool to reach public addresses, not just your LAN |
| `-NoLanTools` | off | Remove the device list, port check and TCP tool, and their API endpoints |
| `-Lan` | off | Serve the dashboard to the whole local network instead of localhost only (needs admin once; see below) |
| `-Hostname` | myLocalWifiMonitor.it | The friendly name other machines use in `-Lan` mode |
| `-SelfTest` | off | Load every function without starting the server; used by the test suite |

## Data

Data is stored in `%LOCALAPPDATA%\WifiMonitor`:

- `history-YYYY-MM-DD.csv`: one row per sample, which you can open in Excel.
- `events.csv`: the events log.

The **Export CSV** button downloads the history loaded in the dashboard. To uninstall, delete the folder and `%LOCALAPPDATA%\WifiMonitor`.

## Start automatically at login (optional)

Press `Win+R`, type `shell:startup`, and press Enter. Create a shortcut to `Start-WifiMonitor.bat` there. In the shortcut's properties, set **Run: Minimized**, and add ` -NoBrowser` at the end of the target. Bookmark <http://localhost:8787> in your browser.

## Manual checks and router tuning

The dashboard tells you *what* is wrong over time. These steps help you confirm it by hand and then fix it in the router. Replace `192.168.1.1` with your own gateway if it differs — `ipconfig /all` reports it as **Default Gateway**.

### 1. Connection checks on your computer

Windows (Command Prompt):

```
ipconfig /all
netsh wlan show interfaces
ping 192.168.1.1 -n 20
ping 8.8.8.8 -n 20
nslookup google.com
```

macOS (Terminal):

```
ifconfig en0
/System/Library/PrivateFrameworks/Apple80211.framework/Versions/Current/Resources/airport -I
ping -c 20 192.168.1.1
ping -c 20 8.8.8.8
```

These show your signal strength, link speed, Wi-Fi channel and band, packet loss to the router versus to the internet, and whether DNS works. Comparing the two pings is the key step: loss to the router means a Wi-Fi problem, while loss only to `8.8.8.8` means the internet line is at fault.

Then run a speed test (fast.com or speedtest.net) twice — once near the router, once where you usually work. The gap between the two is what Wi-Fi is costing you.

### 2. Inside the router (<http://192.168.1.1>, admin)

Note these settings:

- **Wi-Fi band and channel:** 2.4 GHz and 5 GHz, and whether the channel is set to Auto or fixed
- **Channel width:** 20, 40, 80 or 160 MHz
- **Security mode:** WPA2, WPA3 or WEP
- **Firmware version**, and whether an update is available
- **Connected devices list:** look for any you don't recognize
- **WAN/DSL/fiber status:** line sync speed and uptime
- **WPS:** on or off
- **DNS servers** in use

### 3. Common optimizations to look for

- Use 5 GHz for nearby devices (faster) and keep 2.4 GHz for range and older devices.
- On 2.4 GHz, use channel 1, 6 or 11 with 20 MHz width. On 5 GHz, use 80 MHz if it's stable.
- Set security to WPA2-AES or WPA3, never WEP or TKIP.
- Turn off WPS, change the admin password, and update the firmware.
- Place the router centrally and in the open, away from microwaves, mirrors and thick walls.
- Optionally set DNS to 1.1.1.1 or 8.8.8.8 if name lookups are slow.

After changing a router setting, leave the dashboard running for an hour or so and compare the health score and the events log against the period before the change.

## Share on the local network

By default the server binds `localhost` only. To let **any machine on your network**
open the dashboard, use LAN mode:

1. Double-click **`Start-WifiMonitor-LAN.bat`** (it asks for administrator rights once,
   to open the Windows Firewall and bind all interfaces). Or run
   `powershell -ExecutionPolicy Bypass -File WifiMonitor.ps1 -Lan`.
2. The console prints three URLs — this PC, **by IP** (e.g. `http://192.168.1.20:8787/`)
   and **by name** (`http://myLocalWifiMonitor.it:8787/`).
3. To make the **name** work on every device, add one **local DNS / host entry in your
   router** mapping the name to this PC's IP:

   ```
   myLocalWifiMonitor.it   ->   192.168.1.20
   ```

   (Router admin → LAN / DHCP / DNS → "static DNS" / "host name" / "address reservation".)
   Until that entry exists, other machines can still use the by-IP URL. Change the name
   with `-Hostname mydash.lan`. Use `-Port 80` for a URL with no `:port`.

> **Security:** in LAN mode the dashboard **and its tools** (port scan, TCP/netcat, copy
> router password) are reachable by every device on the network. Only use it on a network
> you trust. It stays localhost-only unless you pass `-Lan`.

The **Devices on this network** card also lists **sub-networks** reachable through a
second router or access point, when this PC has a route to them, and tags routers/APs.

## Languages

The dashboard is available in **English, French (Français) and Arabic (العربية)**. Pick a
language from the selector in the top-right corner; Arabic switches the layout to
right-to-left. Your choice is remembered in the browser. (The long diagnostic
recommendations are currently English-only — contributions to translate them are welcome.)

## Tests

A zero-dependency test suite (no Pester) lives in `tests\`:

```powershell
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1          # unit + live + perf
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Unit    # fast, no server
```

See [tests/README.md](tests/README.md).

## Platform support

Windows 10/11 is fully supported today. The server, charts, ping/DNS probing and speed
test are cross-platform (PowerShell 7 + .NET), but Wi-Fi collection uses Windows `netsh`,
so Linux and macOS need a platform collector. The port is scoped in
[docs/PORTING.md](docs/PORTING.md) and contributions are welcome.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Please keep the test suite green and never commit
`.env`.

## License

[MIT](LICENSE).

## Notes

- **Company laptops:** if PowerShell scripts are blocked by IT policy (AppLocker or Constrained Language Mode), the script cannot run. Ask IT to allow it. Corporate networks often block ping to the internet; this is handled automatically.
- **Other languages:** `netsh` prints its labels in the Windows language. English, French, Spanish and German labels are recognized, with value-based fallbacks for other languages.
- **Speed test:** the test uses about 35 MB of data. Behind a proxy that blocks speed.cloudflare.com, it reports an error and everything else keeps working.
