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
    Assert-WidgetEqual $defaultLifecycle.ManualHidden $false "manual hidden default"
    Assert-WidgetEqual $defaultLifecycle.FullShutdown $false "full shutdown default"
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
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 0 -WidgetTaskRunning $false -ManualHidden $true) `
        "none" `
        "manual hidden suppresses relaunch"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 1 -WidgetTaskRunning $true -ManualHidden $true) `
        "none" `
        "manual hidden keeps tray process alive"
    Assert-WidgetEqual `
        (Get-LifecycleAction -AutoFollow $true -SupervisorRunning $true -TargetRunning $true -WidgetProcessCount 1 -WidgetTaskRunning $true -FullShutdown $true) `
        "idle" `
        "full shutdown suppresses all lifecycle actions"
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

    Start-WidgetTest "builds hover detail tooltip from optional totals"
    $detailPayload = [ordered]@{
        totals = [ordered]@{
            total_tokens = 123456789
            cache_hit_rate = 0.961
            cost_cny = 23.48
            request_count = 645
            success_rate = 1.0
            input_tokens = 120000
            output_tokens = 3400
            cache_read_tokens = 100000
        }
    }
    $detailUsage = ConvertFrom-WidgetUsageJson -Json ($detailPayload | ConvertTo-Json -Depth 4)
    $detail = Get-WidgetDetailToolTip -Usage $detailUsage
    Assert-WidgetTrue ($detail.Contains("645 次请求")) "detail tooltip request count"
    Assert-WidgetTrue ($detail.Contains("成功率 100%")) "detail tooltip success rate"
    Assert-WidgetTrue ($detail.Contains("输入 12 万")) "detail tooltip input tokens"
    Assert-WidgetTrue ($detail.Contains("输出 3,400")) "detail tooltip output tokens"
    Assert-WidgetTrue ($detail.Contains("缓存读取 10 万")) "detail tooltip cache read"
    Assert-WidgetTrue ($null -eq (Get-WidgetDetailToolTip -Usage $usage)) "minimal payload has no detail tooltip"
    Complete-WidgetTest

    Start-WidgetTest "uses the narrow 168 by 58 target geometry"
    Assert-WidgetEqual $script:WidgetDefaultWidth 168 "compact width"
    Assert-WidgetEqual $script:WidgetDefaultHeight 58 "compact height"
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
            "123.45 亿",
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
            9.5,
            $brush,
            $scale
        )
        $badge = [System.Windows.Media.FormattedText]::new(
            (Get-WidgetModeLabel -Settings ([pscustomobject]@{ Mode = "recent"; RecentMinutes = 59 })),
            $culture,
            $flow,
            $typeface,
            9.5,
            $brush,
            $scale
        )
        $cost = [System.Windows.Media.FormattedText]::new(
            "≈ ¥1234.56",
            $culture,
            $flow,
            $typeface,
            10.0,
            $brush,
            $scale
        )
        # Window 168 - border 2 - horizontal grid margin 15 = 151 content width.
        # Row 0 keeps 5 (pin cue) + 1 + 60 (five overlapped 16px mascots) + 3.
        $tokenAvailable = 151 - 5 - 1 - 60 - 3
        Assert-WidgetTrue ($token.WidthIncludingTrailingWhitespace -le $tokenAvailable) "token row fits at scale $scale"
        # Row 1 keeps left margin 5 on 151; pills add 6 padding + 3 gap each.
        $costAvailable = 146 - ($cache.WidthIncludingTrailingWhitespace + 9) - ($badge.WidthIncludingTrailingWhitespace + 9)
        Assert-WidgetTrue ($cost.WidthIncludingTrailingWhitespace -le $costAvailable) "cost row fits at scale $scale"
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
    $left = Get-WidgetDockPosition -Edge left -WorkingArea $area -WindowWidth 168 -WindowHeight 58 -RevealPixels 20 -Hidden $true
    $right = Get-WidgetDockPosition -Edge right -WorkingArea $area -WindowWidth 168 -WindowHeight 58 -RevealPixels 20 -Hidden $true
    $top = Get-WidgetDockPosition -Edge top -WorkingArea $area -WindowWidth 168 -WindowHeight 58 -RevealPixels 20 -Hidden $true
    $bottom = Get-WidgetDockPosition -Edge bottom -WorkingArea $area -WindowWidth 168 -WindowHeight 58 -RevealPixels 20 -Hidden $true
    Assert-WidgetEqual $left.Left -48 "left hidden x"
    Assert-WidgetEqual $left.Top 50 "left hidden y"
    Assert-WidgetEqual $right.Left 1280 "right hidden x"
    Assert-WidgetEqual $right.Top 50 "right hidden y"
    Assert-WidgetEqual $top.Left 100 "top hidden x"
    Assert-WidgetEqual $top.Top 12 "top hidden y"
    Assert-WidgetEqual $bottom.Left 100 "bottom hidden x"
    Assert-WidgetEqual $bottom.Top 830 "bottom hidden y"
    Complete-WidgetTest

    Start-WidgetTest "keeps a reveal target on all four hidden edges"
    $hiddenRect = New-WidgetRect -Left -48 -Top 50 -Width 168 -Height 58
    $leftHit = Get-WidgetRevealHitArea -Edge left -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $leftHit.Left 100 "left reveal x"
    Assert-WidgetEqual $leftHit.Width 20 "left reveal width"

    $hiddenRect = New-WidgetRect -Left 1280 -Top 50 -Width 168 -Height 58
    $rightHit = Get-WidgetRevealHitArea -Edge right -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $rightHit.Left 1280 "right reveal x"
    Assert-WidgetEqual $rightHit.Width 20 "right reveal width"

    $hiddenRect = New-WidgetRect -Left 500 -Top 12 -Width 168 -Height 58
    $topHit = Get-WidgetRevealHitArea -Edge top -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $topHit.Top 50 "top reveal y"
    Assert-WidgetEqual $topHit.Height 20 "top reveal height"

    $hiddenRect = New-WidgetRect -Left 500 -Top 830 -Width 168 -Height 58
    $bottomHit = Get-WidgetRevealHitArea -Edge bottom -WorkingArea $area -WindowRect $hiddenRect
    Assert-WidgetEqual $bottomHit.Top 830 "bottom reveal y"
    Assert-WidgetEqual $bottomHit.Height 20 "bottom reveal height"
    Complete-WidgetTest

    Start-WidgetTest "detects nearest edge and ignores distant drags"
    $nearLeft = New-WidgetRect -Left 112 -Top 300 -Width 168 -Height 58
    $nearTop = New-WidgetRect -Left 500 -Top 62 -Width 168 -Height 58
    $floating = New-WidgetRect -Left 500 -Top 360 -Width 168 -Height 58
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearLeft -WorkingArea $area -Threshold 42) "left" "near left"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $nearTop -WorkingArea $area -Threshold 42) "top" "near top"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Threshold 42) "none" "floating"
    Assert-WidgetEqual (Get-WidgetNearestEdge -Rect $floating -WorkingArea $area -Force) "top" "forced pinned edge"
    Complete-WidgetTest

    Start-WidgetTest "snaps release points on all four working-area edges"
    $centerRect = New-WidgetRect -Left 500 -Top 360 -Width 168 -Height 58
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
        left = [pscustomobject]@{ X = 110; Y = 400 }
        right = [pscustomobject]@{ X = 1290; Y = 400 }
        top = [pscustomobject]@{ X = 700; Y = 60 }
        bottom = [pscustomobject]@{ X = 700; Y = 840 }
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

    Start-WidgetTest "allows a small gap between the widget and the edge to stay floating"
    $gapRect = New-WidgetRect -Left 110 -Top 300 -Width 168 -Height 58
    $gapRightRect = New-WidgetRect -Left 1122 -Top 300 -Width 168 -Height 58
    Assert-WidgetEqual (Resolve-WidgetDockEdge -Rect $gapRect -WorkingArea $area -Dpi 96) "none" "left gap stays floating"
    Assert-WidgetEqual (Resolve-WidgetDockEdge -Rect $gapRightRect -WorkingArea $area -Dpi 96) "none" "right gap stays floating"
    $touchingRect = New-WidgetRect -Left 104 -Top 300 -Width 168 -Height 58
    Assert-WidgetEqual (Resolve-WidgetDockEdge -Rect $touchingRect -WorkingArea $area -Dpi 96) "left" "near edge still docks"
    Complete-WidgetTest

    Start-WidgetTest "pinned widgets are no longer force-snapped to an edge"
    $pinnedFloatingRect = New-WidgetRect -Left 500 -Top 360 -Width 168 -Height 58
    $pinnedEdge = Resolve-WidgetDockEdge `
        -Rect $pinnedFloatingRect `
        -WorkingArea $area `
        -ReleasePoint ([pscustomobject]@{ X = 700; Y = 400 }) `
        -Dpi 96 `
        -Pinned $true
    Assert-WidgetEqual $pinnedEdge "none" "pinned release in the middle stays floating"
    Complete-WidgetTest

    Start-WidgetTest "scales dock threshold for physical DPI"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 96) 8 "96 DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 120) 10 "125 percent DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 144) 12 "150 percent DPI threshold"
    Assert-WidgetEqual (Get-WidgetDockThresholdPixels -Dpi 192) 16 "200 percent DPI threshold"
    $scaledBottom = Resolve-WidgetDockEdge `
        -Rect $centerRect `
        -WorkingArea $area `
        -ReleasePoint ([pscustomobject]@{ X = 700; Y = 860 }) `
        -Dpi 192
    Assert-WidgetEqual $scaledBottom "bottom" "scaled threshold covers taskbar overshoot"
    Complete-WidgetTest

    Start-WidgetTest "uses rectangle edge when release point is central"
    $rectAtLeft = New-WidgetRect -Left 104 -Top 360 -Width 168 -Height 58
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
        Version = 2
        AutoFollow = $false
        ProcessName = "CC-Switch-Test.EXE"
        ManualHidden = $true
        FullShutdown = $false
    }
    Write-LifecycleSettings -Path $lifecyclePath -Settings $lifecycleSettings
    $loadedLifecycle = Read-LifecycleSettings -Path $lifecyclePath
    Assert-WidgetEqual $loadedLifecycle.AutoFollow $false "auto-follow persists"
    Assert-WidgetEqual $loadedLifecycle.ProcessName "cc-switch-test" "process name persists"
    Assert-WidgetEqual $loadedLifecycle.ManualHidden $true "manual hidden persists"
    Assert-WidgetEqual $loadedLifecycle.FullShutdown $false "full shutdown persists"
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
    $placement = Resolve-WidgetPlacement -Settings $offScreenSettings -Screens $screens -WindowWidth 168 -WindowHeight 58
    Assert-WidgetEqual $placement.Settings.ScreenDeviceName "\\.\DISPLAY1" "fallback to primary"
    Assert-WidgetTrue ($placement.Left -ge 0 -and ($placement.Left + 168) -le 1920) "x remains accessible"
    Assert-WidgetTrue ($placement.Top -ge 0 -and ($placement.Top + 58) -le 1152) "y remains accessible"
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
        -WindowWidth 168 `
        -WindowHeight 58 `
        -Hidden $true
    Assert-WidgetEqual $secondaryPlacement.Settings.ScreenDeviceName "\\.\DISPLAY2" "secondary screen selected"
    Assert-WidgetEqual $secondaryPlacement.Left 1772 "secondary left hidden x"
    Assert-WidgetEqual $secondaryPlacement.Top 400 "secondary top preserved"
    Complete-WidgetTest

    Start-WidgetTest "preserves statistics mode through placement"
    $modeSettings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $true
        Edge = "none"
        Left = 400
        Top = 300
        ScreenDeviceName = "\\.\DISPLAY1"
        Mode = "recent"
        RecentMinutes = 15
        ModelFilter = "ds,grok"
    }
    $modePlacement = Resolve-WidgetPlacement -Settings $modeSettings -Screens $screens -WindowWidth 168 -WindowHeight 58
    Assert-WidgetEqual $modePlacement.Settings.Mode "recent" "mode preserved"
    Assert-WidgetEqual $modePlacement.Settings.RecentMinutes 15 "recent minutes preserved"
    Assert-WidgetEqual $modePlacement.Settings.ModelFilter "ds,grok" "model filter preserved"
    Assert-WidgetEqual $modePlacement.Left 400 "floating left preserved"
    Assert-WidgetEqual $modePlacement.Top 300 "floating top preserved"
    Complete-WidgetTest

    Start-WidgetTest "maps models to the five mascot families"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "claude-opus-5-6") "claude" "claude family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "deepseek-chat") "ds" "deepseek family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "DS-V3") "ds" "ds prefix family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "gpt-5-codex") "gpt" "gpt family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "grok-4") "grok" "grok family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "gemini-3-pro") "gemini" "gemini family"
    Assert-WidgetEqual (Get-WidgetModelFamily -Model "o3-mini") $null "unknown family"
    $families = Get-WidgetRecentFamilies -Models @(
        "claude-opus-5-6"
        "gpt-5"
        "gpt-5-mini"
        "glm-4"
    )
    Assert-WidgetEqual (@($families) -join ",") "claude,gpt" "only known families are recent"
    $objectFamilies = Get-WidgetRecentFamilies -Models @(
        [pscustomobject]@{ model = "deepseek-v3" },
        [pscustomobject]@{ model = "gemini-3-pro" }
    )
    Assert-WidgetEqual (@($objectFamilies) -join ",") "ds,gemini" "object models accepted"
    Assert-WidgetEqual @(Get-WidgetRecentFamilies -Models @()).Count 0 "no models means no recent families"
    $usageJson = '{"totals":{"total_tokens":1000,"cache_hit_rate":0.5,"cost_cny":1.0},"by_model":[{"model":"claude-opus-5-6","request_count":2},{"model":"deepseek-v3","request_count":4},{"model":"gpt-5","request_count":0},{"model":"grok-4","request_count":1},{"model":"gemini-3-pro","request_count":3}]}'
    $parsedUsage = ConvertFrom-WidgetUsageJson -Json $usageJson
    Assert-WidgetTrue (-not $parsedUsage.PSObject.Properties["ActiveFamilies"]) "period totals never derive avatar activity"
    Complete-WidgetTest

    Start-WidgetTest "parses recent activity from request timestamps"
    $activityJson = '{"mode":"activity","window_seconds":60,"families":["ds","gpt"],"models":["DeepSeek-Flash","gpt-6.3-astra"],"generated_at":"2027-01-02T08:00:00Z","freshness":{"latest_request_at":"2027-01-02T07:59:58Z"}}'
    $activity = ConvertFrom-WidgetActivityJson -Json $activityJson
    Assert-WidgetEqual $activity.WindowSeconds 60 "activity window"
    Assert-WidgetEqual (@($activity.Models) -join ",") "DeepSeek-Flash,gpt-6.3-astra" "activity models"
    Assert-WidgetEqual (@($activity.Families) -join ",") "ds,gpt" "activity families follow the model mapping"
    Assert-WidgetEqual $activity.GeneratedAt "2027-01-02T08:00:00Z" "activity generated_at"
    Assert-WidgetEqual $activity.LatestRequestAt "2027-01-02T07:59:58Z" "activity freshness"
    $emptyActivity = ConvertFrom-WidgetActivityJson -Json '{"mode":"activity","window_seconds":60,"families":[],"models":[]}'
    Assert-WidgetEqual @($emptyActivity.Families).Count 0 "empty activity has no families"
    Assert-WidgetEqual (@($emptyActivity.Models) -join ",") "" "empty activity has no models"
    $failedMissingActivityModels = $false
    try {
        ConvertFrom-WidgetActivityJson -Json '{"window_seconds":60}' | Out-Null
    } catch {
        $failedMissingActivityModels = $true
    }
    Assert-WidgetTrue $failedMissingActivityModels "activity payload without models should throw"
    $failedBadActivityWindow = $false
    try {
        ConvertFrom-WidgetActivityJson -Json '{"window_seconds":0,"models":["gpt-5"]}' | Out-Null
    } catch {
        $failedBadActivityWindow = $true
    }
    Assert-WidgetTrue $failedBadActivityWindow "activity payload with a zero window should throw"
    $failedInvalidActivityJson = $false
    try {
        ConvertFrom-WidgetActivityJson -Json "{not-json" | Out-Null
    } catch {
        $failedInvalidActivityJson = $true
    }
    Assert-WidgetTrue $failedInvalidActivityJson "invalid activity JSON should throw"
    Complete-WidgetTest

    Start-WidgetTest "normalizes multi-select model filters"
    Assert-WidgetEqual (ConvertTo-WidgetModelFilterList -Filter "gpt, ds") "ds,gpt" "canonical order"
    Assert-WidgetEqual (ConvertTo-WidgetModelFilterList -Filter "grok,gemini,ds,grok") "ds,grok,gemini" "deduplicated"
    Assert-WidgetEqual (ConvertTo-WidgetModelFilterList -Filter "all") "" "all clears filter"
    Assert-WidgetEqual (ConvertTo-WidgetModelFilterList -Filter "unknown,claude") "claude" "unknown families ignored"
    Assert-WidgetEqual (ConvertTo-WidgetModelFilterList -Filter @("claude", "gemini")) "claude,gemini" "array accepted"
    Assert-WidgetEqual (@(Get-WidgetModelFilterFamilies -Filter "ds,claude") -join "|") "ds|claude" "families list"
    Assert-WidgetEqual @(Get-WidgetModelFilterFamilies -Filter "") .Count 0 "empty filter means all"
    Assert-WidgetEqual (Get-WidgetModelFilterLabel -Filter "ds,claude,grok") "DeepSeek + Claude + Grok" "filter label"
    Assert-WidgetEqual (Get-WidgetModelFilterLabel -Filter "") "" "no filter label"
    $savedFilter = Normalize-WidgetSettings -Settings ([pscustomobject]@{ ModelFilter = "Gemini, grok" })
    Assert-WidgetEqual $savedFilter.ModelFilter "grok,gemini" "filter normalized in settings"
    $badFilter = Normalize-WidgetSettings -Settings ([pscustomobject]@{ ModelFilter = "llama" })
    Assert-WidgetEqual $badFilter.ModelFilter "" "invalid filter clears"
    Complete-WidgetTest

    Start-WidgetTest "formats statistics mode labels"
    $todaySettings = [pscustomobject]@{ Mode = "today"; RecentMinutes = 5 }
    Assert-WidgetEqual (Get-WidgetModeLabel -Settings $todaySettings) "今日" "today badge"
    Assert-WidgetEqual (Get-WidgetPeriodName -Settings $todaySettings) "今日" "today period"
    $recentFive = [pscustomobject]@{ Mode = "recent"; RecentMinutes = 5 }
    Assert-WidgetEqual (Get-WidgetModeLabel -Settings $recentFive) "近5分" "five minute badge"
    Assert-WidgetEqual (Get-WidgetPeriodName -Settings $recentFive) "最近 5 分钟" "five minute period"
    Assert-WidgetEqual (Get-WidgetModeLabel -Settings ([pscustomobject]@{ Mode = "recent"; RecentMinutes = 60 })) "近1时" "one hour badge"
    Assert-WidgetEqual (Get-WidgetPeriodName -Settings ([pscustomobject]@{ Mode = "recent"; RecentMinutes = 15 })) "最近 15 分钟" "fifteen minute period"
    Complete-WidgetTest

    Start-WidgetTest "normalizes recent minutes and persists mode"
    $normalizedDefault = Normalize-WidgetSettings -Settings ([pscustomobject]@{ Mode = "bogus"; RecentMinutes = 0 })
    Assert-WidgetEqual $normalizedDefault.Mode "today" "invalid mode falls back to today"
    Assert-WidgetEqual $normalizedDefault.RecentMinutes 1 "minutes clamp to minimum"
    $normalizedLarge = Normalize-WidgetSettings -Settings ([pscustomobject]@{ Mode = "recent"; RecentMinutes = 99999 })
    Assert-WidgetEqual $normalizedLarge.Mode "recent" "recent mode accepted"
    Assert-WidgetEqual $normalizedLarge.RecentMinutes 1440 "minutes clamp to maximum"
    $modePath = Join-Path $script:TempDirectory "mode-settings.json"
    Write-WidgetSettings -Path $modePath -Settings ([pscustomobject]@{ Mode = "recent"; RecentMinutes = 15 })
    $loadedMode = Read-WidgetSettings -Path $modePath
    Assert-WidgetEqual $loadedMode.Mode "recent" "mode persists"
    Assert-WidgetEqual $loadedMode.RecentMinutes 15 "recent minutes persist"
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
