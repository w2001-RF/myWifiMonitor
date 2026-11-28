# -----------------------------------------------------------------------------
# Unit tests for the pure/deterministic functions in WifiMonitor.ps1.
# Assumes the script was dot-sourced with -SelfTest (the runner does this), so
# every function and $global:WM_LabelMap / $OuiVendors are already in scope.
# -----------------------------------------------------------------------------

Describe 'Get-Linear (metric -> 0..100 score)' {
    It 'higher-is-better: at/above good = 100' { Assert-Equal 100 (Get-Linear -50 -55 -85) }
    It 'higher-is-better: at/below bad = 0'    { Assert-Equal 0   (Get-Linear -90 -55 -85) }
    It 'higher-is-better: midpoint ~ 50'       { Assert-Near 50  (Get-Linear -70 -55 -85) 0.6 }
    It 'lower-is-better: at/below good = 100'   { Assert-Equal 100 (Get-Linear 5 5 100) }
    It 'lower-is-better: at/above bad = 0'      { Assert-Equal 0   (Get-Linear 100 5 100) }
    It 'lower-is-better: midpoint ~ 50'         { Assert-Near 50  (Get-Linear 52.5 5 100) 0.6 }
}

Describe 'Get-HealthScore' {
    It 'disconnected sample scores 0' {
        $s = @{ connected = $false }
        Assert-Equal 0 (Get-HealthScore $s).score
    }
    It 'strong, clean connection scores high' {
        $s = @{ connected = $true; rssi = -45; rx = 400; gwLatency = 2; netLatency = 15; tcpLatency = $null
                icmpBlocked = $false; gwLoss = 0; netLoss = 0; gwJitter = 1; netJitter = 1; dnsMs = 15; dnsOk = $true }
        $r = Get-HealthScore $s
        Assert-InRange $r.score 90 100 'Excellent link should score 90-100'
        Assert-NotNull $r.parts.signal
    }
    It 'poor connection scores low' {
        $s = @{ connected = $true; rssi = -88; rx = 6; gwLatency = 180; netLatency = 400; tcpLatency = $null
                icmpBlocked = $false; gwLoss = 40; netLoss = 40; gwJitter = 120; netJitter = 120; dnsMs = 900; dnsOk = $true }
        $r = Get-HealthScore $s
        Assert-InRange $r.score 0 25 'Bad link should score low'
    }
    It 'score never leaves 0..100' {
        $s = @{ connected = $true; rssi = -10; rx = 9999; gwLatency = 0; netLatency = 0; tcpLatency = $null
                icmpBlocked = $false; gwLoss = 0; netLoss = 0; gwJitter = 0; netJitter = 0; dnsMs = 1; dnsOk = $true }
        Assert-InRange (Get-HealthScore $s).score 0 100
    }
}

Describe 'IP math (ConvertTo/From-UInt32Ip, masks, Test-PrivateIp)' {
    It '0.0.0.0 -> 0'                 { Assert-Equal ([uint32]0) (ConvertTo-UInt32Ip '0.0.0.0') }
    It '255.255.255.255 -> max'       { Assert-Equal ([uint32]4294967295) (ConvertTo-UInt32Ip '255.255.255.255') }
    It 'round-trips an address'       { Assert-Equal '192.168.1.1' (ConvertFrom-UInt32Ip (ConvertTo-UInt32Ip '192.168.1.1')) }
    It 'Get-MaskValue /24'            { Assert-Equal ([uint32]4294967040) (Get-MaskValue 24) }
    It 'Get-MaskValue /0'             { Assert-Equal ([uint32]0) (Get-MaskValue 0) }
    It 'Get-MaskValue /32'            { Assert-Equal ([uint32]4294967295) (Get-MaskValue 32) }
    It 'Get-MaskPrefix 255.255.255.0' { Assert-Equal 24 (Get-MaskPrefix '255.255.255.0') }
    It 'Get-MaskPrefix 255.255.0.0'   { Assert-Equal 16 (Get-MaskPrefix '255.255.0.0') }
    It 'Get-MaskPrefix garbage -> 24' { Assert-Equal 24 (Get-MaskPrefix 'not-a-mask') }

    It '10.x is private'        { Assert-True  (Test-PrivateIp '10.1.2.3') }
    It '172.16.x is private'   { Assert-True  (Test-PrivateIp '172.16.5.5') }
    It '172.32.x is public'    { Assert-False (Test-PrivateIp '172.32.5.5') }
    It '192.168.x is private'  { Assert-True  (Test-PrivateIp '192.168.1.10') }
    It '169.254.x is private'  { Assert-True  (Test-PrivateIp '169.254.1.1') }
    It '127.0.0.1 is private'  { Assert-True  (Test-PrivateIp '127.0.0.1') }
    It '100.64.x (CGNAT) private' { Assert-True (Test-PrivateIp '100.64.0.1') }
    It '100.128.x is public'   { Assert-False (Test-PrivateIp '100.128.0.1') }
    It '8.8.8.8 is public'     { Assert-False (Test-PrivateIp '8.8.8.8') }
    It 'invalid text is not private' { Assert-False (Test-PrivateIp 'hello') }
}

