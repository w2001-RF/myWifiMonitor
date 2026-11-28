<#
.SYNOPSIS
    WiFi Monitor - a local web dashboard that monitors your Wi-Fi networks, their KPIs and health.

.DESCRIPTION
    Collects Wi-Fi data with the tools built into Windows (netsh, .NET ping, DNS client),
    stores a rolling history on disk and serves a live dashboard on http://localhost:<Port>/.
    Nothing to install: runs on Windows PowerShell 5.1 (Windows 10/11) and PowerShell 7.
    The server listens on localhost only, so nothing is exposed to the network.

.EXAMPLE
    .\WifiMonitor.ps1
    .\WifiMonitor.ps1 -Port 9000 -IntervalSec 5 -InternetTarget 8.8.8.8
#>
[CmdletBinding()]
param(
    [int]$Port = 8787,
    [ValidateRange(2, 300)][int]$IntervalSec = 10,
    [ValidateRange(15, 3600)][int]$ScanIntervalSec = 60,
    [string]$InternetTarget = '1.1.1.1',
    [string]$DnsTestDomain = 'example.com',
    [ValidateRange(1, 168)][int]$HistoryHours = 24,
    [ValidateRange(1, 365)][int]$RetentionDays = 30,
    [switch]$NoBrowser,
    # LAN tools target private (RFC1918/CGNAT/link-local) addresses only unless this is set.
    [switch]$AllowAnyTarget,
    # Turns the LAN device list, port checks and TCP probe off entirely.
    [switch]$NoLanTools,
    # Serve the dashboard to the whole local network (bind all interfaces) instead
    # of localhost only. Needs a one-time elevated setup on Windows (URL reservation
    # + firewall rule); the script prints the exact commands if it is not elevated.
    [switch]$Lan,
    # The friendly host name other machines use, e.g. http://myLocalWifiMonitor.it:<port>/.
    # Map it to this PC's LAN IP with a router/local DNS entry (or a hosts file).
    [string]$Hostname = 'myLocalWifiMonitor.it',
    # Dot-source the script with this to load every function WITHOUT starting the
    # background collector or the web server. Used by the test suite in tests\.
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$AppVersion = '1.1.0'
$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir    = Join-Path $env:LOCALAPPDATA 'WifiMonitor'
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

# ---------------------------------------------------------------------------------------------
# .env (optional). Router admin credentials stay in this process: they are never put in an
# API response, never written to the CSV files and never sent to the browser.
# ---------------------------------------------------------------------------------------------
function Import-DotEnv([string]$Path) {
    $map = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $map }
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $t = $line.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $t.Substring(0, $i).Trim()
        $v = $t.Substring($i + 1).Trim()
        if ($v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $map[$k] = $v
    }
    return $map
}

$EnvPath = Join-Path $ScriptDir '.env'
$EnvVars = Import-DotEnv $EnvPath
$RouterAdmin = @{
    login    = $EnvVars['ADMIN_LOGIN']
    password = $EnvVars['ADMIN_PASSWORD']
    url      = $EnvVars['ROUTER_URL']
    source   = $(if (Test-Path -LiteralPath $EnvPath) { '.env' } else { $null })
}

# ---------------------------------------------------------------------------------------------
# Collector code. Kept as a string so the background runspace and the main thread share it.
# ---------------------------------------------------------------------------------------------
$CollectorCode = @'
# Labels printed by netsh are localized. Each field is matched against an accent-free,
# lower-case version of the label in English, French, Spanish and German, with
# value-shape heuristics as a fallback for other languages.
$global:WM_LabelMap = @(
    @('chanUtil',    '(channel utilization|utilisation du canal|utilizacion del canal|kanalauslastung)'),
    @('stations',    '(connected stations|stations connectees|estaciones conectadas|verbundene stationen)'),
    @('name',        '^(name|nom|nombre)$'),
    @('description', '^(description|descripcion|beschreibung)$'),
    @('mac',         '^(physical address|adresse physique|direccion fisica|physische adresse)$'),
    @('state',       '^(state|etat|estado|status|zustand)$'),
    @('ssid',        '^ssid$'),
    @('bssid',       '^(ap )?bssid( ap)?$'),
    @('radio',       '^(radio type|type de radio|tipo de radio|funktyp)$'),
    @('auth',        '^(authentication|authentification|autenticacion|authentifizierung)$'),
    @('cipher',      '^(cipher|chiffrement|cifrado|verschlusselung)$'),
    @('band',        '^(band|bande|banda|frequenzband)$'),
    @('channel',     '^(channel|canal|kanal)$'),
    @('rx',          '(receive rate|reception|recepcion|empfangsrate)'),
    @('tx',          '(transmit rate|transmission|transmision|ubertragungsrate|senderate)'),
    @('signal',      '^(signal|senal)$'),
    @('rssi',        '^rssi$'),
    @('profile',     '^(profile|profil|perfil)$')
)
$global:WM_MacRegex = '^[0-9a-fA-F]{2}([:-][0-9a-fA-F]{2}){5}$'

function ConvertTo-LabelKey([string]$Text) {
    if (-not $Text) { return '' }
    $n  = $Text.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object Text.StringBuilder
    foreach ($ch in $n.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [Globalization.UnicodeCategory]::NonSpacingMark) {
            [void]$sb.Append($ch)
        }
    }
    return (($sb.ToString().ToLowerInvariant()) -replace '[^a-z0-9]+', ' ').Trim()
}

function Get-FieldName([string]$Label) {
    $k = ConvertTo-LabelKey $Label
    foreach ($m in $global:WM_LabelMap) { if ($k -match $m[1]) { return $m[0] } }
    return $null
}

function Get-FieldByShape([string]$Value) {
    if ($Value -match '^\d{1,3}\s*%$') { return 'signal' }
    if ($Value -match '802\.11')       { return 'radio' }
    if ($Value -match '^\d[.,]?\d?\s*GHz$') { return 'band' }
    return $null
}

function ConvertTo-Num($Value) {
    if ($null -eq $Value) { return $null }
    $m = [regex]::Match([string]$Value, '-?\d+(?:[.,]\d+)?')
    if (-not $m.Success) { return $null }
    return [double]($m.Value -replace ',', '.')
}

function ConvertTo-Band($BandText, $Channel) {
    if ($BandText) {
        if ($BandText -match '2[.,]4') { return '2.4' }
        if ($BandText -match '^\s*5')  { return '5' }
        if ($BandText -match '^\s*6')  { return '6' }
    }
    if ($Channel) {
        if ($Channel -le 14) { return '2.4' }
        return '5'
    }
    return $null
}

function Invoke-Netsh([string[]]$NetshArgs) {
    try { return (& netsh.exe @NetshArgs 2>&1 | Out-String) } catch { return '' }
}

function Test-LocationBlocked([string]$Raw) {
    return ($Raw -match 'privacy-location' -or $Raw -match '(location permission|autorisation.{0,20}localisation|emplacement)')
}

function Get-WlanInterfaces {
    $raw = Invoke-Netsh @('wlan', 'show', 'interfaces')
    $list = New-Object System.Collections.Generic.List[object]
    $cur = $null; $macCount = 0
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -notmatch '^\s*(.+?)\s+:\s?(.*)$') { continue }
        $label = $Matches[1].Trim(); $val = $Matches[2].Trim()
        $field = Get-FieldName $label
        if ($field -eq 'name' -and $cur -and $cur.Contains('name')) { $list.Add($cur); $cur = $null }
        if (-not $cur) { $cur = [ordered]@{}; $macCount = 0 }
        if (-not $field -and $val -match $global:WM_MacRegex) {
            $macCount++
            if ($macCount -eq 1) { $field = 'mac' } else { $field = 'bssid' }
        } elseif (($field -eq 'mac' -or $field -eq 'bssid') -and $val -match $global:WM_MacRegex) {
            $macCount++
        }
        if (-not $field) { $field = Get-FieldByShape $val }
        if ($field -and -not $cur.Contains($field)) { $cur[$field] = $val }
    }
    if ($cur -and $cur.Count -gt 0) { $list.Add($cur) }

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($i in $list) {
        $signal  = ConvertTo-Num $i['signal']
        $rssi    = ConvertTo-Num $i['rssi']
        if ($null -eq $rssi -and $null -ne $signal) { $rssi = [math]::Round(($signal / 2) - 100) }
        $channel = ConvertTo-Num $i['channel']
        $connected = [bool]($i['ssid'] -and $i['bssid'])
        $out.Add([ordered]@{
            name        = $i['name']
            description = $i['description']
            mac         = $i['mac']
            state       = $i['state']
            connected   = $connected
            ssid        = $i['ssid']
            bssid       = $i['bssid']
            radio       = $i['radio']
            auth        = $i['auth']
            cipher      = $i['cipher']
            band        = (ConvertTo-Band $i['band'] $channel)
            channel     = $channel
            rx          = ConvertTo-Num $i['rx']
            tx          = ConvertTo-Num $i['tx']
            signal      = $signal
            rssi        = $rssi
            profile     = $i['profile']
        })
    }
    return @{ interfaces = $out; locationBlocked = ((Test-LocationBlocked $raw) -and -not ($out | Where-Object { $_.ssid })); raw = $raw }
}

function Get-IpInfo([string]$InterfaceName) {
    $info = [ordered]@{ ip = $null; gateway = $null; dns = @() }
    try {
        $nics = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -eq 'Wireless80211' })
        if ($InterfaceName) {
            $match = @($nics | Where-Object { $_.Name -eq $InterfaceName })
            if ($match.Count -gt 0) { $nics = $match }
        }
        foreach ($n in $nics) {
            $p  = $n.GetIPProperties()
            $gw = $p.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            $ip = $p.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            if ($gw) { $info.gateway = $gw.Address.ToString() }
            if ($ip) { $info.ip = $ip.Address.ToString() }
            $info.dns = @($p.DnsAddresses | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.ToString() })
            break
        }
    } catch { }
    return $info
}

function Measure-Ping([string]$Target, [int]$Count = 4, [int]$TimeoutMs = 1000) {
    $r = [ordered]@{ target = $Target; sent = 0; received = 0; avg = $null; min = $null; max = $null; jitter = $null; loss = $null }
    if (-not $Target) { return $r }
    $ping = New-Object System.Net.NetworkInformation.Ping
    $rtts = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $Count; $i++) {
        $r.sent++
        try {
            $reply = $ping.Send($Target, $TimeoutMs)
            if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $rtts.Add([double]$reply.RoundtripTime) }
        } catch { }
        if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 120 }
    }
    $ping.Dispose()
    $r.received = $rtts.Count
    $r.loss = [math]::Round(100.0 * ($r.sent - $r.received) / $r.sent, 1)
    if ($rtts.Count -gt 0) {
        $sum = 0.0; foreach ($v in $rtts) { $sum += $v }
        $r.avg = [math]::Round($sum / $rtts.Count, 1)
        $r.min = ($rtts | Measure-Object -Minimum).Minimum
        $r.max = ($rtts | Measure-Object -Maximum).Maximum
        $j = 0.0
        if ($rtts.Count -gt 1) {
            for ($k = 1; $k -lt $rtts.Count; $k++) { $j += [math]::Abs($rtts[$k] - $rtts[$k - 1]) }
            $j = $j / ($rtts.Count - 1)
        }
        $r.jitter = [math]::Round($j, 1)
    }
    return $r
}

function Measure-TcpConnect([string]$TargetHost, [int]$TcpPort = 443, [int]$TimeoutMs = 2000) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $sw  = [Diagnostics.Stopwatch]::StartNew()
        $iar = $client.BeginConnect($TargetHost, $TcpPort, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $client.Connected) {
            $client.EndConnect($iar)
            return [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
        }
    } catch { } finally { $client.Close() }
    return $null
}

function Measure-Dns([string]$Domain) {
    # A random sub-domain avoids the local DNS cache, so this measures the real resolver round trip.
    # The answer (usually "name does not exist") does not matter, only the time it takes.
    $name = ('wm{0}.{1}' -f ([guid]::NewGuid().ToString('N').Substring(0, 10)), $Domain)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
            Resolve-DnsName -Name $name -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop | Out-Null
        } else {
            [void][System.Net.Dns]::GetHostAddresses($name)
        }
    } catch { }
    $ms = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    return @{ ms = $ms; ok = ($ms -lt 2900) }
}

function Get-Linear([double]$Value, [double]$Good, [double]$Bad) {
    if ($Good -gt $Bad) {
        if ($Value -ge $Good) { return 100.0 }; if ($Value -le $Bad) { return 0.0 }
        return 100.0 * ($Value - $Bad) / ($Good - $Bad)
    }
    if ($Value -le $Good) { return 100.0 }; if ($Value -ge $Bad) { return 0.0 }
    return 100.0 * ($Bad - $Value) / ($Bad - $Good)
}

