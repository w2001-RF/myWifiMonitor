# WifiMonitor tests

Zero-dependency PowerShell test suite — **no Pester required**, runs on Windows
PowerShell 5.1 and PowerShell 7.

## Run

```powershell
# everything (unit + live + performance)
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1

# pick suites
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Unit
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Live -Perf

# live/perf server starts on this port (first free of N..N+9); default 8899
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Live -Port 9100
```

Exit code is non-zero if any test fails (CI-friendly).

## Suites

| File | What it covers |
|------|----------------|
| `Unit.Tests.ps1` | Pure functions: scoring, IP/mask math, private-IP classification, port-spec parsing, payload escaping, SHA-256, netsh field parsers, ZTE XML parsing, `.env` parsing, history aggregation. No network. |
| `Live.Tests.ps1` | Starts a real server and hits every endpoint; checks the CSRF and Host-header guards; verifies a real Wi-Fi sample from this machine and that the sample counter advances. |
| `Perf.Tests.ps1` | Times pure functions and endpoint latency (p50/p95); reports server memory. Thresholds are generous — they catch gross regressions, not micro-jitter. |

## How it works

`WifiMonitor.ps1 -SelfTest` loads every function **without** starting the
background collector or the web server, so the harness can dot-source it and call
functions directly. The live/perf suites launch a separate real server process
(`-NoBrowser -IntervalSec 2`) and shut it down afterwards.

Add a unit test by dropping an `It`/`Assert-*` block into `Unit.Tests.ps1`; the
helpers live in `_Harness.ps1`.
