<#
.SYNOPSIS
    Test runner for WifiMonitor. Zero dependencies (no Pester).

.DESCRIPTION
    - Unit  : dot-sources WifiMonitor.ps1 -SelfTest and tests the pure functions.
    - Live  : starts a real server on a spare port and hits the HTTP endpoints.
    - Perf  : times pure functions and endpoint latency against that server.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1            # all suites
    powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Unit      # unit only
    powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -Live -Perf
#>
[CmdletBinding()]
param(
    [switch]$Unit,
    [switch]$Live,
    [switch]$Perf,
    [int]$Port = 8899
)

$ErrorActionPreference = 'Stop'
$here   = Split-Path -Parent $MyInvocation.MyCommand.Path
$root   = Split-Path -Parent $here
$script = Join-Path $root 'WifiMonitor.ps1'

# No switch given => run everything.
if (-not ($Unit -or $Live -or $Perf)) { $Unit = $true; $Live = $true; $Perf = $true }

. (Join-Path $here '_Harness.ps1')
Reset-Results

# Capture the requested port BEFORE dot-sourcing: the script's own param block
# binds $Port = 8787 in this scope and would otherwise clobber our choice.
$script:StartPort = $Port

# --- Load the functions under test (SelfTest = no collector, no server) -------
Write-Host "Loading WifiMonitor.ps1 -SelfTest ..." -ForegroundColor DarkGray
. $script -SelfTest

# --- Start a live server if Live or Perf suites are requested -----------------
$script:ServerProc = $null
$script:ServerPid  = $null
$script:BaseUrl    = $null
$usedPort = $Port

function Start-TestServer {
    for ($p = $script:StartPort; $p -lt ($script:StartPort + 10); $p++) {
        $psExe = (Get-Process -Id $PID).Path   # same host (powershell.exe or pwsh.exe)
        $args  = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"",
                   '-Port', $p, '-IntervalSec', '2', '-NoBrowser')
        $proc = Start-Process -FilePath $psExe -ArgumentList $args -PassThru -WindowStyle Hidden
        # Wait for /api/status to answer on this port.
        $base = "http://localhost:$p"
        $ok = $false
        $deadline = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $deadline) {
            if ($proc.HasExited) { break }
            try { Invoke-RestMethod -Uri "$base/api/status" -TimeoutSec 3 | Out-Null; $ok = $true; break }
            catch { Start-Sleep -Milliseconds 400 }
        }
        if ($ok) {
            $script:ServerProc = $proc
            $script:ServerPid  = $proc.Id
            $script:BaseUrl    = $base
            $script:usedPort   = $p
            return $true
        }
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
    }
    return $false
}

function Stop-TestServer {
    if ($script:ServerProc -and -not $script:ServerProc.HasExited) {
        try { $script:ServerProc.Kill() } catch {}
        try { $script:ServerProc.WaitForExit(5000) | Out-Null } catch {}
    }
}

try {
    if ($Unit) {
        . (Join-Path $here 'Unit.Tests.ps1')
    }

    if ($Live -or $Perf) {
        Write-Host "Starting live test server on port $($script:StartPort)+ ..." -ForegroundColor DarkGray
        if (-not (Start-TestServer)) {
            Write-Host "  [FAIL] could not start a live server on ports $($script:StartPort)-$($script:StartPort+9)" -ForegroundColor Red
            $script:WM.Fail++
            $script:WM.Fails.Add('Runner :: start live server -> no free port / server did not come up')
        } else {
            Write-Host ("  server up at {0} (pid {1})" -f $script:BaseUrl, $script:ServerPid) -ForegroundColor DarkGray
            if ($Live) { . (Join-Path $here 'Live.Tests.ps1') }
            if ($Perf) { . (Join-Path $here 'Perf.Tests.ps1') }
        }
    }
} finally {
    Stop-TestServer
}

$pass = Write-Summary
exit ([int](-not $pass))