function Get-HealthScore($S) {
    $parts = [ordered]@{}
    if (-not $S.connected) { return @{ score = 0; parts = $parts } }
    if ($null -ne $S.rssi) { $parts.signal = Get-Linear $S.rssi -55 -85 }
    if ($S.rx -gt 0)       { $parts.linkRate = Get-Linear ([math]::Log10($S.rx)) ([math]::Log10(400)) ([math]::Log10(20)) }
    if ($null -ne $S.gwLatency) { $parts.routerLatency = Get-Linear $S.gwLatency 5 100 }
    $net = $S.netLatency; if ($null -eq $net) { $net = $S.tcpLatency }
    if ($null -ne $net) { $parts.internetLatency = Get-Linear $net 30 250 }
    elseif ($S.icmpBlocked -eq $false -and $S.netLoss -ge 100) { $parts.internetLatency = 0 }
    $loss = $S.gwLoss
    if (-not $S.icmpBlocked -and $null -ne $S.netLoss) { if ($null -eq $loss -or $S.netLoss -gt $loss) { $loss = $S.netLoss } }
    if ($null -ne $loss) { $parts.packetLoss = Get-Linear $loss 0 10 }
    $jit = $S.gwJitter
    if ($null -ne $S.netJitter) { if ($null -eq $jit -or $S.netJitter -gt $jit) { $jit = $S.netJitter } }
    if ($null -ne $jit) { $parts.jitter = Get-Linear $jit 3 50 }
    if ($null -ne $S.dnsMs) { if ($S.dnsOk) { $parts.dns = Get-Linear $S.dnsMs 20 400 } else { $parts.dns = 0 } }

    $weights = @{ signal = 25; linkRate = 10; routerLatency = 10; internetLatency = 15; packetLoss = 20; jitter = 10; dns = 10 }
    # Weight the raw (unrounded) factors so small, real changes in latency/jitter/signal
    # move the score instead of being rounded away before they count.
    $total = 0.0; $wsum = 0.0
    foreach ($k in @($parts.Keys)) {
        $total += $parts[$k] * $weights[$k]; $wsum += $weights[$k]
    }
    $score = 0.0; if ($wsum -gt 0) { $score = [math]::Round($total / $wsum, 1) }
    foreach ($k in @($parts.Keys)) { $parts[$k] = [math]::Round($parts[$k]) }  # round for display only
    return @{ score = $score; parts = $parts }
}

function Get-WifiSample($Config) {
    $wl = Get-WlanInterfaces
    # NOTE: do NOT write @($wl.interfaces). On Windows PowerShell 5.1, wrapping a
    # List[object] of [ordered] dictionaries in @() throws "the argument types do
    # not match", which killed every sample. Iterate the list directly instead.
    $ifs = New-Object System.Collections.Generic.List[object]
    if ($wl.interfaces) { foreach ($x in $wl.interfaces) { [void]$ifs.Add($x) } }
    $conn = $null
    foreach ($x in $ifs) { if ($x.connected) { $conn = $x; break } }
    if (-not $conn -and $ifs.Count -gt 0) { $conn = $ifs[0] }
    $now = [DateTimeOffset]::UtcNow

    $s = [ordered]@{
        t = $now.ToUnixTimeMilliseconds(); ts = $now.ToString('o')
        connected = $false; adapter = $null; adapterDescription = $null; adapterMac = $null; adapterCount = $ifs.Count
        ssid = $null; bssid = $null; radio = $null; band = $null; channel = $null; auth = $null; cipher = $null
        signal = $null; rssi = $null; rx = $null; tx = $null
        ip = $null; gateway = $null; dnsServers = @()
        gwLatency = $null; gwLoss = $null; gwJitter = $null
        netLatency = $null; netLoss = $null; netJitter = $null; icmpBlocked = $false; tcpLatency = $null
        dnsMs = $null; dnsOk = $null
        score = 0; scoreParts = $null; locationBlocked = [bool]$wl.locationBlocked
    }
    if ($conn) {
        $s.adapter = $conn.name; $s.adapterDescription = $conn.description; $s.adapterMac = $conn.mac
        $s.connected = $conn.connected
        foreach ($k in 'ssid', 'bssid', 'radio', 'band', 'channel', 'auth', 'cipher', 'signal', 'rssi', 'rx', 'tx') { $s[$k] = $conn[$k] }
    }
    if ($s.connected) {
        $ipi = Get-IpInfo $s.adapter
        $s.ip = $ipi.ip; $s.gateway = $ipi.gateway; $s.dnsServers = $ipi.dns
        if ($s.gateway) {
            $g = Measure-Ping $s.gateway
            $s.gwLatency = $g.avg; $s.gwLoss = $g.loss; $s.gwJitter = $g.jitter
        }
        $n = Measure-Ping $Config.InternetTarget
        $s.netLatency = $n.avg; $s.netLoss = $n.loss; $s.netJitter = $n.jitter
        if ($n.received -eq 0) {
            # ICMP is often blocked on corporate networks: fall back to a TCP handshake on 443.
            $s.tcpLatency = Measure-TcpConnect $Config.InternetTarget 443
            if ($null -ne $s.tcpLatency) { $s.icmpBlocked = $true; $s.netLoss = $null }
        }
        $d = Measure-Dns $Config.DnsTestDomain
        $s.dnsMs = $d.ms; $s.dnsOk = $d.ok
    }
    $h = Get-HealthScore $s
    $s.score = $h.score; $s.scoreParts = $h.parts
    return $s
}

function Get-WlanScan {
    $raw = Invoke-Netsh @('wlan', 'show', 'networks', 'mode=bssid')
    $nets = New-Object System.Collections.Generic.List[object]
    $net = $null; $bss = $null
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^SSID\s+\d+\s*:\s?(.*)$') {
            $ssid = $Matches[1].Trim()
            $net = [ordered]@{ ssid = $ssid; hidden = (-not $ssid); auth = $null; cipher = $null; bssids = (New-Object System.Collections.Generic.List[object]) }
            $nets.Add($net); $bss = $null; continue
        }
        if (-not $net) { continue }
        if ($line -match '^\s+BSSID\s+\d+\s*:\s?(.*)$') {
            $bss = [ordered]@{ bssid = $Matches[1].Trim(); signal = $null; rssi = $null; radio = $null; band = $null; channel = $null; stations = $null; chanUtil = $null }
            $net.bssids.Add($bss); continue
        }
        if ($line -notmatch '^\s*(.+?)\s+:\s?(.*)$') { continue }
        $label = $Matches[1].Trim(); $val = $Matches[2].Trim()
        $field = Get-FieldName $label
        if (-not $field) { $field = Get-FieldByShape $val }
        if ($bss) {
            switch ($field) {
                'signal'   { if ($null -eq $bss.signal) { $bss.signal = ConvertTo-Num $val; $bss.rssi = [math]::Round(($bss.signal / 2) - 100) } }
                'rssi'     { $bss.rssi = ConvertTo-Num $val }
                'radio'    { if (-not $bss.radio) { $bss.radio = $val } }
                'band'     { if (-not $bss.band) { $bss.band = $val } }
                'channel'  { if ($null -eq $bss.channel) { $bss.channel = ConvertTo-Num $val } }
                'stations' { $bss.stations = ConvertTo-Num $val }
                'chanUtil' {
                    $pm = [regex]::Match($val, '\((\d+(?:[.,]\d+)?)\s*%\)')
                    if ($pm.Success) { $bss.chanUtil = [double]($pm.Groups[1].Value -replace ',', '.') } else { $bss.chanUtil = ConvertTo-Num $val }
                }
            }
        } else {
            if ($field -eq 'auth'   -and -not $net.auth)   { $net.auth = $val }
            if ($field -eq 'cipher' -and -not $net.cipher) { $net.cipher = $val }
        }
    }
    foreach ($n in $nets) { foreach ($b in $n.bssids) { $b.band = ConvertTo-Band $b.band $b.channel } }
    return [ordered]@{
        t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        networks = $nets
        locationBlocked = ((Test-LocationBlocked $raw) -and $nets.Count -eq 0)
    }
}

function Get-WlanProfiles {
    $raw = Invoke-Netsh @('wlan', 'show', 'profiles')
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s{2,}.+?\s:\s(.+)$') {
            $v = $Matches[1].Trim()
            if ($v -and -not $names.Contains($v)) { $names.Add($v) }
        }
    }
    return $names
}

function New-WmEvent([string]$Level, [string]$Title, [string]$Detail, $Ssid) {
    return [ordered]@{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); level = $Level; title = $Title; detail = $Detail; ssid = $Ssid }
}

function Get-SampleEvents($Prev, $S) {
    $ev = New-Object System.Collections.Generic.List[object]
    if (-not $Prev) {
        if ($S.connected) { $ev.Add((New-WmEvent 'info' 'Monitoring started' ("Connected to {0} on channel {1}" -f $S.ssid, $S.channel) $S.ssid)) }
        else { $ev.Add((New-WmEvent 'warn' 'Monitoring started' 'Wi-Fi is not connected' $null)) }
        return $ev
    }
    if ($Prev.connected -and -not $S.connected) {
        $ev.Add((New-WmEvent 'critical' 'Disconnected' ("Lost the connection to {0}" -f $Prev.ssid) $Prev.ssid)); return $ev
    }
    if (-not $Prev.connected -and $S.connected) {
        $ev.Add((New-WmEvent 'good' 'Connected' ("Connected to {0} ({1} GHz, channel {2})" -f $S.ssid, $S.band, $S.channel) $S.ssid)); return $ev
    }
    if (-not $S.connected) { return $ev }
    if ($Prev.ssid -ne $S.ssid) {
        $ev.Add((New-WmEvent 'info' 'Network changed' ("{0} -> {1}" -f $Prev.ssid, $S.ssid) $S.ssid))
    } elseif ($Prev.bssid -ne $S.bssid) {
        $ev.Add((New-WmEvent 'info' 'Roamed to another access point' ("{0} -> {1} ({2} GHz, channel {3})" -f $Prev.bssid, $S.bssid, $S.band, $S.channel) $S.ssid))
    } elseif ($Prev.channel -ne $S.channel) {
        $ev.Add((New-WmEvent 'warn' 'Channel changed' ("Channel {0} -> {1}. The router moved channel (DFS radar or auto channel)." -f $Prev.channel, $S.channel) $S.ssid))
    }
    if ($null -ne $S.rssi -and $null -ne $Prev.rssi) {
        if ($S.rssi -lt -75 -and $Prev.rssi -ge -75) { $ev.Add((New-WmEvent 'warn' 'Weak signal' ("Signal dropped to {0} dBm" -f $S.rssi) $S.ssid)) }
        if ($S.rssi -ge -70 -and $Prev.rssi -lt -75) { $ev.Add((New-WmEvent 'good' 'Signal recovered' ("Signal back to {0} dBm" -f $S.rssi) $S.ssid)) }
    }
    $loss = 0; foreach ($v in @($S.gwLoss, $S.netLoss)) { if ($v -gt $loss) { $loss = $v } }
    $pl = 0;   foreach ($v in @($Prev.gwLoss, $Prev.netLoss)) { if ($v -gt $pl) { $pl = $v } }
    if ($loss -ge 25 -and $pl -lt 25) { $ev.Add((New-WmEvent 'serious' 'Packet loss' ("{0}% of test packets lost" -f $loss) $S.ssid)) }
    if ($S.gwLatency -gt 100 -and -not ($Prev.gwLatency -gt 100)) { $ev.Add((New-WmEvent 'warn' 'High router latency' ("{0} ms to the router" -f $S.gwLatency) $S.ssid)) }
    if ($S.dnsOk -eq $false -and $Prev.dnsOk -ne $false) { $ev.Add((New-WmEvent 'serious' 'DNS failure' 'The DNS server did not answer in time' $S.ssid)) }
    return $ev
}

