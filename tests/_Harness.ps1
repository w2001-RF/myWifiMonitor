# -----------------------------------------------------------------------------
# Tiny zero-dependency test harness (no Pester required, works on PS 5.1 and 7).
# Provides Describe / It and a set of Assert-* helpers, and tallies results in
# $script:WM so the runner can print a summary and set an exit code.
# -----------------------------------------------------------------------------
$script:WM = [ordered]@{ Pass = 0; Fail = 0; Skip = 0; Fails = (New-Object System.Collections.Generic.List[string]); Suite = '' }

function Reset-Results { $script:WM.Pass = 0; $script:WM.Fail = 0; $script:WM.Skip = 0; $script:WM.Fails.Clear() }

function Describe([string]$Name, [scriptblock]$Body) {
    Write-Host ''
    Write-Host "== $Name ==" -ForegroundColor Cyan
    $script:WM.Suite = $Name
    & $Body
}

function It([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:WM.Pass++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } catch {
        $script:WM.Fail++
        $msg = $_.Exception.Message
        $script:WM.Fails.Add(("{0} :: {1}  ->  {2}" -f $script:WM.Suite, $Name, $msg))
        Write-Host "  [FAIL] $Name" -ForegroundColor Red
        Write-Host "         $msg" -ForegroundColor DarkRed
    }
}

function Skip-It([string]$Name, [string]$Why) {
    $script:WM.Skip++
    Write-Host "  [SKIP] $Name ($Why)" -ForegroundColor DarkYellow
}

function Assert-Equal($Expected, $Actual, [string]$Because = '') {
    if ($Expected -ne $Actual) { throw "Expected [$Expected] but got [$Actual]. $Because" }
}
function Assert-NotEqual($NotExpected, $Actual, [string]$Because = '') {
    if ($NotExpected -eq $Actual) { throw "Did not expect [$NotExpected]. $Because" }
}
function Assert-Near([double]$Expected, [double]$Actual, [double]$Tol = 0.5, [string]$Because = '') {
    if ([math]::Abs($Expected - $Actual) -gt $Tol) { throw "Expected ~[$Expected] (+/-$Tol) but got [$Actual]. $Because" }
}
function Assert-True($Condition, [string]$Because = '') {
    if (-not $Condition) { throw "Expected a true condition. $Because" }
}
function Assert-False($Condition, [string]$Because = '') {
    if ($Condition) { throw "Expected a false condition. $Because" }
}
function Assert-Null($Value, [string]$Because = '') {
    if ($null -ne $Value) { throw "Expected null but got [$Value]. $Because" }
}
function Assert-NotNull($Value, [string]$Because = '') {
    if ($null -eq $Value) { throw "Expected a non-null value. $Because" }
}
function Assert-Match([string]$Pattern, $Actual, [string]$Because = '') {
    if ([string]$Actual -notmatch $Pattern) { throw "Expected [$Actual] to match /$Pattern/. $Because" }
}
function Assert-InRange($Value, $Low, $High, [string]$Because = '') {
    if ($Value -lt $Low -or $Value -gt $High) { throw "Expected [$Value] in range $Low..$High. $Because" }
}
function Assert-Throws([scriptblock]$Body, [string]$Because = '') {
    $threw = $false
    try { & $Body } catch { $threw = $true }
    if (-not $threw) { throw "Expected an exception to be thrown. $Because" }
}

function Write-Summary {
    Write-Host ''
    Write-Host '-----------------------------------------------' -ForegroundColor DarkGray
    $total = $script:WM.Pass + $script:WM.Fail
    if ($script:WM.Fail -eq 0) {
        Write-Host ("RESULT: {0}/{1} passed, {2} skipped." -f $script:WM.Pass, $total, $script:WM.Skip) -ForegroundColor Green
    } else {
        Write-Host ("RESULT: {0}/{1} passed, {2} FAILED, {3} skipped." -f $script:WM.Pass, $total, $script:WM.Fail, $script:WM.Skip) -ForegroundColor Red
        Write-Host ''
        Write-Host 'Failures:' -ForegroundColor Red
        foreach ($f in $script:WM.Fails) { Write-Host "  - $f" -ForegroundColor Red }
    }
    return ($script:WM.Fail -eq 0)
}
