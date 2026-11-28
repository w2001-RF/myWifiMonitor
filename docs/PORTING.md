# Porting WifiMonitor to Linux and macOS

WifiMonitor's **server, history, charts, ping/DNS probing, speed test and HTTP API
are already cross-platform** — they use .NET (`System.Net.*`) and PowerShell, which
run on PowerShell 7 on Linux and macOS. The only Windows-specific part is the
**Wi-Fi collector**, which shells out to `netsh wlan`.

To support another OS you implement the same handful of functions for that platform.
This document lists exactly what has to be replaced and the native commands to use.

## Platform support today

| Capability                         | Windows | Linux | macOS |
|------------------------------------|:------:|:-----:|:-----:|
| Dashboard / HTTP server            |   ✅   |  ✅*  |  ✅*  |
| Ping / latency / jitter / loss     |   ✅   |  ✅*  |  ✅*  |
| DNS lookup timing                  |   ✅   |  ✅*  |  ✅*  |
| Internet speed test                |   ✅   |  ✅*  |  ✅*  |
| LAN device discovery (ping + ARP)  |   ✅   |  ⚠️   |  ⚠️   |
| **Wi-Fi SSID/BSSID/signal/rate**   |   ✅   |  ❌   |  ❌   |
| Nearby-network scan                |   ✅   |  ❌   |  ❌   |
| Saved Wi-Fi profiles               |   ✅   |  ❌   |  ❌   |

`*` works on PowerShell 7 but is not yet tested on that OS. ⚠️ ARP/`arp -a` output
parsing differs per OS. ❌ needs a platform collector (below).

## What to replace

All of these live inside the `$CollectorCode` here-string in `WifiMonitor.ps1`.
Add an OS switch (`$IsWindows` / `$IsLinux` / `$IsMacOS` are built into PS 7) and
provide a per-platform implementation that returns the **same shape** as today:

- `Get-WlanInterfaces` → `@{ interfaces = <list of ordered dicts>; locationBlocked = $false }`
  where each interface has: `name, description, mac, state, connected, ssid, bssid,
  radio, auth, cipher, band, channel, rx, tx, signal, rssi`.
- `Get-WlanScan` → nearby networks (same structure as the Windows parser emits).
- `Get-WlanProfiles` → an array of saved SSID names (optional; return `@()` if N/A).

Keep `Get-FieldName`, `ConvertTo-Num`, `ConvertTo-Band`, `Get-HealthScore`,
`Measure-Ping`, `Measure-Dns` as-is — they are already platform-neutral.

### Linux sources

- **Current connection:** `nmcli -t -f ACTIVE,SSID,BSSID,CHAN,FREQ,RATE,SIGNAL,SECURITY dev wifi`
  (the active row), or `iw dev <iface> link` + `iw dev <iface> info`.
- **Signal in dBm:** `/proc/net/wireless`, or `iw dev <iface> station dump`.
- **Nearby scan:** `nmcli -t -f SSID,BSSID,CHAN,FREQ,SIGNAL,SECURITY dev wifi list`
  (or `iw dev <iface> scan`, which usually needs root).
- **Saved profiles:** `nmcli -t -f NAME connection show`.
- **Interface name:** `iw dev` or `ls /sys/class/net/*/wireless`.
- Convert `nmcli` SIGNAL (0–100%) to dBm with the same `rssi = signal/2 - 100`
  approximation already used for Windows percentages.

### macOS sources

- **Current connection + nearby scan:** `/System/Library/PrivateFrameworks/Apple80211.framework/Versions/Current/Resources/airport -I`
  and `airport -s`. Note: `airport` is deprecated/less reliable on recent macOS.
- **Newer macOS:** `wdutil info` (needs sudo) or
  `system_profiler SPAirPortDataType` for the current link and nearby networks.
- **RSSI/noise/rate:** `airport -I` returns `agrCtlRSSI`, `agrCtlNoise`,
  `lastTxRate`, `maxRate`, `channel`.
- macOS hides BSSID/SSID from CLI tools unless Location Services permission is
  granted to the terminal — mirror the existing `locationBlocked` handling.

### LAN tools (ARP)

`Get-ArpNeighbors` parses `arp -a`. The IP/MAC regex already tolerates most formats,
but verify against Linux (`ip neigh show`) and macOS (`arp -a -n`) output and extend
the parser if needed. `Invoke-PingSweep`, `Resolve-PtrNames`, port scan and the
TCP probe use .NET and are portable as-is.

## Suggested structure

Keep one entry script. Inside `$CollectorCode`, dispatch:

```powershell
function Get-WlanInterfaces {
    if     ($IsLinux)            { return Get-WlanInterfacesLinux }
    elseif ($IsMacOS)           { return Get-WlanInterfacesMac }
    else                        { return Get-WlanInterfacesWindows }   # current body
}
```

Add tests in `tests\Unit.Tests.ps1` for any new parser using captured sample output
(the Windows parsers are tested this way via `Get-FieldName` / `ConvertTo-*`).

## Running on PowerShell 7 (any OS)

```bash
pwsh -File WifiMonitor.ps1 -NoBrowser
```

The server and all the network probes should come up; the Wi-Fi card will be empty
until a platform collector is wired in.