function Invoke-SpeedTest {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    $proxy = [System.Net.WebRequest]::GetSystemWebProxy()
    $proxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials
    $res = [ordered]@{ ok = $false; downMbps = $null; upMbps = $null; latencyMs = $null; server = 'speed.cloudflare.com'; error = $null; t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
    try {
        $wc = New-Object System.Net.WebClient; $wc.Proxy = $proxy
        $sw = [Diagnostics.Stopwatch]::StartNew()
        [void]$wc.DownloadData('https://speed.cloudflare.com/__down?bytes=1000')
        $res.latencyMs = [math]::Round($sw.Elapsed.TotalMilliseconds)

        $sw.Restart()
        $data = $wc.DownloadData('https://speed.cloudflare.com/__down?bytes=25000000')
        $sec = $sw.Elapsed.TotalSeconds
        $res.downMbps = [math]::Round(($data.Length * 8) / $sec / 1e6, 1)

        $payload = New-Object byte[] (8000000)
        (New-Object Random).NextBytes($payload)
        $wc2 = New-Object System.Net.WebClient; $wc2.Proxy = $proxy
        $sw.Restart()
        [void]$wc2.UploadData('https://speed.cloudflare.com/__up', 'POST', $payload)
        $res.upMbps = [math]::Round(($payload.Length * 8) / $sw.Elapsed.TotalSeconds / 1e6, 1)
        $res.ok = $true
    } catch {
        $res.error = $_.Exception.Message
    }
    return $res
}
'@

. ([scriptblock]::Create($CollectorCode))

# ---------------------------------------------------------------------------------------------
# History persistence (CSV, one file per day in %LOCALAPPDATA%\WifiMonitor)
# ---------------------------------------------------------------------------------------------
$HistoryColumns = @('t', 'ts', 'connected', 'ssid', 'bssid', 'band', 'channel', 'radio', 'signal', 'rssi', 'rx', 'tx',
    'gwLatency', 'gwLoss', 'gwJitter', 'netLatency', 'netLoss', 'netJitter', 'icmpBlocked', 'tcpLatency', 'dnsMs', 'dnsOk', 'score')
$NumericColumns = @('t', 'channel', 'signal', 'rssi', 'rx', 'tx', 'gwLatency', 'gwLoss', 'gwJitter', 'netLatency', 'netLoss', 'netJitter', 'tcpLatency', 'dnsMs', 'score')
$BoolColumns    = @('connected', 'icmpBlocked', 'dnsOk')

function Import-History([int]$Hours) {
    $list = New-Object System.Collections.ArrayList
    $cutoff = [DateTimeOffset]::UtcNow.AddHours(-$Hours).ToUnixTimeMilliseconds()
    $days = [math]::Ceiling($Hours / 24) + 1
    for ($d = $days; $d -ge 0; $d--) {
        $f = Join-Path $DataDir ('history-{0}.csv' -f (Get-Date).AddDays(-$d).ToString('yyyy-MM-dd'))
        if (-not (Test-Path $f)) { continue }
        try {
            foreach ($row in (Import-Csv -Path $f -Encoding UTF8)) {
                $o = [ordered]@{}
                foreach ($c in $HistoryColumns) {
                    $v = $row.$c
                    if ($NumericColumns -contains $c) { if ($v -ne '' -and $null -ne $v) { $o[$c] = [double]$v } else { $o[$c] = $null } }
                    elseif ($BoolColumns -contains $c) { if ($v -eq 'True') { $o[$c] = $true } elseif ($v -eq 'False') { $o[$c] = $false } else { $o[$c] = $null } }
                    else { if ($v -ne '') { $o[$c] = $v } else { $o[$c] = $null } }
                }
                if ($o.t -ge $cutoff) { [void]$list.Add($o) }
            }
        } catch { Write-Warning "Could not read $f : $($_.Exception.Message)" }
    }
    # Comma prevents PowerShell from unrolling the ArrayList on return
    # (0 rows would become $null, 1 row would become a bare entry).
    return ,$list
}

function Remove-OldFiles {
    Get-ChildItem -Path $DataDir -Filter '*.csv' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$RetentionDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------
# Shared state + background collector
# ---------------------------------------------------------------------------------------------
$Config = @{
    IntervalSec = $IntervalSec; ScanIntervalSec = $ScanIntervalSec; InternetTarget = $InternetTarget
    DnsTestDomain = $DnsTestDomain; HistoryHours = $HistoryHours; DataDir = $DataDir
    HistoryColumns = $HistoryColumns
}

if (-not $SelfTest) {
    Write-Host "WiFi Monitor $AppVersion" -ForegroundColor Cyan
    Write-Host "Loading history from $DataDir ..."
}
Remove-OldFiles
$loaded = Import-History $HistoryHours
if ($null -eq $loaded) { $loaded = New-Object System.Collections.ArrayList }
elseif ($loaded -isnot [System.Collections.ArrayList]) {
    # Iterate directly: @($loaded) would trip the PS 5.1 "argument types do not
    # match" bug when $loaded is a List[object] of [ordered] dictionaries.
    $tmp = New-Object System.Collections.ArrayList
    foreach ($item in $loaded) { [void]$tmp.Add($item) }
    $loaded = $tmp
}
if (-not $SelfTest) { Write-Host ("Loaded {0} history sample(s)." -f $loaded.Count) }
$State = [hashtable]::Synchronized(@{
    Running = $true; Latest = $null; Scan = $null; Error = $null; Config = $Config
    History = [System.Collections.ArrayList]::Synchronized($loaded)
    Events  = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    StartedAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    SampleCount = 0
})

$CollectorLoop = {
    param($State, $CollectorCode)
    . ([scriptblock]::Create($CollectorCode))
    $cfg = $State.Config
    $prev = $null
    $lastScan = [datetime]::MinValue
    $lastErr = $null
    while ($State.Running) {
        $started = Get-Date
        try {
            $s = Get-WifiSample $cfg
            foreach ($e in (Get-SampleEvents $prev $s)) {
                [System.Threading.Monitor]::Enter($State.Events.SyncRoot)
                try {
                    [void]$State.Events.Add($e)
                    while ($State.Events.Count -gt 500) { $State.Events.RemoveAt(0) }
                } finally { [System.Threading.Monitor]::Exit($State.Events.SyncRoot) }
                $line = ('"{0}","{1}","{2}","{3}","{4}"' -f ([DateTimeOffset]::FromUnixTimeMilliseconds($e.t).ToString('o')), $e.level, $e.title, ($e.detail -replace '"', "'"), ($e.ssid -replace '"', "'"))
                $ef = Join-Path $cfg.DataDir 'events.csv'
                if (-not (Test-Path $ef)) { Add-Content -Path $ef -Value '"time","level","title","detail","ssid"' -Encoding UTF8 }
                Add-Content -Path $ef -Value $line -Encoding UTF8
            }
            $row = [ordered]@{}; foreach ($c in $cfg.HistoryColumns) { $row[$c] = $s[$c] }
            $cutoff = [DateTimeOffset]::UtcNow.AddHours(-$cfg.HistoryHours).ToUnixTimeMilliseconds()
            [System.Threading.Monitor]::Enter($State.History.SyncRoot)
            try {
                [void]$State.History.Add($row)
                while ($State.History.Count -gt 0 -and $State.History[0].t -lt $cutoff) { $State.History.RemoveAt(0) }
            } finally { [System.Threading.Monitor]::Exit($State.History.SyncRoot) }

            $hf = Join-Path $cfg.DataDir ('history-{0}.csv' -f (Get-Date).ToString('yyyy-MM-dd'))
            $csv = [pscustomobject]$row | ConvertTo-Csv -NoTypeInformation
            if (-not (Test-Path $hf)) { Add-Content -Path $hf -Value $csv[0] -Encoding UTF8 }
            Add-Content -Path $hf -Value $csv[1] -Encoding UTF8

            $State.Latest = $s
            $State.SampleCount++
            $State.Error = $null
            $prev = $s

            if (((Get-Date) - $lastScan).TotalSeconds -ge $cfg.ScanIntervalSec) {
                $State.Scan = Get-WlanScan
                $lastScan = Get-Date
            }
        } catch {
            $State.Error = $_.Exception.Message
            # Surface collector failures instead of letting the dashboard sit on
            # "Collecting first sample..." forever. Print once per distinct message.
            if ($State.Error -ne $lastErr) {
                $lastErr = $State.Error
                Write-Warning ("Collector sample failed: {0}" -f $State.Error)
            }
        }
        $wait = $cfg.IntervalSec - ((Get-Date) - $started).TotalSeconds
        while ($wait -gt 0 -and $State.Running) { Start-Sleep -Milliseconds 250; $wait -= 0.25 }
    }
}

if (-not $SelfTest) {
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $collector = [powershell]::Create()
    $collector.Runspace = $runspace
    [void]$collector.AddScript($CollectorLoop.ToString()).AddArgument($State).AddArgument($CollectorCode)
    $collectorHandle = $collector.BeginInvoke()
}

# ---------------------------------------------------------------------------------------------
# LAN discovery, TCP checks and router admin helpers.
#
# Administrator tools for a network you run. Targets are restricted to private address space
# (RFC1918, CGNAT 100.64/10, link-local 169.254/16, loopback) unless -AllowAnyTarget is passed,
# so the dashboard cannot be pointed at hosts on the internet. -NoLanTools disables the lot.
# ---------------------------------------------------------------------------------------------
$CommonPorts = [ordered]@{
    '21' = 'FTP'; '22' = 'SSH'; '23' = 'Telnet'; '25' = 'SMTP'; '53' = 'DNS'; '80' = 'HTTP'
    '110' = 'POP3'; '135' = 'MS RPC'; '139' = 'NetBIOS'; '143' = 'IMAP'; '443' = 'HTTPS'
    '445' = 'SMB'; '515' = 'Printer LPD'; '548' = 'AFP'; '554' = 'RTSP'; '631' = 'IPP printer'
    '993' = 'IMAPS'; '1883' = 'MQTT'; '1900' = 'UPnP'; '2049' = 'NFS'; '3000' = 'HTTP alt'
    '3306' = 'MySQL'; '3389' = 'RDP'; '5000' = 'UPnP / HTTP'; '5060' = 'SIP'; '5432' = 'PostgreSQL'
    '5555' = 'Android ADB'; '5900' = 'VNC'; '6379' = 'Redis'; '7547' = 'TR-069 (ISP)'
    '8000' = 'HTTP alt'; '8008' = 'HTTP alt'; '8080' = 'HTTP proxy'; '8443' = 'HTTPS alt'
    '8883' = 'MQTT TLS'; '9100' = 'JetDirect print'; '27017' = 'MongoDB'; '32400' = 'Plex'
}
$DefaultScanPorts = @(21, 22, 23, 53, 80, 139, 443, 445, 554, 631, 1883, 3306, 3389, 5000, 5432, 5900, 6379, 7547, 8080, 8443, 9100, 32400)
$HttpLikePorts    = @(80, 81, 443, 591, 3000, 5000, 8000, 8008, 8080, 8081, 8443, 8888, 9000)

# Best-effort, offline vendor hints for the MAC prefixes most common on a home/office LAN.
# Drop the IEEE registry at %LOCALAPPDATA%\WifiMonitor\oui.csv for full coverage (see README).
$OuiVendors = @{
    'A4-83-E7' = 'Apple'; 'AC-DE-48' = 'Apple'; 'F0-18-98' = 'Apple'; '88-66-A5' = 'Apple'
    '68-A8-6D' = 'Apple'; '3C-07-54' = 'Apple'; 'DC-A9-04' = 'Apple'; '90-72-40' = 'Apple'
    'B8-27-EB' = 'Raspberry Pi'; 'DC-A6-32' = 'Raspberry Pi'; 'E4-5F-01' = 'Raspberry Pi'
    '2C-CF-67' = 'Raspberry Pi'; 'D8-3A-DD' = 'Raspberry Pi'; '28-CD-C1' = 'Raspberry Pi'
    '24-0A-C4' = 'Espressif (IoT)'; '30-AE-A4' = 'Espressif (IoT)'; '5C-CF-7F' = 'Espressif (IoT)'
    'A4-CF-12' = 'Espressif (IoT)'; '24-6F-28' = 'Espressif (IoT)'; '8C-AA-B5' = 'Espressif (IoT)'
    'EC-FA-BC' = 'Espressif (IoT)'; 'BC-DD-C2' = 'Espressif (IoT)'
    '50-C7-BF' = 'TP-Link'; 'EC-08-6B' = 'TP-Link'; 'A4-2B-B0' = 'TP-Link'; '14-CC-20' = 'TP-Link'
    '3C-A9-F4' = 'Intel'; '94-65-9C' = 'Intel'; '7C-B2-7D' = 'Intel'; 'DC-53-60' = 'Intel'
    '00-1B-78' = 'HP'; '94-57-A5' = 'HP'; '3C-D9-2B' = 'HP'; '9C-B6-54' = 'HP'
    '00-14-22' = 'Dell'; '18-03-73' = 'Dell'; 'B8-2A-72' = 'Dell'; 'D4-BE-D9' = 'Dell'
    '00-09-5B' = 'Netgear'; '20-4E-7F' = 'Netgear'; 'A0-40-A0' = 'Netgear'
    '2C-56-DC' = 'ASUS'; '08-60-6E' = 'ASUS'; 'AC-9E-17' = 'ASUS'; '1C-87-2C' = 'ASUS'
    '00-0E-58' = 'Sonos'; '48-A6-B8' = 'Sonos'; '5C-AA-FD' = 'Sonos'
    '44-65-0D' = 'Amazon'; '68-37-E9' = 'Amazon'; 'F0-27-2D' = 'Amazon'
    '54-60-09' = 'Google'; '1C-F2-9A' = 'Google'; 'F4-F5-D8' = 'Google'
    '00-1A-11' = 'Google'; 'D8-6C-63' = 'Google'
}
$OuiExtraPath = Join-Path $DataDir 'oui.csv'
if (Test-Path -LiteralPath $OuiExtraPath) {
    try {
        foreach ($r in (Import-Csv -LiteralPath $OuiExtraPath)) {
            $a = $r.Assignment; $n = $r.'Organization Name'
            if (-not $a) { $a = $r.oui }; if (-not $n) { $n = $r.vendor }
            if ($a -and $n) {
                $k = ($a -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
                if ($k.Length -ge 6) {
                    $key = ($k.Substring(0, 2)), ($k.Substring(2, 2)), ($k.Substring(4, 2)) -join '-'
                    $OuiVendors[$key] = $n
                }
            }
        }
        Write-Host ("Loaded {0} MAC vendor prefixes (built-in + oui.csv)." -f $OuiVendors.Count)
    } catch { Write-Warning "Could not read $OuiExtraPath : $($_.Exception.Message)" }
}

function ConvertTo-UInt32Ip([string]$Ip) {
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    [array]::Reverse($b)
    return [System.BitConverter]::ToUInt32($b, 0)
}

function ConvertFrom-UInt32Ip([uint32]$Value) {
    $b = [System.BitConverter]::GetBytes($Value)
    [array]::Reverse($b)
    return ('{0}.{1}.{2}.{3}' -f $b[0], $b[1], $b[2], $b[3])
}

# Decimal, not 0xFFFFFFFF: PowerShell 5.1 parses that hex literal as Int32 -1.
function Get-MaskValue([int]$Prefix) {
    if ($Prefix -le 0) { return [uint32]0 }
    if ($Prefix -ge 32) { return [uint32]4294967295 }
    return [uint32]((4294967295 -shl (32 - $Prefix)) -band 4294967295)
}

function Get-MaskPrefix([string]$Mask) {
    if (-not $Mask) { return 24 }
    try {
        $v = ConvertTo-UInt32Ip $Mask
        $n = 0
        for ($i = 31; $i -ge 0; $i--) { if (($v -shr $i) -band 1) { $n++ } else { break } }
        return $n
    } catch { return 24 }
}

function Test-PrivateIp([string]$Ip) {
    try { $v = ConvertTo-UInt32Ip $Ip } catch { return $false }
    $ranges = @(
        @('10.0.0.0', 8), @('172.16.0.0', 12), @('192.168.0.0', 16),
        @('169.254.0.0', 16), @('127.0.0.0', 8), @('100.64.0.0', 10)
    )
    foreach ($r in $ranges) {
        $base = ConvertTo-UInt32Ip $r[0]
        $mask = Get-MaskValue ([int]$r[1])
        if (($v -band $mask) -eq ($base -band $mask)) { return $true }
    }
    return $false
}

function Get-MacVendor([string]$Mac) {
    if (-not $Mac) { return $null }
    $k = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($k.Length -lt 6) { return $null }
    $key = ($k.Substring(0, 2)), ($k.Substring(2, 2)), ($k.Substring(4, 2)) -join '-'
    if ($OuiVendors.ContainsKey($key)) { return $OuiVendors[$key] }
    return $null
}

# Bit 1 of the first octet marks a locally administered address: a randomized "privacy" MAC
# rather than one burned in at the factory. Phones and laptops use these by default now.
function Test-RandomMac([string]$Mac) {
    $k = ($Mac -replace '[^0-9A-Fa-f]', '')
    if ($k.Length -lt 2) { return $false }
    return ((([convert]::ToInt32($k.Substring(0, 2), 16)) -band 2) -ne 0)
}

function Get-LocalNetworks {
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($ni.OperationalStatus -ne 'Up') { continue }
        $t = $ni.NetworkInterfaceType.ToString()
        if ($t -eq 'Loopback' -or $t -like 'Tunnel*') { continue }
        $p = $null
        try { $p = $ni.GetIPProperties() } catch { continue }
        $gw = $null
        foreach ($g in $p.GatewayAddresses) { if ($g.Address.AddressFamily -eq 'InterNetwork' -and $g.Address.ToString() -ne '0.0.0.0') { $gw = $g.Address.ToString(); break } }
        $dns = @(); foreach ($d in $p.DnsAddresses) { if ($d.AddressFamily -eq 'InterNetwork') { $dns += $d.ToString() } }
        foreach ($ua in $p.UnicastAddresses) {
            if ($ua.Address.AddressFamily -ne 'InterNetwork') { continue }
            $ip = $ua.Address.ToString()
            if ($ip -eq '127.0.0.1') { continue }
            $mask = $null
            try { $mask = $ua.IPv4Mask.ToString() } catch { }
            if (-not $mask -or $mask -eq '0.0.0.0') { $mask = '255.255.255.0' }
            $prefix = Get-MaskPrefix $mask
            $maskV  = Get-MaskValue $prefix
            $netV   = (ConvertTo-UInt32Ip $ip) -band $maskV
            $mac = $null
            try { $mac = (($ni.GetPhysicalAddress().ToString() -split '(.{2})' | Where-Object { $_ }) -join '-') } catch { }
            $out.Add([ordered]@{
                id = ('{0}/{1}' -f $ip, $prefix)
                name = $ni.Name; description = $ni.Description; type = $t
                wireless = ($t -eq 'Wireless80211')
                ip = $ip; mask = $mask; prefix = $prefix; mac = $mac
                network = (ConvertFrom-UInt32Ip $netV); cidr = ('{0}/{1}' -f (ConvertFrom-UInt32Ip $netV), $prefix)
                gateway = $gw; dns = $dns
                hosts = [math]::Max(0, [math]::Pow(2, 32 - $prefix) - 2)
                private = (Test-PrivateIp $ip)
            })
        }
    }
    return ,$out
}

# arp -a lines are "  192.168.1.1   aa-bb-cc-dd-ee-ff   dynamic". The IP/MAC shape is matched
# directly so the localized column headers do not matter.
function Get-ArpNeighbors {
    $map = @{}
    try { $raw = (& arp.exe -a 2>$null) -join "`n" } catch { return $map }
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*(\d{1,3}(?:\.\d{1,3}){3})\s+([0-9a-fA-F]{2}(?:[-:][0-9a-fA-F]{2}){5})\s*(\S+)?') {
            $ip  = $Matches[1]
            $mac = $Matches[2].ToUpperInvariant() -replace ':', '-'
            if ($mac -eq 'FF-FF-FF-FF-FF-FF') { continue }
            $st = $null
            if ($Matches[3]) { $st = $Matches[3] }
            $map[$ip] = @{ mac = $mac; state = $st }
        }
    }
    return $map
}

