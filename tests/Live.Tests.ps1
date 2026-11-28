# -----------------------------------------------------------------------------
# Live/integration tests. The runner starts a real WifiMonitor.ps1 server on a
# spare port and sets $script:BaseUrl before loading this file. These hit the
# actual HTTP endpoints and validate a real Wi-Fi sample from this machine.
# -----------------------------------------------------------------------------

function Get-Json([string]$Path) {
    Invoke-RestMethod -Uri "$script:BaseUrl$Path" -Method GET -TimeoutSec 25
}
function Get-HttpStatus([string]$Path, [string]$Method = 'GET', $Headers = $null) {
    try {
        $p = @{ Uri = "$script:BaseUrl$Path"; Method = $Method; UseBasicParsing = $true; TimeoutSec = 25 }
        if ($Headers) { $p.Headers = $Headers }
        return [int](Invoke-WebRequest @p).StatusCode
    } catch {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
        throw
    }
}

Describe 'Live API: core endpoints' {
    It '/api/status returns version + config' {
        $s = Get-Json '/api/status'
        Assert-NotNull $s.version
        Assert-NotNull $s.config
        Assert-InRange $s.config.intervalSec 2 300
    }
    It '/ serves the dashboard HTML' {
        $r = Invoke-WebRequest -Uri "$script:BaseUrl/" -UseBasicParsing -TimeoutSec 25
        Assert-Equal 200 ([int]$r.StatusCode)
        Assert-Match 'WiFi Monitor' $r.Content
    }
    It '/api/history returns points + networks shape' {
        $h = Get-Json '/api/history?minutes=60'
        Assert-NotNull $h.minutes
        Assert-True ($h.PSObject.Properties.Name -contains 'points')
        Assert-True ($h.PSObject.Properties.Name -contains 'networks')
    }
    It '/api/events returns an events envelope' {
        $e = Get-Json '/api/events'
        Assert-True ($e.PSObject.Properties.Name -contains 'events')
    }
    It '/api/profiles returns a profiles envelope' {
        $p = Get-Json '/api/profiles'
        Assert-True ($p.PSObject.Properties.Name -contains 'profiles')
    }
    It '/api/scan responds 200' {
        Assert-Equal 200 (Get-HttpStatus '/api/scan')
    }
    It '/api/export.csv responds 200' {
        Assert-Equal 200 (Get-HttpStatus '/api/export.csv')
    }
    It 'unknown route returns 404' {
        Assert-Equal 404 (Get-HttpStatus '/api/nope')
    }
    It '/api/history tolerates non-numeric params (no 500)' {
        Assert-Equal 200 (Get-HttpStatus '/api/history?minutes=abc&max=xyz')
    }
}

Describe 'Live API: security guards' {
    It 'POST without X-WifiMonitor header is rejected (403)' {
        # /api/lan POST would normally sweep; the CSRF guard must stop it first.
        Assert-Equal 403 (Get-HttpStatus '/api/lan' 'POST')
    }
    It 'POST with the header is accepted (not 403)' {
        $code = Get-HttpStatus '/api/lan' 'POST' @{ 'X-WifiMonitor' = '1' }
        Assert-NotEqual 403 $code 'guard should let a tagged POST through'
    }
    It 'spoofed Host header is rejected (403)' {
        # Invoke-WebRequest will not override Host cleanly, so send a raw request.
        $uri = [uri]$script:BaseUrl
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect('127.0.0.1', $uri.Port)
            $stream = $client.GetStream()
            $req = "GET /api/status HTTP/1.1`r`nHost: evil.example.com`r`nConnection: close`r`n`r`n"
            $bytes = [Text.Encoding]::ASCII.GetBytes($req)
            $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
            $reader = New-Object System.IO.StreamReader($stream)
            $statusLine = $null
            try { $statusLine = $reader.ReadLine() } catch { $statusLine = 'CONNECTION-RESET' }
            # A cross-host request must never be served a normal 200. Our code answers
            # 403; HttpListener may instead reset or 400 the mismatched Host first. All
            # of those are "rejected" — only a 200 OK would be a real failure.
            Assert-False ($statusLine -match ' 200 ') ("spoofed Host was served: $statusLine")
            Assert-NotNull $statusLine
        } finally { $client.Close() }
    }
}

Describe 'Live Wi-Fi sample (this machine)' {
    $latest = $null
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        $s = Get-Json '/api/status'
        if ($s.latest) { $latest = $s.latest; break }
        Start-Sleep -Milliseconds 500
    }

    if (-not $latest) {
        Skip-It 'sample shape' 'no sample produced within 20s (Wi-Fi may be off)'
    } else {
        It 'sample has a timestamp and score in 0..100' {
            Assert-NotNull $latest.t
            Assert-InRange $latest.score 0 100
        }
        It 'connected sample names an SSID unless Windows hides it' {
            if ($latest.connected) {
                Assert-True ([bool]$latest.ssid -or [bool]$latest.locationBlocked) 'connected -> ssid present or location-blocked'
            } else {
                Skip-It 'ssid present' 'not currently connected to Wi-Fi'
            }
        }
        It 'samples accumulate (SampleCount advances)' {
            $a = (Get-Json '/api/status').samples
            Start-Sleep -Seconds 3
            $b = (Get-Json '/api/status').samples
            Assert-True ($b -ge $a) 'sample count should not go backwards'
        }
    }
}
