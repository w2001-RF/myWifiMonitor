# -----------------------------------------------------------------------------
# Performance tests. Needs the SelfTest functions in scope AND a running server
# ($script:BaseUrl / $script:ServerPid set by the runner). Thresholds are
# deliberately generous — these catch gross regressions, not micro-jitter.
# Measured numbers are always printed so you can watch trends.
# -----------------------------------------------------------------------------

function Measure-Ms([scriptblock]$Body) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & $Body | Out-Null
    $sw.Stop()
    return $sw.Elapsed.TotalMilliseconds
}
function Get-Percentile([double[]]$Values, [int]$P) {
    $s = $Values | Sort-Object
    $idx = [math]::Min($s.Count - 1, [math]::Max(0, [int][math]::Ceiling($P / 100.0 * $s.Count) - 1))
    return $s[$idx]
}

Describe 'Perf: pure functions' {
    It 'Get-HealthScore: 5000 calls under 1500 ms' {
        $s = @{ connected = $true; rssi = -55; rx = 300; gwLatency = 3; netLatency = 20; tcpLatency = $null
                icmpBlocked = $false; gwLoss = 0; netLoss = 0; gwJitter = 2; netJitter = 2; dnsMs = 20; dnsOk = $true }
        $ms = Measure-Ms { for ($i = 0; $i -lt 5000; $i++) { [void](Get-HealthScore $s) } }
        Write-Host ("        Get-HealthScore x5000 = {0:N0} ms ({1:N3} ms/call)" -f $ms, ($ms / 5000)) -ForegroundColor DarkGray
        Assert-True ($ms -lt 1500) ("too slow: {0:N0} ms" -f $ms)
    }
    It 'Expand-PortSpec 1-1024 under 150 ms' {
        $ms = Measure-Ms { [void](Expand-PortSpec '1-1024' 1024) }
        Write-Host ("        Expand-PortSpec 1-1024 = {0:N1} ms" -f $ms) -ForegroundColor DarkGray
        Assert-True ($ms -lt 150) ("too slow: {0:N1} ms" -f $ms)
    }
    It 'Get-NetworkSummary over 5000 rows under 1200 ms' {
        $rows = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt 5000; $i++) {
            $rows.Add(@{ connected = $true; ssid = ('Net{0}' -f ($i % 5)); t = $i; score = (60 + ($i % 40)); rssi = -(40 + ($i % 50))
                        netLatency = (10 + ($i % 80)); tcpLatency = $null; gwLoss = 0; netLoss = ($i % 3); dnsMs = (10 + ($i % 50))
                        rx = (100 + ($i % 300)); bssid = ('bss{0}' -f ($i % 12)); band = (@('2.4','5','6')[$i % 3]) })
        }
        $ms = Measure-Ms { [void](Get-NetworkSummary $rows) }
        Write-Host ("        Get-NetworkSummary(5000 rows) = {0:N0} ms" -f $ms) -ForegroundColor DarkGray
        Assert-True ($ms -lt 1200) ("too slow: {0:N0} ms" -f $ms)
    }
}

Describe 'Perf: HTTP endpoint latency' {
    It '/api/status p95 under 400 ms over 30 requests' {
        $times = @()
        for ($i = 0; $i -lt 30; $i++) {
            $times += Measure-Ms { Invoke-RestMethod -Uri "$script:BaseUrl/api/status" -TimeoutSec 20 }
        }
        $p50 = Get-Percentile $times 50
        $p95 = Get-Percentile $times 95
        Write-Host ("        /api/status  p50={0:N0} ms  p95={1:N0} ms" -f $p50, $p95) -ForegroundColor DarkGray
        Assert-True ($p95 -lt 400) ("p95 too high: {0:N0} ms" -f $p95)
    }
    It '/api/history p95 under 800 ms over 15 requests' {
        $times = @()
        for ($i = 0; $i -lt 15; $i++) {
            $times += Measure-Ms { Invoke-RestMethod -Uri "$script:BaseUrl/api/history?minutes=1440" -TimeoutSec 20 }
        }
        $p95 = Get-Percentile $times 95
        Write-Host ("        /api/history p95={0:N0} ms" -f $p95) -ForegroundColor DarkGray
        Assert-True ($p95 -lt 800) ("p95 too high: {0:N0} ms" -f $p95)
    }
    It 'server is single-threaded: a slow request serializes (informational)' {
        # Not a hard assert — documents the known HttpListener single-thread design.
        $ms = Measure-Ms { Invoke-RestMethod -Uri "$script:BaseUrl/api/status" -TimeoutSec 20 }
        Write-Host ("        note: HttpListener handles one request at a time (last /api/status = {0:N0} ms)" -f $ms) -ForegroundColor DarkGray
        Assert-True $true
    }
}

Describe 'Perf: server footprint' {
    It 'working set under 300 MB (informational cap)' {
        if (-not $script:ServerPid) { Skip-It 'working set' 'server pid unknown'; return }
        $proc = Get-Process -Id $script:ServerPid -ErrorAction SilentlyContinue
        if (-not $proc) { Skip-It 'working set' 'server process not found'; return }
        $mb = [math]::Round($proc.WorkingSet64 / 1MB, 1)
        Write-Host ("        server working set = {0} MB" -f $mb) -ForegroundColor DarkGray
        Assert-True ($mb -lt 300) ("working set high: {0} MB" -f $mb)
    }
}