function Invoke-PingSweep([string[]]$Addresses, [int]$TimeoutMs = 500) {
    $alive = @{}
    $batch = 64
    for ($i = 0; $i -lt $Addresses.Count; $i += $batch) {
        $slice = $Addresses[$i..([math]::Min($i + $batch - 1, $Addresses.Count - 1))]
        $pings = New-Object System.Collections.Generic.List[object]
        $tasks = New-Object System.Collections.Generic.List[object]
        foreach ($a in $slice) {
            try {
                $p = New-Object System.Net.NetworkInformation.Ping
                $pings.Add($p); $tasks.Add(@{ ip = $a; task = $p.SendPingAsync($a, $TimeoutMs) })
            } catch { }
        }
        try {
            $arr = [System.Threading.Tasks.Task[]]@($tasks | ForEach-Object { $_.task })
            [void][System.Threading.Tasks.Task]::WaitAll($arr, [int]($TimeoutMs + 1500))
        } catch { }
        foreach ($t in $tasks) {
            try {
                if ($t.task.IsCompleted -and -not $t.task.IsFaulted -and $t.task.Result.Status -eq 'Success') {
                    $alive[$t.ip] = [int]$t.task.Result.RoundtripTime
                }
            } catch { }
        }
        foreach ($p in $pings) { try { $p.Dispose() } catch { } }
    }
    return $alive
}

function Resolve-PtrNames([string[]]$Addresses, [int]$BudgetMs = 2000) {
    $names = @{}
    $tasks = New-Object System.Collections.Generic.List[object]
    foreach ($a in $Addresses) {
        try { $tasks.Add(@{ ip = $a; task = [System.Net.Dns]::GetHostEntryAsync($a) }) } catch { }
    }
    if ($tasks.Count -eq 0) { return $names }
    try {
        $arr = [System.Threading.Tasks.Task[]]@($tasks | ForEach-Object { $_.task })
        [void][System.Threading.Tasks.Task]::WaitAll($arr, [int]$BudgetMs)
    } catch { }
    foreach ($t in $tasks) {
        try {
            if ($t.task.IsCompleted -and -not $t.task.IsFaulted) {
                $n = $t.task.Result.HostName
                # No PTR record: the resolver echoes the address back. That is not a name.
                if ($n -and $n -ne $t.ip) { $names[$t.ip] = $n }
            }
        } catch { }
    }
    return $names
}

# Private subnets this PC has a route to but is NOT directly attached to — i.e. networks
# that live behind another router or an access point in routed mode on the LAN. These are
# the "sub local networks" that the device scanner can also sweep.
function Get-RoutedSubnets {
    $out = New-Object System.Collections.Generic.List[object]
    $localNets = @{}
    foreach ($n in (Get-LocalNetworks)) { $localNets[$n.cidr] = $true }
    $routes = $null
    try { $routes = Get-NetRoute -AddressFamily IPv4 -ErrorAction Stop } catch { $routes = $null }
    if (-not $routes) { return ,$out }
    foreach ($r in $routes) {
        $dest = [string]$r.DestinationPrefix
        if ($dest -notmatch '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') { continue }
        $netIp = $Matches[1]; $pfx = [int]$Matches[2]
        if ($pfx -le 0 -or $pfx -ge 31) { continue }          # skip default route and host routes
        if ($netIp -like '169.254.*' -or $netIp -eq '0.0.0.0') { continue }
        if (-not (Test-PrivateIp $netIp)) { continue }
        $nh = [string]$r.NextHop
        if (-not $nh -or $nh -eq '0.0.0.0') { continue }        # 0.0.0.0 next hop = on-link (already local)
        $cidr = "$netIp/$pfx"
        if ($localNets.ContainsKey($cidr)) { continue }
        if ($out | Where-Object { $_.cidr -eq $cidr }) { continue }
        $out.Add([ordered]@{ cidr = $cidr; network = $netIp; prefix = $pfx; via = $nh; routed = $true })
    }
    return ,$out
}

function Get-LanDevices([string]$Cidr, [int]$TimeoutMs = 500, [switch]$NoNames) {
    $nets = Get-LocalNetworks
    $allRouted = Get-RoutedSubnets
    $iface = $null
    if ($Cidr) { $iface = $nets | Where-Object { $_.cidr -eq $Cidr -or $_.id -eq $Cidr } | Select-Object -First 1 }

    # A routed sub-network target has no local interface in its range; sweep it by CIDR.
    $remote = $null
    if (-not $iface -and $Cidr -match '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
        $routed = $allRouted | Where-Object { $_.cidr -eq $Cidr } | Select-Object -First 1
        $remote = [ordered]@{ network = $Matches[1]; prefix = [int]$Matches[2]; via = $(if ($routed) { $routed.via } else { $null }) }
    }
    if (-not $iface -and -not $remote) { $iface = $nets | Where-Object { $_.private -and $_.gateway } | Select-Object -First 1 }
    if (-not $iface -and -not $remote) { $iface = $nets | Select-Object -First 1 }
    if (-not $iface -and -not $remote) { return [ordered]@{ ok = $false; error = 'No active IPv4 network interface found.'; devices = @() } }

    # Addresses that are themselves routers/APs, to tag them in the results.
    $routerIps = @{}
    foreach ($n in $nets) { if ($n.gateway) { $routerIps[$n.gateway] = $true } }
    foreach ($rs in $allRouted) { if ($rs.via) { $routerIps[$rs.via] = $true } }

    $baseIp    = if ($iface) { $iface.ip } else { $remote.network }
    $prefix    = if ($iface) { [int]$iface.prefix } else { [int]$remote.prefix }
    $gatewayIp = if ($iface) { $iface.gateway } else { $remote.via }
    $selfIp    = if ($iface) { $iface.ip } else { $null }
    $isRemote  = [bool]$remote
    $note = $null
    # Keep a sweep bounded: anything wider than /22 is swept as the /24 around the base IP.
    if ($prefix -lt 22) {
        $note = "Subnet is a /$prefix. Swept the /24 around $baseIp instead."
        $prefix = 24
    }
    $maskV = Get-MaskValue $prefix
    $netV  = [uint32]((ConvertTo-UInt32Ip $baseIp) -band $maskV)
    # Network address + the host bitmask = broadcast address.
    $bcast = [uint32]($netV + (4294967295 - $maskV))

    $targets = New-Object System.Collections.Generic.List[string]
    for ($v = $netV + 1; $v -lt $bcast; $v++) { $targets.Add((ConvertFrom-UInt32Ip ([uint32]$v))) }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    # The sweep doubles as ARP population: hosts that drop ICMP still answer ARP, so they
    # show up in the table below even without a ping reply.
    $alive = Invoke-PingSweep -Addresses $targets.ToArray() -TimeoutMs $TimeoutMs
    $arp   = Get-ArpNeighbors

    $found = @{}
    foreach ($k in $alive.Keys) { $found[$k] = $true }
    foreach ($k in $arp.Keys) {
        try { if ((((ConvertTo-UInt32Ip $k) -band $maskV) -eq $netV) -and $k -ne (ConvertFrom-UInt32Ip $bcast)) { $found[$k] = $true } } catch { }
    }
    if ($selfIp) { $found[$selfIp] = $true }

    $names = @{}
    if (-not $NoNames) { $names = Resolve-PtrNames -Addresses ([string[]]$found.Keys) -BudgetMs 2500 }

    $devices = New-Object System.Collections.Generic.List[object]
    foreach ($ip in ($found.Keys | Sort-Object { ConvertTo-UInt32Ip $_ })) {
        $mac = $null; $state = $null
        if ($arp.ContainsKey($ip)) { $mac = $arp[$ip].mac; $state = $arp[$ip].state }
        $self = ($selfIp -and $ip -eq $selfIp)
        if ($self -and -not $mac -and $iface) { $mac = $iface.mac }
        $isGw = ($gatewayIp -and $ip -eq $gatewayIp)
        $role = if ($self) { 'This computer' }
                elseif ($isGw) { 'Router / gateway' }
                elseif ($routerIps.ContainsKey($ip)) { 'Access point / router' }
                else { $null }
        $devices.Add([ordered]@{
            ip = $ip; mac = $mac; arpState = $state
            hostname = $(if ($names.ContainsKey($ip)) { $names[$ip] } else { $null })
            vendor = (Get-MacVendor $mac)
            randomMac = $(if ($mac) { Test-RandomMac $mac } else { $false })
            latencyMs = $(if ($alive.ContainsKey($ip)) { $alive[$ip] } else { $null })
            replied = $alive.ContainsKey($ip)
            isSelf = $self; isGateway = [bool]$isGw; isRouter = ($routerIps.ContainsKey($ip) -or $isGw); role = $role
            ports = $null
        })
    }
    return [ordered]@{
        ok = $true; t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        tookMs = [math]::Round($sw.Elapsed.TotalMilliseconds)
        cidr = ('{0}/{1}' -f (ConvertFrom-UInt32Ip $netV), $prefix)
        swept = $targets.Count; note = $note
        routed = $isRemote; via = $(if ($isRemote) { $remote.via } else { $null })
        iface = $(if ($iface) {
            [ordered]@{ name = $iface.name; description = $iface.description; ip = $iface.ip; gateway = $iface.gateway; wireless = $iface.wireless; dns = $iface.dns }
        } else {
            [ordered]@{ name = ('sub-network via {0}' -f $gatewayIp); description = 'routed sub-network'; ip = $null; gateway = $gatewayIp; wireless = $false; dns = @() }
        })
        devices = $devices; error = $null
    }
}

function Resolve-Target([string]$Target) {
    if (-not $Target) { return @{ ok = $false; error = 'No target given.' } }
    $t = $Target.Trim()
    $ip = $null
    if ($t -match '^\d{1,3}(\.\d{1,3}){3}$') { $ip = $t }
    else {
        try { $ip = ([System.Net.Dns]::GetHostAddresses($t) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1).ToString() } catch { }
        if (-not $ip) { return @{ ok = $false; error = "Could not resolve '$t' to an IPv4 address." } }
    }
    if (-not $AllowAnyTarget -and -not (Test-PrivateIp $ip)) {
        return @{ ok = $false; error = "$ip is outside your local network. Restart with -AllowAnyTarget to reach public addresses." }
    }
    return @{ ok = $true; ip = $ip; input = $t }
}

