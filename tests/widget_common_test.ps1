Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "widget\widget-common.ps1")

$script:Passed = New-Object System.Collections.Generic.List[string]
$script:Failed = New-Object System.Collections.Generic.List[string]
$script:CurrentTest = ""
$script:TempDirectory = $null

function Start-WidgetTest {
    param([string]$Name)

    $script:CurrentTest = $Name
}

function Complete-WidgetTest {
    if ($script:CurrentTest -and -not ($script:Failed | Where-Object { $_ -like "$script:CurrentTest`: *" })) {
        $script:Passed.Add($script:CurrentTest)
    }
    $script:CurrentTest = ""
}

function Add-WidgetTestFailure {
    param([string]$Message)

    $script:Failed.Add("$script:CurrentTest`: $Message")
}

function Assert-WidgetEqual {
    param(
        $Actual,
        $Expected,
        [string]$Message
    )

    if ($Actual -ne $Expected) {
        Add-WidgetTestFailure "$Message (expected '$Expected', got '$Actual')"
    }
}

function Assert-WidgetTrue {
    param(
        $Condition,
        [string]$Message
    )

    if (-not $Condition) {
        Add-WidgetTestFailure $Message
    }
}

try {
    Start-WidgetTest "formats token, cache, and CNY values"
    Assert-WidgetEqual (Format-WidgetTokenAmount -Value 123456789) "1.23 亿" "hundred-million token format"
    Assert-WidgetEqual (Format-WidgetTokenAmount -Value 987654) "98.8 万" "ten-thousand token format"
    Assert-WidgetEqual (Format-WidgetTokenAmount -Value 999) "999" "small token format"
    Assert-WidgetEqual (Format-WidgetPercent -Value 0.961) "96.1%" "cache percentage"
    Assert-WidgetEqual (Format-WidgetPercent -Value $null) "—" "missing percentage"
    Assert-WidgetEqual (Format-WidgetMoney -Value 23.48) "23.48" "CNY money"
    Complete-WidgetTest

    Start-WidgetTest "parses authoritative API totals"
    $payload = [ordered]@{
        totals = [ordered]@{
            total_tokens = 123456789
            cache_hit_rate = 0.961
            cost_cny = 23.48
        }
        generated_at = "2026-12-27T12:00:00Z"
    }
    $usage = ConvertFrom-WidgetUsageJson -Json ($payload | ConvertTo-Json -Depth 4)
    Assert-WidgetEqual $usage.TotalTokens 123456789 "total_tokens parsed"
    Assert-WidgetEqual $usage.CacheHitRate 0.961 "cache_hit_rate parsed"
    Assert-WidgetEqual $usage.CostCny 23.48 "cost_cny parsed"
    Assert-WidgetEqual $usage.GeneratedAt "2026-12-27T12:00:00Z" "generated_at parsed"
    Complete-WidgetTest

    Start-WidgetTest "rejects invalid JSON payloads"
    $failedInvalidJson = $false
    try {
        ConvertFrom-WidgetUsageJson -Json "{not-json" | Out-Null
    } catch {
        $failedInvalidJson = $true
    }
    Assert-WidgetTrue $failedInvalidJson "invalid JSON should throw"

    $failedMissingTotals = $false
    try {
        ConvertFrom-WidgetUsageJson -Json '{"range":{}}' | Out-Null
    } catch {
        $failedMissingTotals = $true
    }
    Assert-WidgetTrue $failedMissingTotals "missing totals should throw"
    Complete-WidgetTest

    Start-WidgetTest "renders exactly two data rows"
    $rows = Get-WidgetDisplayRows -State "data" -Usage $usage
    Assert-WidgetEqual $rows.Row1 "Token 1.23 亿 · 缓存 96.1%" "primary row"
    Assert-WidgetEqual $rows.Row2 "≈ ¥23.48" "secondary row"
    Complete-WidgetTest

    Start-WidgetTest "keeps loading, offline, and error states to two lines"
    foreach ($state in @("loading", "offline", "error")) {
        $stateRows = Get-WidgetDisplayRows -State $state
        $properties = @($stateRows.PSObject.Properties.Name)
        Assert-WidgetEqual $properties.Count 3 "$state property count"
        Assert-WidgetTrue ($stateRows.Row1.Length -gt 0) "$state row 1 is nonempty"
        Assert-WidgetTrue ($stateRows.Row2.Length -gt 0) "$state row 2 is nonempty"
        Assert-WidgetTrue (-not $stateRows.Row1.Contains("`n")) "$state row 1 is one line"
        Assert-WidgetTrue (-not $stateRows.Row2.Contains("`n")) "$state row 2 is one line"
        Assert-WidgetTrue (-not $stateRows.Row2.Contains(" at ")) "$state row 2 has no stack trace"
    }
    Complete-WidgetTest

    Start-WidgetTest "calculates hidden dock geometry on four edges"
    $area = New-WidgetRect -Left 100 -Top 50 -Width 1200 -Height 800
    $left = Get-WidgetDockPosition -Edge left -WorkingArea $area -WindowWidth 392 -WindowHeight 102 -RevealPixels 20 -Hidden $true
    $right = Get-WidgetDockPosition -Edge right -WorkingArea $area -WindowWidth 392 -WindowHeight 102 -RevealPixels 20 -Hidden $true
    $top = Get-WidgetDockPosition -Edge top -WorkingArea $area -WindowWidth 392 -WindowHeight 102 -RevealPixels 20 -Hidden $true
    $bottom = Get-WidgetDockPosition -Edge bottom -WorkingArea $area -WindowWidth 392 -WindowHeight 102 -RevealPixels 20 -Hidden $true
    Assert-WidgetEqual $left.Left -272 "left hidden x"
    Assert-WidgetEqual $left.Top 50 "left hidden y"
    Assert-WidgetEqual $right.Left 1280 "right hidden x"
    Assert-WidgetEqual $right.Top 50 "right hidden y"
    Assert-WidgetEqual $top.Left 100 "top hidden x"
    Assert-WidgetEqual $top.Top -32 "top hidden y"
    Assert-WidgetEqual $bottom.Left 100 "bottom hidden x"
    Assert-WidgetEqual $bottom.Top 830 "bottom hidden y"
    Complete-WidgetTest

    Start-WidgetTest "detects nearest edge and ignores distant drags"
    $nearLeft = New-WidgetRect -Left 112 -Top 300 -Width 392 -Height 102
    $nearTop = New-WidgetRect -Left 500 -Top 62 -Width 392 -Height 102
    $floating = New-WidgetRect -Left 500 -Top 360 -Width 392 -Height 102
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearLeft -WorkingArea $area -Threshold 42) "left" "near left"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearTop -WorkingArea $area -Threshold 42) "top" "near top"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Threshold 42) "none" "floating"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Force) "top" "forced pinned edge"
    Complete-WidgetTest

    Start-WidgetTest "persists settings atomically"
    $script:TempDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("ccs-widget-test-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $script:TempDirectory | Out-Null
    $settingsPath = Join-Path $script:TempDirectory "settings.json"
    $settings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $true
        Edge = "left"
        Left = 12
        Top = 240
        ScreenDeviceName = "\\.\DISPLAY2"
        ScreenBounds = "1920,0,2560,1440"
    }
    Write-WidgetSettings -Path $settingsPath -Settings $settings
    $loaded = Read-WidgetSettings -Path $settingsPath
    Assert-WidgetTrue $loaded.Pinned "pinned persists"
    Assert-WidgetEqual $loaded.Edge "left" "edge persists"
    Assert-WidgetEqual $loaded.Left 12 "left persists"
    Assert-WidgetEqual $loaded.Top 240 "top persists"
    Assert-WidgetEqual $loaded.ScreenDeviceName "\\.\DISPLAY2" "screen identity persists"
    Complete-WidgetTest

    Start-WidgetTest "recovers from corrupt settings"
    Set-Content -LiteralPath $settingsPath -Value "not-json" -Encoding UTF8
    $loadedDefault = Read-WidgetSettings -Path $settingsPath
    Assert-WidgetEqual $loadedDefault.Edge "none" "default edge"
    Assert-WidgetEqual $loadedDefault.Pinned $false "default pin state"
    Complete-WidgetTest

    Start-WidgetTest "clamps inaccessible monitor positions"
    $primaryScreen = New-WidgetScreen `
        -DeviceName "\\.\DISPLAY1" `
        -Primary $true `
        -Left 0 -Top 0 -Width 1920 -Height 1200 `
        -WorkingLeft 0 -WorkingTop 0 -WorkingWidth 1920 -WorkingHeight 1152
    $secondaryScreen = New-WidgetScreen `
        -DeviceName "\\.\DISPLAY2" `
        -Primary $false `
        -Left 1920 -Top 0 -Width 2560 -Height 1440 `
        -WorkingLeft 1920 -WorkingTop 0 -WorkingWidth 2560 -WorkingHeight 1400
    $screens = @($primaryScreen, $secondaryScreen)
    $offScreenSettings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $false
        Edge = "none"
        Left = 9000
        Top = 5000
        ScreenDeviceName = "\\.\MISSING"
        ScreenBounds = "9000,5000,1,1"
    }
    $placement = Resolve-WidgetPlacement -Settings $offScreenSettings -Screens $screens -WindowWidth 392 -WindowHeight 102
    Assert-WidgetEqual $placement.Settings.ScreenDeviceName "\\.\DISPLAY1" "fallback to primary"
    Assert-WidgetTrue ($placement.Left -ge 0 -and ($placement.Left + 392) -le 1920) "x remains accessible"
    Assert-WidgetTrue ($placement.Top -ge 0 -and ($placement.Top + 102) -le 1152) "y remains accessible"
    Complete-WidgetTest

    Start-WidgetTest "resolves saved secondary-screen dock"
    $secondarySettings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $false
        Edge = "left"
        Left = 1920
        Top = 400
        ScreenDeviceName = "\\.\DISPLAY2"
        ScreenBounds = "1920,0,2560,1440"
    }
    $secondaryPlacement = Resolve-WidgetPlacement `
        -Settings $secondarySettings `
        -Screens $screens `
        -WindowWidth 392 `
        -WindowHeight 102 `
        -Hidden $true
    Assert-WidgetEqual $secondaryPlacement.Settings.ScreenDeviceName "\\.\DISPLAY2" "secondary screen selected"
    Assert-WidgetEqual $secondaryPlacement.Left 1548 "secondary left hidden x"
    Assert-WidgetEqual $secondaryPlacement.Top 400 "secondary top preserved"
    Complete-WidgetTest

    Start-WidgetTest "uses Shanghai today boundary"
    $beforeMidnight = [datetime]::SpecifyKind([datetime]"2026-12-27T15:59:59", [DateTimeKind]::Utc)
    $afterMidnight = [datetime]::SpecifyKind([datetime]"2026-12-27T16:00:00", [DateTimeKind]::Utc)
    Assert-WidgetEqual (Get-ShanghaiToday -UtcNow $beforeMidnight) "2026-12-27" "before Shanghai midnight"
    Assert-WidgetEqual (Get-ShanghaiToday -UtcNow $afterMidnight) "2026-12-28" "after Shanghai midnight"
    Complete-WidgetTest
} finally {
    if ($script:TempDirectory -and (Test-Path -LiteralPath $script:TempDirectory)) {
        Get-ChildItem -LiteralPath $script:TempDirectory -File | Remove-Item -Force
        Remove-Item -LiteralPath $script:TempDirectory -Force
    }
}

$result = [ordered]@{
    passed = @($script:Passed)
    failed = @($script:Failed)
}
$result | ConvertTo-Json -Depth 4 -Compress
if ($script:Failed.Count -gt 0) {
    exit 1
}
