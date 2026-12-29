Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "widget\widget-common.ps1")
. (Join-Path $root "widget\lifecycle-common.ps1")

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

    Start-WidgetTest "normalizes CC Switch lifecycle process names"
    $defaultLifecycle = Get-DefaultLifecycleSettings
    Assert-WidgetEqual $defaultLifecycle.AutoFollow $true "auto-follow default"
    Assert-WidgetEqual $defaultLifecycle.ProcessName "cc-switch" "default process"
    Assert-WidgetEqual `
        (Normalize-LifecycleProcessName -ProcessName "CC-Switch.EXE") `
        "cc-switch" `
        "executable normalization"
    Assert-WidgetTrue `
        (Test-LifecycleProcessName -ActualName "cc-switch" -ExpectedName "cc-switch.exe") `
        "exact process-name match"
    Complete-WidgetTest

    Start-WidgetTest "derives supervisor transitions from process state"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $false -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 0 -WidgetTaskRunning $false) `
        "idle" `
        "disabled transition"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 0 -WidgetTaskRunning $false) `
        "start-widget" `
        "target start transition"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 0 -WidgetTaskRunning $true) `
        "none" `
        "task start in progress"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 1 -WidgetTaskRunning $true) `
        "none" `
        "single widget steady state"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 2 -WidgetTaskRunning $true) `
        "collapse-widgets" `
        "duplicate widget transition"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $false -WidgetProcessCount 1 -WidgetTaskRunning $true) `
        "stop-widget" `
        "target close transition"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $false -WidgetProcessCount 0 -WidgetTaskRunning $false) `
        "none" `
        "target closed steady state"
    Complete-WidgetTest

    Start-WidgetTest "enforces a single supervisor mutex"
    $mutexName = "Local\CCSwitchWidgetLifecycleTest-" + [guid]::NewGuid().ToString("N")
    $firstCreated = $false
    $secondCreated = $false
    $firstMutex = New-Object System.Threading.Mutex(
        $false,
        $mutexName,
        [ref]$firstCreated
    )
    $secondMutex = New-Object System.Threading.Mutex(
        $false,
        $mutexName,
        [ref]$secondCreated
    )
    try {
        Assert-WidgetTrue $firstCreated "first mutex owns lifecycle"
        Assert-WidgetTrue (-not $secondCreated) "second mutex is rejected"
    } finally {
        $firstMutex.Dispose()
        $secondMutex.Dispose()
    }
    Complete-WidgetTest

    Start-WidgetTest "parses authoritative API totals"
    $payload = [ordered]@{
        totals = [ordered]@{
            total_tokens = 123456789
            cache_hit_rate = 0.961
            cost_cny = 23.48
        }
        conversion = [ordered]@{
            usd_to_cny = 6.691605
            rate_source = "cc-switch"
            rate_state = "auto"
            rate_provider = "open.er-api.com"
        }
        generated_at = "2026-12-27T12:00:00Z"
    }
    $usage = ConvertFrom-WidgetUsageJson -Json ($payload | ConvertTo-Json -Depth 4)
    Assert-WidgetEqual $usage.TotalTokens 123456789 "total_tokens parsed"
    Assert-WidgetEqual $usage.CacheHitRate 0.961 "cache_hit_rate parsed"
    Assert-WidgetEqual $usage.CostCny 23.48 "cost_cny parsed"
    Assert-WidgetEqual $usage.RateCny 6.691605 "usd_to_cny parsed"
    Assert-WidgetEqual $usage.RateSource "cc-switch" "rate_source parsed"
    Assert-WidgetEqual $usage.RateState "auto" "rate_state parsed"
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
    $rateToolTip = Get-WidgetRateToolTip -Usage $usage
    Assert-WidgetTrue ($rateToolTip.Contains("CC Switch 自动汇率")) "rate source tooltip"
    Assert-WidgetTrue ($rateToolTip.Contains("6.691605")) "rate value tooltip"
    Assert-WidgetTrue ($rateToolTip.Contains("open.er-api.com")) "rate provider tooltip"
    Complete-WidgetTest

    Start-WidgetTest "uses the compact 192 by 52 target geometry"
    Assert-WidgetEqual $script:WidgetDefaultWidth 192 "compact width"
    Assert-WidgetEqual $script:WidgetDefaultHeight 52 "compact height"
    Complete-WidgetTest

    Start-WidgetTest "fits tiny typography at supported DPI scales"
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    $culture = [System.Globalization.CultureInfo]::GetCultureInfo("zh-CN")
    $flow = [System.Windows.FlowDirection]::LeftToRight
    $typeface = [System.Windows.Media.Typeface]::new(
        [System.Windows.Media.FontFamily]::new("Segoe UI, Microsoft YaHei UI"),
        [System.Windows.FontStyles]::Normal,
        [System.Windows.FontWeights]::SemiBold,
        [System.Windows.FontStretches]::Normal
    )
    $brush = [System.Windows.Media.Brushes]::White
    foreach ($scale in @(1.0, 1.25, 1.5, 2.0)) {
        $token = [System.Windows.Media.FormattedText]::new(
            "Token 123.45 亿",
            $culture,
            $flow,
            $typeface,
            13.0,
            $brush,
            $scale
        )
        $cache = [System.Windows.Media.FormattedText]::new(
            "缓存 100%",
            $culture,
            $flow,
            $typeface,
            11.0,
            $brush,
            $scale
        )
        $cost = [System.Windows.Media.FormattedText]::new(
            "≈ ¥123456.78 · 正在启动本地看板",
            $culture,
            $flow,
            $typeface,
            10.5,
            $brush,
            $scale
        )
        Assert-WidgetTrue `
            (($token.WidthIncludingTrailingWhitespace + $cache.WidthIncludingTrailingWhitespace + 11) -le 168) `
            "primary row fits at scale $scale"
        Assert-WidgetTrue ($cost.WidthIncludingTrailingWhitespace -le 163) "cost row fits at scale $scale"
    }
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
    $left = Get-WidgetDockPosition -Edge left -WorkingArea $area -WindowWidth 192 -WindowHeight 52 -RevealPixels 20 -Hidden $true
    $right = Get-WidgetDockPosition -Edge right -WorkingArea $area -WindowWidth 192 -WindowHeight 52 -RevealPixels 20 -Hidden $true
    $top = Get-WidgetDockPosition -Edge top -WorkingArea $area -WindowWidth 192 -WindowHeight 52 -RevealPixels 20 -Hidden $true
    $bottom = Get-WidgetDockPosition -Edge bottom -WorkingArea $area -WindowWidth 192 -WindowHeight 52 -RevealPixels 20 -Hidden $true
    Assert-WidgetEqual $left.Left -72 "left hidden x"
    Assert-WidgetEqual $left.Top 50 "left hidden y"
    Assert-WidgetEqual $right.Left 1280 "right hidden x"
    Assert-WidgetEqual $right.Top 50 "right hidden y"
    Assert-WidgetEqual $top.Left 100 "top hidden x"
    Assert-WidgetEqual $top.Top 18 "top hidden y"
    Assert-WidgetEqual $bottom.Left 100 "bottom hidden x"
    Assert-WidgetEqual $bottom.Top 830 "bottom hidden y"
    Complete-WidgetTest

    Start-WidgetTest "keeps a reveal target on all four hidden edges"
    $hiddenRect = New-WidgetRect -Left -72 -Top 50 -Width 192 -Height 52
    $leftHit = Get-WidgetRevealHitArea -Edge left -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $leftHit.Left 100 "left reveal x"
    Assert-WidgetEqual $leftHit.Width 20 "left reveal width"

    $hiddenRect = New-WidgetRect -Left 1280 -Top 50 -Width 192 -Height 52
    $rightHit = Get-WidgetRevealHitArea -Edge right -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $rightHit.Left 1280 "right reveal x"
    Assert-WidgetEqual $rightHit.Width 20 "right reveal width"

    $hiddenRect = New-WidgetRect -Left 500 -Top 18 -Width 192 -Height 52
    $topHit = Get-WidgetRevealHitArea -Edge top -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $topHit.Top 50 "top reveal y"
    Assert-WidgetEqual $topHit.Height 20 "top reveal height"

    $hiddenRect = New-WidgetRect -Left 500 -Top 830 -Width 192 -Height 52
    $bottomHit = Get-WidgetRevealHitArea -Edge bottom -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $bottomHit.Top 830 "bottom reveal y"
    Assert-WidgetEqual $bottomHit.Height 20 "bottom reveal height"
    Complete-WidgetTest

    Start-WidgetTest "detects nearest edge and ignores distant drags"
    $nearLeft = New-WidgetRect -Left 112 -Top 300 -Width 192 -Height 52
    $nearTop = New-WidgetRect -Left 500 -Top 62 -Width 192 -Height 52
    $floating = New-WidgetRect -Left 500 -Top 360 -Width 192 -Height 52
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearLeft -WorkingArea $area -Threshold 42) "left" "near left"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearTop -WorkingArea $area -Threshold 42) "top" "near top"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Threshold 42) "none" "floating"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Force) "top" "forced pinned edge"
    Complete-WidgetTest

    Start-WidgetTest "snaps release points on all four working-area edges"
    $centerRect = New-WidgetRect -Left 500 -Top 360 -Width 192 -Height 52
    $edgePoints = [ordered]@{
        left = [pscustomobject]@{ X = 104; Y = 400 }
        right = [pscustomobject]@{ X = 1296; Y = 400 }
        top = [pscustomobject]@{ X = 700; Y = 54 }
        bottom = [pscustomobject]@{ X = 700; Y = 846 }
    }
    foreach ($edgeName in @("left", "right", "top", "bottom")) {
        $resolved = Resolve-WidgetDockEdge `
            -Rect $centerRect `
            -WorkingArea $area `
            -ReleasePoint $edgePoints[$edgeName] `
            -Dpi 96
        Assert-WidgetEqual $resolved $edgeName "$edgeName release point"
    }
    Complete-WidgetTest

    Start-WidgetTest "keeps release points outside the edge threshold floating"
    $outsidePoints = [ordered]@{
        left = [pscustomobject]@{ X = 141; Y = 400 }
        right = [pscustomobject]@{ X = 1259; Y = 400 }
        top = [pscustomobject]@{ X = 700; Y = 91 }
        bottom = [pscustomobject]@{ X = 700; Y = 809 }
    }
    foreach ($edgeName in @("left", "right", "top", "bottom")) {
        $resolved = Resolve-WidgetDockEdge `
            -Rect $centerRect `
            -WorkingArea $area `
            -ReleasePoint $outsidePoints[$edgeName] `
            -Dpi 96
        Assert-WidgetEqual $resolved "none" "$edgeName outside threshold"
    }
    Complete-WidgetTest

    Start-WidgetTest "scales dock threshold for physical DPI"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 96) 40 "96 DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 120) 50 "125 percent DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 144) 60 "150 percent DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 192) 80 "200 percent DPI threshold"
    $scaledBottom = Resolve-WidgetDockEdge `
        -Rect $centerRect `
        -WorkingArea $area `
        -ReleasePoint ([pscustomobject]@{ X = 700; Y = 900 }) `
        -Dpi 192
    Assert-WidgetEqual $scaledBottom "bottom" "scaled threshold covers taskbar overshoot"
    Complete-WidgetTest

    Start-WidgetTest "uses rectangle edge when release point is central"
    $rectAtLeft = New-WidgetRect -Left 112 -Top 360 -Width 192 -Height 52
    $rectFallback = Resolve-WidgetDockEdge `
        -Rect $rectAtLeft `
        -WorkingArea $area `
        -ReleasePoint ([pscustomobject]@{ X = 700; Y = 400 }) `
        -Dpi 96
    Assert-WidgetEqual $rectFallback "left" "rectangle fallback"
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

    Start-WidgetTest "persists lifecycle auto-follow settings"
    $lifecyclePath = Join-Path $script:TempDirectory "lifecycle.json"
    $lifecycleSettings = [pscustomobject][ordered]@{
        Version = 1
        AutoFollow = $false
        ProcessName = "CC-Switch-Test.EXE"
    }
    Write-LifecycleSettings -Path $lifecyclePath -Settings $lifecycleSettings
    $loadedLifecycle = Read-LifecycleSettings -Path $lifecyclePath
    Assert-WidgetEqual $loadedLifecycle.AutoFollow $false "auto-follow persists"
    Assert-WidgetEqual $loadedLifecycle.ProcessName "cc-switch-test" "process name persists"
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
    Start-WidgetTest "selects the screen under the release point"
    $leftScreen = Select-WidgetScreenForPoint `
        -Screens $screens `
        -Point ([pscustomobject]@{ X = 1919; Y = 500 })
    $rightScreen = Select-WidgetScreenForPoint `
        -Screens $screens `
        -Point ([pscustomobject]@{ X = 1920; Y = 500 })
    Assert-WidgetEqual $leftScreen.DeviceName "\\.\DISPLAY1" "left side of seam"
    Assert-WidgetEqual $rightScreen.DeviceName "\\.\DISPLAY2" "right side of seam"
    $crossScreenEdge = Resolve-WidgetDockEdge `
        -Rect $centerRect `
        -WorkingArea $secondaryScreen.WorkingArea `
        -ReleasePoint ([pscustomobject]@{ X = 1930; Y = 500 }) `
        -Dpi 120
    Assert-WidgetEqual $crossScreenEdge "left" "cross-screen left seam dock"
    Complete-WidgetTest

    $offScreenSettings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $false
        Edge = "none"
        Left = 9000
        Top = 5000
        ScreenDeviceName = "\\.\MISSING"
        ScreenBounds = "9000,5000,1,1"
    }
    $placement = Resolve-WidgetPlacement -Settings $offScreenSettings -Screens $screens -WindowWidth 192 -WindowHeight 52
    Assert-WidgetEqual $placement.Settings.ScreenDeviceName "\\.\DISPLAY1" "fallback to primary"
    Assert-WidgetTrue ($placement.Left -ge 0 -and ($placement.Left + 192) -le 1920) "x remains accessible"
    Assert-WidgetTrue ($placement.Top -ge 0 -and ($placement.Top + 52) -le 1152) "y remains accessible"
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
        -WindowWidth 192 `
        -WindowHeight 52 `
        -Hidden $true
    Assert-WidgetEqual $secondaryPlacement.Settings.ScreenDeviceName "\\.\DISPLAY2" "secondary screen selected"
    Assert-WidgetEqual $secondaryPlacement.Left 1748 "secondary left hidden x"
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