function Get-PortBanner($Stream, [int]$PortNum, [string]$TargetHost, [int]$ReadMs = 700) {
    try {
        if ($HttpLikePorts -contains $PortNum) {
            $req = "HEAD / HTTP/1.0`r`nHost: $TargetHost`r`nUser-Agent: WifiMonitor`r`nConnection: close`r`n`r`n"
            $b = [Text.Encoding]::ASCII.GetBytes($req)
            $Stream.Write($b, 0, $b.Length); $Stream.Flush()
        }
        $Stream.ReadTimeout = $ReadMs
        $buf = New-Object byte[] 512
        $n = $Stream.Read($buf, 0, $buf.Length)
        if ($n -le 0) { return $null }
        $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        $txt = ($txt -replace '[^ -~\r\n\t]', '.').Trim()
        if ($txt.Length -gt 180) { $txt = $txt.Substring(0, 180) + '…' }
        return $txt
    } catch { return $null }
}

function Expand-PortSpec([string]$Spec, [int]$Max = 1024) {
    $list = New-Object System.Collections.Generic.List[int]
    $seen = @{}
    foreach ($part in ($Spec -split '[,\s;]+')) {
        if (-not $part) { continue }
        if ($list.Count -ge $Max) { break }
        if ($part -match '^(\d{1,5})\s*-\s*(\d{1,5})$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($i = $a; $i -le $b; $i++) {
                if ($i -ge 1 -and $i -le 65535 -and -not $seen.ContainsKey($i)) { $seen[$i] = 1; $list.Add($i) }
                if ($list.Count -ge $Max) { break }
            }
        } elseif ($part -match '^\d{1,5}$') {
            $i = [int]$part
            if ($i -ge 1 -and $i -le 65535 -and -not $seen.ContainsKey($i)) { $seen[$i] = 1; $list.Add($i) }
        }
    }
    return ,$list
}