Describe 'MAC helpers' {
    It 'Test-RandomMac: locally-administered bit set -> true' { Assert-True  (Test-RandomMac 'AA:BB:CC:11:22:33') }
    It 'Test-RandomMac: factory OUI -> false'                { Assert-False (Test-RandomMac '64:85:05:11:22:33') }
    It 'Test-RandomMac: short input -> false'                { Assert-False (Test-RandomMac '1') }
    It 'Get-MacVendor: empty -> null'                        { Assert-Null  (Get-MacVendor '') }
    It 'Get-MacVendor: too short -> null'                    { Assert-Null  (Get-MacVendor '00-11') }
    It 'Get-MacVendor: a known built-in prefix resolves' {
        if ($OuiVendors.Count -eq 0) { throw 'no built-in OUI vendors loaded' }
        $key = @($OuiVendors.Keys)[0]           # e.g. '64-85-05'
        $mac = "$key-AA-BB-CC"
        Assert-Equal $OuiVendors[$key] (Get-MacVendor $mac)
    }
}

Describe 'Expand-PortSpec' {
    It 'list + range'      { Assert-Equal '80,443,20,21,22' ((Expand-PortSpec '80,443,20-22') -join ',') }
    It 'de-duplicates'     { Assert-Equal '80' ((Expand-PortSpec '80,80,80') -join ',') }
    It 'reversed range'    { Assert-Equal '20,21,22' ((Expand-PortSpec '22-20') -join ',') }
    It 'drops out-of-range'{ Assert-Equal 0 (Expand-PortSpec '70000,99999').Count }
    It 'honours -Max cap'  { Assert-Equal 10 (Expand-PortSpec '1-1000' 10).Count }
    It 'empty spec -> 0'   { Assert-Equal 0 (Expand-PortSpec '').Count }
}

