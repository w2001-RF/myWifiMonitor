# Contributing to WifiMonitor

Thanks for your interest! WifiMonitor is a single-file PowerShell web dashboard
that monitors Wi-Fi health on **Windows**, with no install and no admin required
(except for the optional LAN-sharing mode).

## Getting started

```powershell
git clone <your-fork-url>
cd WifiMonitor
.\Start-WifiMonitor.bat          # or: powershell -ExecutionPolicy Bypass -File WifiMonitor.ps1
```

Copy `.env.example` to `.env` if you want the router-admin features. **Never commit
`.env`** — it holds credentials and is already in `.gitignore`.

## Running the tests

Zero dependencies (no Pester needed):

```powershell
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1          # unit + live + perf
powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Unit    # fast, no server
```

Please keep the suite green and add tests for new behavior. See `tests\README.md`.
`WifiMonitor.ps1 -SelfTest` loads every function without starting the server, which
is how the unit tests exercise the code.

## Code layout

- `WifiMonitor.ps1` — everything: the Windows collector (inside the `$CollectorCode`
  here-string), history persistence, LAN tools, router helpers, and the HTTP server.
- `index.html` — the dashboard (vanilla JS, no build step). Includes the i18n layer.
- `tests\` — the test harness and the unit/live/perf suites.

## Conventions

- **Windows PowerShell 5.1 compatibility is required.** In particular, never wrap a
  `List[object]` of `[ordered]` dictionaries in `@()` — it throws "the argument types
  do not match" on 5.1. Iterate the list directly. (This bug bit the collector hard.)
- Keep the dashboard dependency-free and the server localhost-only by default.
- Run `node -e` syntax checks or load the page before sending UI changes.

## Porting to Linux / macOS

Wi-Fi collection is currently Windows-only (`netsh wlan`). A cross-platform port is
very welcome — see [docs/PORTING.md](docs/PORTING.md) for the plan and the exact
platform commands to wire in. Please mark new platform code clearly and note what
you were able to test it on.

## Pull requests

- One focused change per PR, with a clear description.
- Keep the tests passing; add coverage for new logic.
- By contributing you agree your work is licensed under the project's MIT License.