function Invoke-PortScan([string]$TargetHost, [int[]]$Ports, [int]$TimeoutMs = 900, [switch]$Banners) {
    $res = New-Object System.Collections.Generic.List[object]
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $batch = 96
    for ($i = 0; $i -lt $Ports.Count; $i += $batch) {
        $slice = $Ports[$i..([math]::Min($i + $batch - 1, $Ports.Count - 1))]
        $pend = New-Object System.Collections.Generic.List[object]
        foreach ($pt in $slice) {
            try {
                $c = New-Object System.Net.Sockets.TcpClient
                $pend.Add(@{ port = $pt; client = $c; task = $c.ConnectAsync($TargetHost, $pt) })
            } catch { }
        }
        try {
            $arr = [System.Threading.Tasks.Task[]]@($pend | ForEach-Object { $_.task })
            [void][System.Threading.Tasks.Task]::WaitAll($arr, [int]$TimeoutMs)
        } catch { }
        foreach ($e in $pend) {
            $open = $false; $banner = $null
            try {
                if ($e.task.IsCompleted -and -not $e.task.IsFaulted -and $e.client.Connected) {
                    $open = $true
                    if ($Banners) { $banner = Get-PortBanner $e.client.GetStream() $e.port $TargetHost }
                }
            } catch { }
            try { $e.client.Close() } catch { }
            if ($open) {
                $res.Add([ordered]@{ port = $e.port; open = $true; service = $CommonPorts["$($e.port)"]; banner = $banner })
            }
        }
    }
    return [ordered]@{
        ok = $true; target = $TargetHost; scanned = $Ports.Count
        open = $res; openCount = $res.Count
        tookMs = [math]::Round($sw.Elapsed.TotalMilliseconds)
        t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
}

# Expands \n \r \t \0 \\ and \xNN so a request can be typed on one line in the browser.
function Expand-Escapes([string]$Text) {
    if (-not $Text) { return '' }
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $Text.Length; $i++) {
        if ($Text[$i] -ne '\' -or $i -eq $Text.Length - 1) { [void]$sb.Append($Text[$i]); continue }
        $i++
        switch ($Text[$i]) {
            'n' { [void]$sb.Append("`n") }
            'r' { [void]$sb.Append("`r") }
            't' { [void]$sb.Append("`t") }
            '0' { [void]$sb.Append([char]0) }
            '\' { [void]$sb.Append('\') }
            'x' {
                if ($i + 2 -lt $Text.Length -and $Text.Substring($i + 1, 2) -match '^[0-9a-fA-F]{2}$') {
                    [void]$sb.Append([char][convert]::ToInt32($Text.Substring($i + 1, 2), 16)); $i += 2
                } else { [void]$sb.Append('\x') }
            }
            default { [void]$sb.Append('\').Append($Text[$i]) }
        }
    }
    return $sb.ToString()
}

# One-shot netcat: connect, optionally send a payload, read what comes back, close.
function Invoke-TcpProbe([string]$TargetHost, [int]$PortNum, [string]$Data, [int]$ConnectMs = 3000, [int]$ReadMs = 1500, [int]$MaxBytes = 16384) {
    $out = [ordered]@{
        ok = $false; target = $TargetHost; port = $PortNum; connected = $false
        connectMs = $null; sentBytes = 0; receivedBytes = 0
        text = $null; hex = $null; truncated = $false; error = $null
        t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $task = $client.ConnectAsync($TargetHost, $PortNum)
        if (-not $task.Wait($ConnectMs)) { $out.error = "Connection to ${TargetHost}:$PortNum timed out after $ConnectMs ms."; return $out }
        if ($task.IsFaulted) { $out.error = $task.Exception.GetBaseException().Message; return $out }
        $out.connected = $true; $out.connectMs = [math]::Round($sw.Elapsed.TotalMilliseconds)
        $stream = $client.GetStream()

        if ($Data) {
            $payload = [Text.Encoding]::UTF8.GetBytes((Expand-Escapes $Data))
            $stream.Write($payload, 0, $payload.Length); $stream.Flush()
            $out.sentBytes = $payload.Length
        }

        $stream.ReadTimeout = $ReadMs
        $ms = New-Object IO.MemoryStream
        $buf = New-Object byte[] 4096
        $deadline = [datetime]::UtcNow.AddMilliseconds($ReadMs * 2)
        while ($ms.Length -lt $MaxBytes -and [datetime]::UtcNow -lt $deadline) {
            $n = 0
            try { $n = $stream.Read($buf, 0, $buf.Length) } catch { break }
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
        }
        $bytes = $ms.ToArray()
        $out.receivedBytes = $bytes.Length
        $out.truncated = ($bytes.Length -ge $MaxBytes)
        if ($bytes.Length -gt 0) {
            $out.text = ([Text.Encoding]::UTF8.GetString($bytes)) -replace '[^ -~\r\n\t]', '.'
            $hexMax = [math]::Min($bytes.Length, 1024)
            $out.hex = (($bytes[0..($hexMax - 1)] | ForEach-Object { $_.ToString('x2') }) -join ' ')
        }
        $out.ok = $true
    } catch {
        $out.error = $_.Exception.GetBaseException().Message
    } finally {
        if ($client) { try { $client.Close() } catch { } }
    }
    return $out
}

# Router pages often entity-encode the model name in <title> (&#70;&#54;… = "F6600P").
function Convert-FromHtmlEntities([string]$Text) {
    if (-not $Text) { return $Text }
    return ([regex]::Replace($Text, '&#(\d{1,6});', { param($m) [char][int]$m.Groups[1].Value }))
}

function Get-Sha256Hex([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ((($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) | ForEach-Object { $_.ToString('x2') }) -join '') }
    finally { $sha.Dispose() }
}

# Cookie-aware HTTP. A shared CookieContainer is what makes a form login work: the session
# cookie the router sets on the login page has to ride along on the POST that follows.
function Invoke-RouterHttp {
    param(
        [string]$Url,
        [System.Net.CookieContainer]$Cookies,
        [string]$Method = 'GET',
        [hashtable]$Form,
        [string]$Referer,
        [string]$BasicUser,
        [string]$BasicPass,
        [int]$TimeoutMs = 8000
    )
    $r = [ordered]@{ status = $null; headers = @{}; body = ''; error = $null }
    try {
        $rq = [System.Net.HttpWebRequest]::Create($Url)
        $rq.Method = $Method
        $rq.Timeout = $TimeoutMs; $rq.ReadWriteTimeout = $TimeoutMs
        $rq.AllowAutoRedirect = $true
        $rq.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) WifiMonitor'
        $rq.Proxy = $null                     # never send LAN admin traffic to a proxy
        if ($Cookies) { $rq.CookieContainer = $Cookies }
        if ($Referer) { $rq.Referer = $Referer }
        if ($BasicUser) {
            $rq.Headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${BasicUser}:${BasicPass}"))
        }
        if ($Method -eq 'POST') {
            $pairs = foreach ($k in $Form.Keys) {
                '{0}={1}' -f [uri]::EscapeDataString([string]$k), [uri]::EscapeDataString([string]$Form[$k])
            }
            $bytes = [Text.Encoding]::UTF8.GetBytes(($pairs -join '&'))
            $rq.ContentType = 'application/x-www-form-urlencoded; charset=UTF-8'
            $rq.ContentLength = $bytes.Length
            $rq.Headers['X-Requested-With'] = 'XMLHttpRequest'
            $st = $rq.GetRequestStream()
            try { $st.Write($bytes, 0, $bytes.Length) } finally { $st.Close() }
        }
        $resp = $rq.GetResponse()
        try {
            $r.status = [int]$resp.StatusCode
            foreach ($h in $resp.Headers.AllKeys) { $r.headers[$h] = $resp.Headers[$h] }
            $sr = New-Object IO.StreamReader($resp.GetResponseStream())
            try { $r.body = $sr.ReadToEnd() } finally { $sr.Close() }
        } finally { $resp.Close() }
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if ($resp) {
            $r.status = [int]$resp.StatusCode
            foreach ($h in $resp.Headers.AllKeys) { $r.headers[$h] = $resp.Headers[$h] }
            try {
                $sr = New-Object IO.StreamReader($resp.GetResponseStream())
                try { $r.body = $sr.ReadToEnd() } finally { $sr.Close() }
            } catch { }
        } else { $r.error = $_.Exception.Message }
    } catch { $r.error = $_.Exception.Message }
    return $r
}

# True once the response looks like an admin page rather than the login page.
#
# The test is the disappearance of the login form's own password field, named by $LoginField.
# Looking for a "logout" link instead does not work: on this ZTE the string logUser sits in
# the CSS of both pages, and the admin pages carry password inputs of their own for the
# WLAN keys, so a bare search for type="password" reports a login page that is not there.
function Test-LoggedIn([string]$Body, [string]$LoginField) {
    if (-not $Body) { return $false }
    if ($LoginField) { return (-not ($Body -match [regex]::Escape($LoginField))) }
    foreach ($m in [regex]::Matches($Body, '(?is)<input[^>]*>')) {
        if ($m.Value -match '(?i)type\s*=\s*["'']?password') { return $false }
    }
    return $true
}

<#
    Signs in to the router admin page with an HTML form POST.

    ZTE (F660 / F6600P and relatives) works like this, and the dashboard reproduces it:
      1. GET /                                     -> sets the SID session cookie
      2. GET /?_type=loginData&_tag=login_entry    -> JSON { sess_token, lockingTime, ... }
      3. GET /?_type=loginData&_tag=login_token    -> XML holding a short-lived nonce
      4. POST /?_type=loginData&_tag=login_entry   -> Username, _sessionTOKEN and
                                                      Password = sha256(password + nonce)
      Success is reported as login_need_refresh in the JSON reply.

    Anything else falls back to a generic form post: find the form holding the password
    field, carry over its hidden inputs, and submit the credentials in the clear. HTTP Basic
    is attempted only if the router answers 401, since there is no form to fill in that case.

    The password is only ever hashed or sent to the router: it is not part of the result.
#>
function Invoke-RouterLogin([string]$TargetUrl, [string]$User, [string]$Pass) {
    $out = [ordered]@{
        ok = $false; url = $TargetUrl; status = $null; statusText = $null; server = $null
        scheme = $null; title = $null; loginAttempted = $false; loggedIn = $null
        routerMessage = $null; lockingTime = $null; sessionCookies = @(); adminPageBytes = $null
        error = $null; hint = $null
        t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
    $root = $TargetUrl.TrimEnd('/') + '/'
    $jar = New-Object System.Net.CookieContainer

    # 1. Load the login page.
    $page = Invoke-RouterHttp -Url $root -Cookies $jar
    if ($page.error -and -not $page.status) { $out.error = $page.error; return $out }
    $out.status = $page.status
    $out.server = $page.headers['Server']
    if ($page.body -match '(?is)<title[^>]*>(.*?)</title>') {
        $out.title = Convert-FromHtmlEntities ($Matches[1].Trim() -replace '\s+', ' ')
    }

    # 2. Decide which scheme this router uses.
    $isZte = ($page.body -match 'Frm_Password' -and $page.body -match '_type=loginData')
    $hasForm = ($page.body -match '(?i)type\s*=\s*["'']?password')
    if ($page.status -eq 401 -or $page.headers['WWW-Authenticate']) { $out.scheme = 'basic' }
    elseif ($isZte) { $out.scheme = 'form-zte' }
    elseif ($hasForm) { $out.scheme = 'form' }
    elseif (Test-LoggedIn $page.body $null) { $out.scheme = 'none'; $out.loggedIn = $true }
    else { $out.scheme = 'unknown' }

    if (-not $User) {
        $out.ok = $true
        $out.hint = 'No ADMIN_LOGIN in .env, so no sign-in was attempted.'
        $out.statusText = [string]$out.status
        return $out
    }

    switch ($out.scheme) {
        'form-zte' {
            $out.loginAttempted = $true
            # sess_token for the POST
            $entry = Invoke-RouterHttp -Url ($root + '?_type=loginData&_tag=login_entry') -Cookies $jar -Referer $root
            $sessToken = $null; $locking = $null
            if ($entry.body -match '"sess_token"\s*:\s*"([^"]*)"') { $sessToken = $Matches[1] }
            # The router reports -1 for "not locked" and a positive count of seconds when it is.
            if ($entry.body -match '"lockingTime"\s*:\s*"?(-?\d+)"?') { $locking = [int]$Matches[1] }
            $out.lockingTime = $locking
            if ($locking -gt 0) {
                $out.ok = $true
                $out.loggedIn = $false
                $out.hint = "The router is rate-limiting sign-in for another $locking s after earlier failed attempts. Nothing was sent."
                return $out
            }
            # short-lived nonce the password is hashed with
            $tok = Invoke-RouterHttp -Url ($root + '?_type=loginData&_tag=login_token') -Cookies $jar -Referer $root
            $nonce = $null
            if ($tok.body -match '>\s*([^<>\s]+)\s*<') { $nonce = $Matches[1] } elseif ($tok.body) { $nonce = $tok.body.Trim() }
            if (-not $nonce) { $out.error = 'The router did not return a login token.'; return $out }

            $form = @{
                action        = 'login'
                Username      = $User
                Password      = (Get-Sha256Hex ($Pass + $nonce))
                _sessionTOKEN = $sessToken
            }
            $post = Invoke-RouterHttp -Url ($root + '?_type=loginData&_tag=login_entry') -Cookies $jar -Method POST -Form $form -Referer $root
            $out.status = $post.status
            if ($post.body -match '"login_need_refresh"\s*:\s*(true|1)') { $out.loggedIn = $true }
            if ($post.body -match '"loginErrMsg"\s*:\s*"([^"]*)"' -and $Matches[1]) { $out.routerMessage = $Matches[1] }
            if (-not $out.routerMessage -and $post.body -match '"promptMsg"\s*:\s*"([^"]*)"' -and $Matches[1]) { $out.routerMessage = $Matches[1] }
            if ($post.body -match '"lockingTime"\s*:\s*"?(-?\d+)"?') {
                $lt = [int]$Matches[1]
                if ($lt -gt 0) { $out.lockingTime = $lt }
            }

            # Confirm by re-loading the root with the authenticated session: the login
            # form's Frm_Password field is absent once the session is signed in.
            if ($out.loggedIn) {
                $after = Invoke-RouterHttp -Url $root -Cookies $jar -Referer $root
                $out.loggedIn = Test-LoggedIn $after.body 'Frm_Password'
                $out.adminPageBytes = $after.body.Length
                if ($after.body -match '(?is)<title[^>]*>(.*?)</title>') {
                    $out.title = Convert-FromHtmlEntities ($Matches[1].Trim() -replace '\s+', ' ')
                }
            } elseif ($null -eq $out.loggedIn) { $out.loggedIn = $false }
        }
        'form' {
            $out.loginAttempted = $true
            # Narrow to the form that holds the password field, then carry its fields over.
            $formHtml = $page.body
            foreach ($m in [regex]::Matches($page.body, '(?is)<form.*?</form>')) {
                if ($m.Value -match '(?i)type\s*=\s*["'']?password') { $formHtml = $m.Value; break }
            }
            $action = $root
            if ($formHtml -match '(?i)<form[^>]*action\s*=\s*["'']([^"'']+)') {
                $a = $Matches[1]
                $action = if ($a -match '^https?://') { $a } else { $root.TrimEnd('/') + '/' + $a.TrimStart('/') }
            }
            $userField = 'username'; $passField = 'password'
            if ($formHtml -match '(?is)<input[^>]*type\s*=\s*["'']?password["'']?[^>]*>') {
                if ($Matches[0] -match '(?i)name\s*=\s*["'']([^"'']+)') { $passField = $Matches[1] }
            }
            foreach ($m in [regex]::Matches($formHtml, '(?is)<input[^>]*>')) {
                if ($m.Value -match '(?i)type\s*=\s*["'']?(text|email)["'']?' -and $m.Value -match '(?i)name\s*=\s*["'']([^"'']+)') { $userField = $Matches[1]; break }
            }
            $form = @{ $userField = $User; $passField = $Pass }
            foreach ($m in [regex]::Matches($formHtml, '(?is)<input[^>]*type\s*=\s*["'']?hidden["'']?[^>]*>')) {
                if ($m.Value -match '(?i)name\s*=\s*["'']([^"'']+)') {
                    $hn = $Matches[1]; $hv = ''
                    if ($m.Value -match '(?i)value\s*=\s*["'']([^"'']*)') { $hv = $Matches[1] }
                    if (-not $form.ContainsKey($hn)) { $form[$hn] = $hv }
                }
            }
            $post = Invoke-RouterHttp -Url $action -Cookies $jar -Method POST -Form $form -Referer $root
            $out.status = $post.status
            $out.loggedIn = (Test-LoggedIn $post.body $passField)
            if (-not $out.loggedIn) {
                $after = Invoke-RouterHttp -Url $root -Cookies $jar -Referer $root
                $out.loggedIn = Test-LoggedIn $after.body $passField
                $out.adminPageBytes = $after.body.Length
            }
        }
        'basic' {
            # No form to submit when the router answers with a 401 challenge.
            $out.loginAttempted = $true
            $b = Invoke-RouterHttp -Url $root -Cookies $jar -BasicUser $User -BasicPass $Pass
            $out.status = $b.status
            $out.loggedIn = ($b.status -ge 200 -and $b.status -lt 400)
            if ($b.body -match '(?is)<title[^>]*>(.*?)</title>') {
                $out.title = Convert-FromHtmlEntities ($Matches[1].Trim() -replace '\s+', ' ')
            }
        }
    }

    foreach ($c in $jar.GetCookies([uri]$root)) { $out.sessionCookies += $c.Name }

    $out.statusText = switch ($out.status) {
        200 { 'OK' } 301 { 'Redirect' } 302 { 'Redirect' } 401 { 'Authentication required' }
        403 { 'Forbidden' } 404 { 'Not found' } default { [string]$out.status }
    }
    $out.hint = if ($out.loggedIn -eq $true -and $out.scheme -eq 'form-zte') {
            'Signed in with a form POST (ZTE flow: password hashed as sha256(password + login token)).'
        } elseif ($out.loggedIn -eq $true -and $out.scheme -eq 'form') {
            'Signed in with a generic form POST.'
        } elseif ($out.loggedIn -eq $true -and $out.scheme -eq 'basic') {
            'Signed in over HTTP Basic auth: this router does not use a login form.'
        } elseif ($out.loggedIn -eq $true) {
            'The admin page is already open without a sign-in.'
        } elseif ($out.lockingTime -gt 0) {
            "The router rejected the sign-in and is locking further attempts for $($out.lockingTime) s."
        } elseif ($out.loginAttempted) {
            'The router refused the credentials in .env. Check ADMIN_LOGIN and ADMIN_PASSWORD.'
        } else {
            'No login form or auth challenge was found on that page.'
        }
    $out.ok = $true
    return $out
}

# ---------------------------------------------------------------------------------------------
# Per-device statistics and throughput.
#
# What the router can and cannot tell us, confirmed against an F6600P:
#   * wlan_client_stat_lua.lua -> per Wi-Fi client: RSSI, SNR, noise, negotiated Rx/Tx PHY
#     rate (kbps), 802.11 mode, channel width, MCS and seconds connected. No byte counters.
#   * status_lan_info_lua.lua  -> per Ethernet interface: InBytes/OutBytes/InPkts/OutPkts.
#     Real traffic, but per port, not per device.
#   * accessdev_data           -> every attached device (wired included): MAC, IP, hostname.
#
# So there is no per-device byte counter to read. Throughput below is measured by
# differentiating counters that genuinely exist, and a device's link rate is reported as
# the negotiated rate it is, never dressed up as consumption.
# ---------------------------------------------------------------------------------------------
function ConvertFrom-ZteXml([string]$Xml) {
    $out = New-Object System.Collections.Generic.List[object]
    if (-not $Xml) { return ,$out }
    foreach ($inst in [regex]::Matches($Xml, '(?s)<Instance>(.*?)</Instance>')) {
        $o = [ordered]@{}
        foreach ($m in [regex]::Matches($inst.Groups[1].Value, '(?s)<ParaName>([^<]*)</ParaName>\s*<ParaValue>([^<]*)</ParaValue>')) {
            $k = $m.Groups[1].Value -replace '^_LuQUID_', ''
            $o[$k] = Convert-FromHtmlEntities $m.Groups[2].Value
        }
        if ($o.Count) { $out.Add($o) }
    }
    return ,$out
}

# Logs in with the ZTE flow and hands back the cookie jar, so follow-up data calls reuse one
# router session instead of signing in again on every poll.
function New-RouterSession([string]$Root, [string]$User, [string]$Pass) {
    $r = [ordered]@{ ok = $false; jar = (New-Object System.Net.CookieContainer); error = $null; lockingTime = $null }
    $page = Invoke-RouterHttp -Url $Root -Cookies $r.jar
    if ($page.error -and -not $page.status) { $r.error = $page.error; return $r }
    if (-not ($page.body -match 'Frm_Password' -and $page.body -match '_type=loginData')) {
        $r.error = 'Per-device statistics use the ZTE data endpoints, and this router did not present that login page.'
        return $r
    }
    $entry = Invoke-RouterHttp -Url ($Root + '?_type=loginData&_tag=login_entry') -Cookies $r.jar -Referer $Root
    $sessToken = $null
    if ($entry.body -match '"sess_token"\s*:\s*"([^"]*)"') { $sessToken = $Matches[1] }
    if ($entry.body -match '"lockingTime"\s*:\s*"?(-?\d+)"?') {
        $lt = [int]$Matches[1]
        if ($lt -gt 0) { $r.lockingTime = $lt; $r.error = "The router is locking sign-in for $lt s after earlier failures."; return $r }
    }
    $tok = Invoke-RouterHttp -Url ($Root + '?_type=loginData&_tag=login_token') -Cookies $r.jar -Referer $Root
    $nonce = $null
    if ($tok.body -match '>\s*([^<>\s]+)\s*<') { $nonce = $Matches[1] } elseif ($tok.body) { $nonce = $tok.body.Trim() }
    if (-not $nonce) { $r.error = 'The router did not return a login token.'; return $r }
    $form = @{ action = 'login'; Username = $User; Password = (Get-Sha256Hex ($Pass + $nonce)); _sessionTOKEN = $sessToken }
    $post = Invoke-RouterHttp -Url ($Root + '?_type=loginData&_tag=login_entry') -Cookies $r.jar -Method POST -Form $form -Referer $Root
    if ($post.body -match '"login_need_refresh"\s*:\s*(true|1)') { $r.ok = $true }
    else {
        if ($post.body -match '"loginErrMsg"\s*:\s*"([^"]*)"' -and $Matches[1]) { $r.error = Convert-FromHtmlEntities $Matches[1] }
        else { $r.error = 'The router refused the .env credentials.' }
    }
    return $r
}

# A ZTE data endpoint only answers once the matching page has been "visited" in the session,
# and it reports <IF_ERRORSTR>SessionTimeout</IF_ERRORSTR> otherwise. So we open the status
# page first, then pull each data tag.
function Get-RouterStatsRaw([string]$Root, [System.Net.CookieContainer]$Jar) {
    $out = @{ sessionValid = $true; wlan = $null; lan = $null; devices = $null }
    $statusRef = $Root + '?_type=menuView&_tag=localNetStatus&Menu3Location=0'
    [void](Invoke-RouterHttp -Url $statusRef -Cookies $Jar -Referer $Root)
    $hdrRef = $statusRef
    $fetch = {
        param($Tag, $Extra)
        $u = $Root + '?_type=menuData&_tag=' + $Tag + $Extra + '&_=' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        return (Invoke-RouterHttp -Url $u -Cookies $Jar -Referer $hdrRef)
    }
    $w = & $fetch 'wlan_client_stat_lua.lua' '&InstNum=20'
    if ($w.body -match 'SessionTimeout') { $out.sessionValid = $false; return $out }
    $out.wlan = ConvertFrom-ZteXml $w.body

    $l = & $fetch 'status_lan_info_lua.lua' '&InstNum=20'
    if ($l.body -notmatch 'SessionTimeout') { $out.lan = ConvertFrom-ZteXml $l.body }

    $d = Invoke-RouterHttp -Url ($Root + '?_type=hiddenData&_tag=accessdev_data&DeveiceType=ALL&_=' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) -Cookies $Jar -Referer $hdrRef
    if ($d.body -notmatch 'SessionTimeout') { $out.devices = ConvertFrom-ZteXml $d.body }
    return $out
}

# This PC's real throughput, straight from the NIC byte counters (no admin rights needed).
# Caches the previous read so the first call primes it and later calls report bytes/sec.
$script:NicPrev = @{}
function Get-LocalThroughput {
    $out = New-Object System.Collections.Generic.List[object]
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    try { $stats = Get-NetAdapterStatistics -ErrorAction Stop } catch { return ,$out }
    foreach ($s in $stats) {
        if (($s.ReceivedBytes + $s.SentBytes) -le 0) { continue }
        $name = $s.Name
        $rx = $null; $tx = $null
        if ($script:NicPrev.ContainsKey($name)) {
            $p = $script:NicPrev[$name]
            $dt = ($now - $p.t) / 1000.0
            if ($dt -gt 0.2) {
                $rx = [math]::Max(0, [math]::Round((($s.ReceivedBytes - $p.rx) * 8 / $dt) / 1000, 1))
                $tx = [math]::Max(0, [math]::Round((($s.SentBytes - $p.tx) * 8 / $dt) / 1000, 1))
            }
        }
        $script:NicPrev[$name] = @{ rx = $s.ReceivedBytes; tx = $s.SentBytes; t = $now }
        $out.Add([ordered]@{
            name = $name; downKbps = $rx; upKbps = $tx
            rxTotal = [int64]$s.ReceivedBytes; txTotal = [int64]$s.SentBytes
        })
    }
    return ,$out
}

# Builds the per-device + throughput payload. Keeps one logged-in router session and the
# previous interface byte counters across calls so throughput is a real delta, not a guess.
$script:RouterSess = $null
$script:IfPrev = @{}
function Get-RouterTraffic([string]$TargetUrl, [string]$User, [string]$Pass) {
    $out = [ordered]@{
        ok = $false; t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        loggedIn = $false; error = $null; note = $null
        clients = @(); interfaces = @(); local = (Get-LocalThroughput)
    }
    if (-not $User) { $out.error = 'No ADMIN_LOGIN in .env, so the router cannot be queried.'; return $out }
    $root = $TargetUrl.TrimEnd('/') + '/'

    $ensure = {
        if (-not $script:RouterSess -or -not $script:RouterSess.ok) {
            $script:RouterSess = New-RouterSession $root $User $Pass
        }
        return $script:RouterSess
    }
    $sess = & $ensure
    if (-not $sess.ok) { $out.error = $sess.error; if ($sess.lockingTime) { $out.note = "Locked for $($sess.lockingTime) s." }; return $out }

    $raw = Get-RouterStatsRaw $root $sess.jar
    if (-not $raw.sessionValid) {
        # Session expired on the router side: sign in once more and retry.
        $script:RouterSess = New-RouterSession $root $User $Pass
        if (-not $script:RouterSess.ok) { $out.error = $script:RouterSess.error; return $out }
        $raw = Get-RouterStatsRaw $root $script:RouterSess.jar
        if (-not $raw.sessionValid) { $out.error = 'Router kept returning SessionTimeout for the data endpoints.'; return $out }
    }
    $out.loggedIn = $true

    # Per-device: only rows that are actual clients (have a MAC + IP), not the SSID template rows.
    # Iterate the List directly: @() around a List[OrderedDictionary] throws in PS 5.1.
    $clients = New-Object System.Collections.Generic.List[object]
    if ($raw.wlan) { foreach ($c in $raw.wlan) {
        if (-not $c.MACAddress -or -not $c.IPAddress) { continue }
        $rxRate = if ($c.RxRate) { [int64]$c.RxRate } else { $null }   # kbps, negotiated PHY rate
        $txRate = if ($c.TxRate) { [int64]$c.TxRate } else { $null }
        $clients.Add([ordered]@{
            mac = ($c.MACAddress.ToUpperInvariant() -replace ':', '-')
            ip = $c.IPAddress; hostname = $c.HostName
            rssi = $(if ($c.RSSI) { [int]$c.RSSI } else { $null })
            snr = $(if ($c.SNR) { [int]$c.SNR } else { $null })
            rxRateKbps = $rxRate; txRateKbps = $txRate
            mode = $c.CurrentMode; width = $c.BAND; ssid = $c.AliasName
            linkSec = $(if ($c.LinkTime) { [int]$c.LinkTime } else { $null })
        })
    } }
    $out.clients = $clients

    # Per-interface throughput by differentiating cumulative byte counters between polls.
    $ifs = New-Object System.Collections.Generic.List[object]
    if ($raw.lan) { foreach ($i in $raw.lan) {
        $id = $i._InstID
        if (-not $id) { continue }
        $inB = [int64]$i.InBytes; $outB = [int64]$i.OutBytes
        if ($inB -eq 0 -and $outB -eq 0 -and $i.Status -ne '0') { continue }   # skip down ports
        $down = $null; $up = $null
        if ($script:IfPrev.ContainsKey($id)) {
            $p = $script:IfPrev[$id]
            $dt = ($out.t - $p.t) / 1000.0
            # InBytes rising = data going INTO the router from the LAN side = client upload.
            if ($dt -gt 0.5 -and $inB -ge $p.inB -and $outB -ge $p.outB) {
                $down = [math]::Round((($outB - $p.outB) * 8 / $dt) / 1000, 1)
                $up   = [math]::Round((($inB  - $p.inB ) * 8 / $dt) / 1000, 1)
            }
        }
        $script:IfPrev[$id] = @{ inB = $inB; outB = $outB; t = $out.t }
        $ifs.Add([ordered]@{
            id = $id; status = $i.Status
            downKbps = $down; upKbps = $up
            inTotal = $inB; outTotal = $outB
        })
    } }
    $out.interfaces = $ifs
    $out.ok = $true
    return $out
}

# ---------------------------------------------------------------------------------------------
# HTTP server (localhost only)
# ---------------------------------------------------------------------------------------------
function Get-HistoryCopy {
    [System.Threading.Monitor]::Enter($State.History.SyncRoot)
    try { return ,($State.History.ToArray()) } finally { [System.Threading.Monitor]::Exit($State.History.SyncRoot) }
}

function ConvertTo-JsonText($Object) {
    return (ConvertTo-Json -InputObject $Object -Depth 8 -Compress)
}

function Send-Response($Ctx, [int]$Code, [string]$ContentType, $Body) {
    $res = $Ctx.Response
    if ($Body -is [byte[]]) { $bytes = $Body } else { $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Body) }
    $res.StatusCode = $Code
    $res.ContentType = $ContentType
    $res.Headers['Cache-Control'] = 'no-store'
    $res.Headers['X-Content-Type-Options'] = 'nosniff'
    $res.ContentLength64 = $bytes.Length
    try { $res.OutputStream.Write($bytes, 0, $bytes.Length) } finally { $res.OutputStream.Close() }
}

function Send-Json($Ctx, $Object, [int]$Code = 200) { Send-Response $Ctx $Code 'application/json; charset=utf-8' (ConvertTo-JsonText $Object) }

function Read-JsonBody($Ctx) {
    $req = $Ctx.Request
    if (-not $req.HasEntityBody) { return $null }
    $sr = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    try { $txt = $sr.ReadToEnd() } finally { $sr.Close() }
    if (-not $txt) { return $null }
    try { return (ConvertFrom-Json $txt) } catch { return $null }
}

function Get-NetworkSummary($Rows) {
    $agg = @{}
    foreach ($r in $Rows) {
        if (-not $r.connected -or -not $r.ssid) { continue }
        $k = [string]$r.ssid
        if (-not $agg.ContainsKey($k)) {
            $agg[$k] = @{ ssid = $k; n = 0; score = 0.0; rssi = 0.0; rssiN = 0; lat = 0.0; latN = 0; loss = 0.0; lossN = 0; dns = 0.0; dnsN = 0; rx = 0.0; rxN = 0; first = $r.t; last = $r.t; bssids = @{}; bands = @{} }
        }
        $a = $agg[$k]
        $a.n++; $a.score += $r.score; $a.last = $r.t
        if ($null -ne $r.rssi) { $a.rssi += $r.rssi; $a.rssiN++ }
        $lat = $r.netLatency; if ($null -eq $lat) { $lat = $r.tcpLatency }
        if ($null -ne $lat) { $a.lat += $lat; $a.latN++ }
        $l = $r.gwLoss; if ($null -ne $r.netLoss -and ($null -eq $l -or $r.netLoss -gt $l)) { $l = $r.netLoss }
        if ($null -ne $l) { $a.loss += $l; $a.lossN++ }
        if ($null -ne $r.dnsMs) { $a.dns += $r.dnsMs; $a.dnsN++ }
        if ($r.rx -gt 0) { $a.rx += $r.rx; $a.rxN++ }
        if ($r.bssid) { $a.bssids[[string]$r.bssid] = 1 }
        if ($r.band) { $a.bands[[string]$r.band] = 1 }
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($a in $agg.Values) {
        $avg = { param($sum, $n) if ($n -gt 0) { [math]::Round($sum / $n, 1) } else { $null } }
        $out.Add([ordered]@{
            ssid = $a.ssid; samples = $a.n; firstSeen = $a.first; lastSeen = $a.last
            avgScore = (& $avg $a.score $a.n); avgRssi = (& $avg $a.rssi $a.rssiN); avgLatency = (& $avg $a.lat $a.latN)
            avgLoss = (& $avg $a.loss $a.lossN); avgDns = (& $avg $a.dns $a.dnsN); avgRx = (& $avg $a.rx $a.rxN)
            accessPoints = $a.bssids.Count; bands = @($a.bands.Keys | Sort-Object)
        })
    }
    return ,$out
}

function Invoke-Route($Ctx) {
    $req  = $Ctx.Request
    $path = $req.Url.AbsolutePath.TrimEnd('/')
    if ($path -eq '') { $path = '/' }

    # Basic protection against DNS rebinding / cross-site calls from other web pages.
    # $AllowedHosts is built at startup: localhost always, plus the LAN name and this
    # PC's private IPs when -Lan is used.
    $hostHeader = ($req.Headers['Host'] -replace ':\d+$', '').ToLowerInvariant()
    if (-not $AllowedHosts.ContainsKey($hostHeader)) { Send-Response $Ctx 403 'text/plain' 'Forbidden'; return }
    if ($req.HttpMethod -eq 'POST' -and $req.Headers['X-WifiMonitor'] -ne '1') { Send-Response $Ctx 403 'text/plain' 'Forbidden'; return }

    switch ($path) {
        '/' {
            $file = Join-Path $ScriptDir 'index.html'
            if (Test-Path $file) { Send-Response $Ctx 200 'text/html; charset=utf-8' ([IO.File]::ReadAllBytes($file)) }
            else { Send-Response $Ctx 500 'text/plain' "index.html not found next to WifiMonitor.ps1 ($ScriptDir)" }
        }
        '/api/status' {
            Send-Json $Ctx ([ordered]@{
                version = $AppVersion; host = $env:COMPUTERNAME; startedAt = $State.StartedAt; samples = $State.SampleCount
                config = [ordered]@{ intervalSec = $IntervalSec; scanIntervalSec = $ScanIntervalSec; internetTarget = $InternetTarget; dnsTestDomain = $DnsTestDomain; historyHours = $HistoryHours; retentionDays = $RetentionDays; dataDir = $DataDir
                    lanTools = (-not $NoLanTools); allowAnyTarget = [bool]$AllowAnyTarget; routerCreds = [bool]$RouterAdmin.login }
                error = $State.Error; latest = $State.Latest
            })
        }
        '/api/history' {
            # Parse defensively: a non-numeric ?minutes=abc must not 500 the endpoint.
            $minutes = 60
            [int]$parsedMin = 0
            if ([int]::TryParse([string]$req.QueryString['minutes'], [ref]$parsedMin) -and $parsedMin -gt 0) { $minutes = [math]::Min($parsedMin, 525600) }
            $maxPoints = 720
            [int]$parsedMax = 0
            if ([int]::TryParse([string]$req.QueryString['max'], [ref]$parsedMax) -and $parsedMax -gt 0) { $maxPoints = [math]::Min($parsedMax, 10000) }
            $cutoff = [DateTimeOffset]::UtcNow.AddMinutes(-$minutes).ToUnixTimeMilliseconds()
            $all = Get-HistoryCopy
            $rows = New-Object System.Collections.Generic.List[object]
            foreach ($r in $all) { if ($r.t -ge $cutoff) { $rows.Add($r) } }
            $points = New-Object System.Collections.Generic.List[object]
            if ($rows.Count -gt 0) {
                $stride = [math]::Max(1, [math]::Ceiling($rows.Count / $maxPoints))
                for ($i = 0; $i -lt $rows.Count; $i += $stride) { $points.Add($rows[$i]) }
                if ((($rows.Count - 1) % $stride) -ne 0) { $points.Add($rows[$rows.Count - 1]) }
            }
            Send-Json $Ctx ([ordered]@{ minutes = $minutes; total = $rows.Count; points = $points; networks = (Get-NetworkSummary $rows) })
        }
        '/api/scan' {
            if ($req.QueryString['refresh'] -eq '1' -or -not $State.Scan) { $State.Scan = Get-WlanScan }
            Send-Json $Ctx $State.Scan
        }
        '/api/events' {
            [System.Threading.Monitor]::Enter($State.Events.SyncRoot)
            try { $ev = $State.Events.ToArray() } finally { [System.Threading.Monitor]::Exit($State.Events.SyncRoot) }
            [array]::Reverse($ev)
            Send-Json $Ctx ([ordered]@{ events = $ev })
        }
        '/api/profiles' { Send-Json $Ctx ([ordered]@{ profiles = @(Get-WlanProfiles) }) }
        '/api/lan' {
            if ($NoLanTools) { Send-Json $Ctx @{ ok = $false; error = 'LAN tools are disabled (-NoLanTools).' } 403; return }
            # A plain GET never sweeps: it returns interfaces plus any previous result, so
            # opening the dashboard does not put traffic on the network unasked.
            $refresh = ($req.QueryString['refresh'] -eq '1' -or $req.HttpMethod -eq 'POST')
            if ($refresh) {
                $cidr = $req.QueryString['cidr']
                $body = $null
                if ($req.HttpMethod -eq 'POST') { $body = Read-JsonBody $Ctx; if ($body -and $body.cidr) { $cidr = [string]$body.cidr } }
                Write-Host ("Scanning the local network{0}..." -f $(if ($cidr) { " ($cidr)" } else { '' })) -ForegroundColor Yellow
                $State.Lan = Get-LanDevices -Cidr $cidr
            }
            Send-Json $Ctx ([ordered]@{
                scan = $State.Lan
                interfaces = (Get-LocalNetworks)
                routedSubnets = (Get-RoutedSubnets)
                allowAnyTarget = [bool]$AllowAnyTarget
                commonPorts = $CommonPorts
                defaultPorts = $DefaultScanPorts
                router = [ordered]@{
                    configured = [bool]$RouterAdmin.login
                    login = $RouterAdmin.login
                    url = $RouterAdmin.url
                    source = $RouterAdmin.source
                }
            })
        }
        '/api/ports' {
            if ($NoLanTools) { Send-Json $Ctx @{ ok = $false; error = 'LAN tools are disabled (-NoLanTools).' } 403; return }
            if ($req.HttpMethod -ne 'POST') { Send-Response $Ctx 405 'text/plain' 'Use POST'; return }
            $body = Read-JsonBody $Ctx
            if (-not $body) { Send-Json $Ctx @{ ok = $false; error = 'Expected a JSON body.' } 400; return }
            $t = Resolve-Target ([string]$body.host)
            if (-not $t.ok) { Send-Json $Ctx @{ ok = $false; error = $t.error } 400; return }
            $ports = $DefaultScanPorts
            if ($body.ports) { $ports = Expand-PortSpec ([string]$body.ports) 1024 }
            if (-not $ports -or $ports.Count -eq 0) { Send-Json $Ctx @{ ok = $false; error = 'No valid ports in that list.' } 400; return }
            $banners = [bool]$body.banners
            Write-Host ("Checking {0} port(s) on {1}..." -f $ports.Count, $t.ip) -ForegroundColor Yellow
            $r = Invoke-PortScan -TargetHost $t.ip -Ports ([int[]]$ports) -Banners:$banners
            $r.target = $t.ip
            Send-Json $Ctx $r
        }
        '/api/tcp' {
            if ($NoLanTools) { Send-Json $Ctx @{ ok = $false; error = 'LAN tools are disabled (-NoLanTools).' } 403; return }
            if ($req.HttpMethod -ne 'POST') { Send-Response $Ctx 405 'text/plain' 'Use POST'; return }
            $body = Read-JsonBody $Ctx
            if (-not $body) { Send-Json $Ctx @{ ok = $false; error = 'Expected a JSON body.' } 400; return }
            $t = Resolve-Target ([string]$body.host)
            if (-not $t.ok) { Send-Json $Ctx @{ ok = $false; error = $t.error } 400; return }
            $p = 0; try { $p = [int]$body.port } catch { }
            if ($p -lt 1 -or $p -gt 65535) { Send-Json $Ctx @{ ok = $false; error = 'Port must be between 1 and 65535.' } 400; return }
            $readMs = 1500; if ($body.readMs) { try { $readMs = [math]::Min(10000, [math]::Max(100, [int]$body.readMs)) } catch { } }
            Write-Host ("TCP probe {0}:{1}" -f $t.ip, $p) -ForegroundColor Yellow
            Send-Json $Ctx (Invoke-TcpProbe -TargetHost $t.ip -PortNum $p -Data ([string]$body.data) -ReadMs $readMs)
        }
        '/api/router/check' {
            if ($NoLanTools) { Send-Json $Ctx @{ ok = $false; error = 'LAN tools are disabled (-NoLanTools).' } 403; return }
            if ($req.HttpMethod -ne 'POST') { Send-Response $Ctx 405 'text/plain' 'Use POST'; return }
            $body = Read-JsonBody $Ctx
            $target = $RouterAdmin.url
            if ($body -and $body.url) { $target = [string]$body.url }
            if (-not $target) {
                $gw = (Get-LocalNetworks | Where-Object { $_.gateway } | Select-Object -First 1).gateway
                if (-not $gw) { Send-Json $Ctx @{ ok = $false; error = 'No default gateway found. Set ROUTER_URL in .env.' } 400; return }
                $target = "http://$gw/"
            }
            if ($target -notmatch '^https?://') { $target = "http://$target" }
            $hostOnly = ([uri]$target).Host
            $t = Resolve-Target $hostOnly
            if (-not $t.ok) { Send-Json $Ctx @{ ok = $false; error = $t.error } 400; return }
            Write-Host ("Signing in to the router admin page at {0}" -f $target) -ForegroundColor Yellow
            Send-Json $Ctx (Invoke-RouterLogin $target $RouterAdmin.login $RouterAdmin.password)
        }
        '/api/router/clip' {
            # Copies a credential to the Windows clipboard from this process, so the value is
            # never put in an HTTP response or handled by the browser.
            if ($req.HttpMethod -ne 'POST') { Send-Response $Ctx 405 'text/plain' 'Use POST'; return }
            $body = Read-JsonBody $Ctx
            $what = 'password'
            if ($body -and $body.what) { $what = [string]$body.what }
            $value = if ($what -eq 'login') { $RouterAdmin.login } else { $RouterAdmin.password }
            if (-not $value) { Send-Json $Ctx @{ ok = $false; error = "No $what found in .env (expected ADMIN_LOGIN / ADMIN_PASSWORD)." } 400; return }
            $copied = $false; $err = $null
            try { Set-Clipboard -Value $value; $copied = $true }
            catch {
                try { $value | & "$env:SystemRoot\System32\clip.exe"; $copied = $true } catch { $err = $_.Exception.Message }
            }
            Send-Json $Ctx ([ordered]@{ ok = $copied; what = $what; length = $value.Length; error = $err })
        }
        '/api/traffic' {
            if ($NoLanTools) { Send-Json $Ctx @{ ok = $false; error = 'LAN tools are disabled (-NoLanTools).' } 403; return }
            if (-not $RouterAdmin.login) { Send-Json $Ctx @{ ok = $false; error = 'No ADMIN_LOGIN / ADMIN_PASSWORD in .env, so the router cannot be queried.' } 400; return }
            $target = $RouterAdmin.url
            if (-not $target) {
                $gw = (Get-LocalNetworks | Where-Object { $_.gateway } | Select-Object -First 1).gateway
                if (-not $gw) { Send-Json $Ctx @{ ok = $false; error = 'No default gateway found. Set ROUTER_URL in .env.' } 400; return }
                $target = "http://$gw/"
            }
            if ($target -notmatch '^https?://') { $target = "http://$target" }
            $t = Resolve-Target ([uri]$target).Host
            if (-not $t.ok) { Send-Json $Ctx @{ ok = $false; error = $t.error } 400; return }
            Send-Json $Ctx (Get-RouterTraffic $target $RouterAdmin.login $RouterAdmin.password)
        }
        '/api/speedtest' {
            if ($req.HttpMethod -ne 'POST') { Send-Response $Ctx 405 'text/plain' 'Use POST'; return }
            Write-Host 'Running speed test...' -ForegroundColor Yellow
            Send-Json $Ctx (Invoke-SpeedTest)
        }
        '/api/export.csv' {
            $all = Get-HistoryCopy
            $objs = foreach ($r in $all) { [pscustomobject]$r }
            $csv = ''
            if ($objs) { $csv = ($objs | ConvertTo-Csv -NoTypeInformation) -join "`r`n" }
            $Ctx.Response.Headers['Content-Disposition'] = ('attachment; filename="wifi-history-{0}.csv"' -f (Get-Date).ToString('yyyyMMdd-HHmm'))
            Send-Response $Ctx 200 'text/csv; charset=utf-8' $csv
        }
        default { Send-Response $Ctx 404 'text/plain' 'Not found' }
    }
}

# In self-test mode every function above is now defined; stop before serving so a
# test harness can dot-source this file and call the functions directly.
if ($SelfTest) { return }

# Private IPv4 addresses on this machine, and the primary one (the interface that
# holds the default route) used in the LAN URL and the router-DNS instructions.
function Get-LanIPv4 {
    $all = New-Object System.Collections.Generic.List[string]
    $primary = $null
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne 'Up' -or $ni.NetworkInterfaceType -eq 'Loopback') { continue }
            $props = $ni.GetIPProperties()
            $hasGw = @($props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0' }).Count -gt 0
            foreach ($ua in $props.UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne 'InterNetwork') { continue }
                $ip = $ua.Address.ToString()
                if ($ip -like '169.254.*') { continue }
                if (-not $all.Contains($ip)) { [void]$all.Add($ip) }
                if ($hasGw -and -not $primary) { $primary = $ip }
            }
        }
    } catch {}
    if (-not $primary -and $all.Count -gt 0) { $primary = $all[0] }
    return @{ primary = $primary; all = $all }
}