Describe 'Expand-Escapes (payload escaping for the TCP probe)' {
    It '\n becomes a newline'  { Assert-Equal "a`nb" (Expand-Escapes 'a\nb') }
    It '\r\n round trip'       { Assert-Equal "x`r`ny" (Expand-Escapes 'x\r\ny') }
    It '\x41 -> A'             { Assert-Equal 'A' (Expand-Escapes '\x41') }
    It 'double backslash'      { Assert-Equal '\' (Expand-Escapes '\\') }
    It 'trailing backslash kept'{ Assert-Equal 'abc\' (Expand-Escapes 'abc\') }
    It 'HTTP request literal'  { Assert-Match "`r`n`r`n" (Expand-Escapes 'GET / HTTP/1.0\r\n\r\n') }
}

Describe 'Convert-FromHtmlEntities & Get-Sha256Hex' {
    It 'decodes numeric entity' { Assert-Equal 'ABC' (Convert-FromHtmlEntities 'A&#66;C') }
    It 'passes plain text'      { Assert-Equal 'plain' (Convert-FromHtmlEntities 'plain') }
    It 'sha256(abc) known vector' {
        Assert-Equal 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' (Get-Sha256Hex 'abc')
    }
}

Describe 'netsh field helpers' {
    It 'ConvertTo-Num: percent'   { Assert-Equal 72   (ConvertTo-Num '72%') }
    It 'ConvertTo-Num: dBm'       { Assert-Equal -55  (ConvertTo-Num '-55 dBm') }
    It 'ConvertTo-Num: comma dec' { Assert-Equal 1.5  (ConvertTo-Num '1,5') }
    It 'ConvertTo-Num: no number' { Assert-Null (ConvertTo-Num 'none') }
    It 'ConvertTo-Band: 2.4 GHz'  { Assert-Equal '2.4' (ConvertTo-Band '2.4 GHz' $null) }
    It 'ConvertTo-Band: 5 GHz'    { Assert-Equal '5'   (ConvertTo-Band '5 GHz' $null) }
    It 'ConvertTo-Band: by channel 11' { Assert-Equal '2.4' (ConvertTo-Band $null 11) }
    It 'ConvertTo-Band: by channel 36' { Assert-Equal '5'   (ConvertTo-Band $null 36) }
    It 'Get-FieldByShape: percent -> signal' { Assert-Equal 'signal' (Get-FieldByShape '72%') }
    It 'Get-FieldByShape: 802.11 -> radio'   { Assert-Equal 'radio'  (Get-FieldByShape '802.11ac') }
    It 'Get-FieldName: SSID'       { Assert-Equal 'ssid' (Get-FieldName 'SSID') }
    It 'Get-FieldName: Signal'     { Assert-Equal 'signal' (Get-FieldName 'Signal') }
    It 'Get-FieldName: accented FR label' { Assert-Equal 'auth' (Get-FieldName 'Authentification') }
    It 'Get-FieldName: unknown -> null'   { Assert-Null (Get-FieldName 'Totally Unknown Label') }
}

Describe 'ConvertFrom-ZteXml' {
    It 'parses instances, strips _LuQUID_, decodes entities' {
        $xml = '<Instance><ParaName>_LuQUID_Name</ParaName><ParaValue>Phone&#45;1</ParaValue>' +
               '<ParaName>IP</ParaName><ParaValue>192.168.1.9</ParaValue></Instance>'
        $rows = ConvertFrom-ZteXml $xml
        Assert-Equal 1 $rows.Count
        Assert-Equal 'Phone-1' $rows[0]['Name']
        Assert-Equal '192.168.1.9' $rows[0]['IP']
    }
    It 'empty input -> empty list' { Assert-Equal 0 (ConvertFrom-ZteXml '').Count }
}

Describe 'Import-DotEnv' {
    It 'parses keys, quotes and comments; skips blanks' {
        $tmp = Join-Path $env:TEMP ("wm_env_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
        @'
# a comment
ADMIN_LOGIN=admin
ADMIN_PASSWORD="p@ss w#ord"

ROUTER_URL='http://192.168.1.1/'
NOEQUALSIGN
'@ | Set-Content -Path $tmp -Encoding UTF8
        try {
            $m = Import-DotEnv $tmp
            Assert-Equal 'admin' $m['ADMIN_LOGIN']
            Assert-Equal 'p@ss w#ord' $m['ADMIN_PASSWORD'] 'quotes stripped, inner # kept'
            Assert-Equal 'http://192.168.1.1/' $m['ROUTER_URL']
            Assert-False $m.ContainsKey('NOEQUALSIGN') 'lines without = are ignored'
        } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    }
    It 'missing file -> empty map' {
        Assert-Equal 0 (Import-DotEnv (Join-Path $env:TEMP 'definitely_not_here.env')).Count
    }
}

Describe 'Get-RoutedSubnets (sub-network discovery)' {
    It 'returns a collection without throwing' {
        $rs = Get-RoutedSubnets
        Assert-NotNull $rs.Count
    }
    It 'every entry is a private CIDR with a next hop' {
        foreach ($r in (Get-RoutedSubnets)) {
            Assert-Match '^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$' $r.cidr
            Assert-True (Test-PrivateIp $r.network) "routed net should be private: $($r.network)"
            Assert-NotNull $r.via
        }
    }
}

Describe 'Get-NetworkSummary (history aggregation)' {
    It 'aggregates per-SSID and averages' {
        $rows = @(
            @{ connected = $true; ssid = 'Home'; t = 1; score = 80; rssi = -50; netLatency = 20; tcpLatency = $null; gwLoss = 0; netLoss = 0; dnsMs = 10; rx = 400; bssid = 'aa'; band = '5' },
            @{ connected = $true; ssid = 'Home'; t = 2; score = 90; rssi = -60; netLatency = 40; tcpLatency = $null; gwLoss = 0; netLoss = 0; dnsMs = 30; rx = 200; bssid = 'bb'; band = '5' },
            @{ connected = $false; ssid = $null; t = 3; score = 0 }
        )
        $sum = Get-NetworkSummary $rows
        Assert-Equal 1 $sum.Count 'one SSID'
        $h = $sum[0]
        Assert-Equal 'Home' $h.ssid
        Assert-Equal 2 $h.samples 'disconnected row excluded'
        Assert-Equal 85 $h.avgScore
        Assert-Equal -55 $h.avgRssi
        Assert-Equal 2 $h.accessPoints 'two distinct BSSIDs'
    }
}