$lanIp = Get-LanIPv4
$hostLower = $Hostname.ToLowerInvariant()

# Host-header allowlist (DNS-rebinding guard). localhost always; LAN name + this
# PC's private IPs only when serving to the network.
$AllowedHosts = @{ 'localhost' = $true; '127.0.0.1' = $true }
if ($Lan) {
    $AllowedHosts[$hostLower] = $true
    foreach ($ip in $lanIp.all) { $AllowedHosts[$ip] = $true }
}

$portSuffix = if ($Port -eq 80) { '' } else { ":$Port" }
$listener = $null

if ($Lan) {
    $isAdmin = $false
    try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator) } catch {}
    if ($isAdmin) {
        # Open the Windows Firewall for this port (idempotent enough: a duplicate rule is harmless).
        try { & netsh advfirewall firewall add rule name="WifiMonitor $Port" dir=in action=allow protocol=TCP localport=$Port | Out-Null } catch {}
    }
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://+:$Port/")           # all interfaces: localhost, LAN IP and the host name
    try { $l.Start(); $listener = $l }
    catch {
        $l.Close()
        $State.Running = $false
        $acct = "$env:USERDOMAIN\$env:USERNAME"
        Write-Host ''
        Write-Host "Could not bind the whole network on port $Port." -ForegroundColor Red
        Write-Host 'Windows needs a one-time elevated setup to serve to the LAN. Either RUN THIS WINDOW AS ADMINISTRATOR,' -ForegroundColor Yellow
        Write-Host 'or run these two commands once in an elevated PowerShell, then start WifiMonitor again:' -ForegroundColor Yellow
        Write-Host ''
        Write-Host "    netsh http add urlacl url=http://+:$Port/ user=`"$acct`"" -ForegroundColor Cyan
        Write-Host "    netsh advfirewall firewall add rule name=`"WifiMonitor $Port`" dir=in action=allow protocol=TCP localport=$Port" -ForegroundColor Cyan
        Write-Host ''
        Write-Host 'Tip: a quick way is to right-click Start > "Windows PowerShell (Admin)", paste both lines, then run Start-WifiMonitor.' -ForegroundColor DarkGray
        exit 1
    }
} else {
    for ($p = $Port; $p -lt ($Port + 10); $p++) {
        $l = New-Object System.Net.HttpListener
        $l.Prefixes.Add("http://localhost:$p/")
        try { $l.Start(); $listener = $l; $Port = $p; $portSuffix = if ($Port -eq 80) { '' } else { ":$Port" }; break } catch { $l.Close() }
    }
    if (-not $listener) {
        $State.Running = $false
        throw "Could not open a local port between $Port and $($Port + 9). Close the other app using it or pass -Port."
    }
}

$url = "http://localhost$portSuffix/"
Write-Host ''
if ($Lan) {
    $nameUrl = "http://$Hostname$portSuffix/"
    $ipUrl   = if ($lanIp.primary) { "http://$($lanIp.primary)$portSuffix/" } else { $null }
    Write-Host 'Serving to the LOCAL NETWORK (all interfaces).' -ForegroundColor Green
    Write-Host ("  This PC:   {0}" -f $url)
    if ($ipUrl) { Write-Host ("  By IP:     {0}" -f $ipUrl) -ForegroundColor Green }
    Write-Host ("  By name:   {0}" -f $nameUrl) -ForegroundColor Green
    Write-Host ''
    Write-Host 'To make the name work on every machine, add a local DNS / host entry in your ROUTER:' -ForegroundColor Yellow
    Write-Host ("    {0}   ->   {1}" -f $Hostname, ($lanIp.primary)) -ForegroundColor Cyan
    Write-Host '  (Router admin > LAN / DHCP / DNS > "static DNS" or "host name" / "address reservation".)' -ForegroundColor DarkGray
    Write-Host '  Until that entry exists, other machines can still use the By-IP URL above.' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host 'SECURITY: the dashboard AND its tools (port scan, TCP/netcat, copy router password) are now' -ForegroundColor Magenta
    Write-Host '          reachable by every device on this network. Only do this on a network you trust.' -ForegroundColor Magenta
} else {
    Write-Host "Dashboard: $url" -ForegroundColor Green
    Write-Host 'Localhost only. Pass -Lan to serve the whole network.' -ForegroundColor DarkGray
}
Write-Host ''
Write-Host "Sampling every $IntervalSec s, nearby-network scan every $ScanIntervalSec s. Data: $DataDir"
Write-Host 'Keep this window open while monitoring. Press Ctrl+C to stop.' -ForegroundColor DarkGray
if (-not $NoBrowser) { Start-Process $url }

try {
    while ($listener.IsListening) {
        $task = $listener.GetContextAsync()
        while (-not $task.Wait(500)) { }   # short waits keep Ctrl+C responsive
        $ctx = $task.GetAwaiter().GetResult()
        try { Invoke-Route $ctx }
        catch {
            Write-Warning ("{0} {1}: {2}" -f $ctx.Request.HttpMethod, $ctx.Request.Url.AbsolutePath, $_.Exception.Message)
            try { Send-Json $ctx @{ error = $_.Exception.Message } 500 } catch { }
        }
    }
} finally {
    Write-Host 'Stopping...'
    $State.Running = $false
    try { $listener.Stop(); $listener.Close() } catch { }
    try { [void]$collector.EndInvoke($collectorHandle) } catch { }
    $collector.Dispose(); $runspace.Close()
}
