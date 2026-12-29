[CmdletBinding()]
param(
    [switch]$TaskHost
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$script:WidgetRoot = $PSScriptRoot
. (Join-Path $script:WidgetRoot "widget-common.ps1")

$script:AppName = "CCSwitchUsageWidget"
$script:ApiBaseUrl = "http://127.0.0.1:8787"
$script:DashboardUrl = "$script:ApiBaseUrl/"
$script:StateRoot = Join-Path $env:LOCALAPPDATA $script:AppName
$script:LogRoot = Join-Path $script:StateRoot "logs"
$script:SettingsPath = Join-Path $script:StateRoot "settings.json"
$script:RuntimePath = Join-Path $script:StateRoot "runtime.json"
$script:WidgetLogPath = Join-Path $script:LogRoot "widget.log"
$script:DashboardStartOutLog = Join-Path $script:LogRoot "dashboard-start.out.log"
$script:DashboardStartErrLog = Join-Path $script:LogRoot "dashboard-start.err.log"
$script:ManifestPath = Join-Path $script:WidgetRoot "manifest.json"

$script:Window = $null
$script:Application = $null
$script:NotifyIcon = $null
$script:TrayIcon = $null
$script:TrayBitmap = $null
$script:RefreshTimer = $null
$script:RetryTimer = $null
$script:InteractionTimer = $null
$script:HttpClient = $null
$script:Settings = $null
$script:LastUsage = $null
$script:LastRow1 = "Token 获取中 · 缓存 —"
$script:LastRow2 = "≈ ¥— · 正在连接本地看板"
$script:LastSuccessAt = $null
$script:LastConnectionState = "loading"
$script:GlassMode = "translucent-fallback"
$script:PointerPressed = $false
$script:Dragging = $false
$script:PressCursor = $null
$script:PressRect = $null
$script:LastClickAt = $null
$script:LastClickPoint = $null
$script:IsHidden = $false
$script:HideDeadline = $null
$script:Refreshing = $false
$script:LastLauncherAttemptAt = $null
$script:Exiting = $false
$script:DisplaySettingsHandler = $null
$script:PinMenuItem = $null
$script:Mutex = $null

function Initialize-WidgetDirectories {
    foreach ($path in @($script:StateRoot, $script:LogRoot)) {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
    }
}

function Rotate-WidgetLog {
    param(
        [string]$Path,
        [long]$MaximumBytes = 2097152
    )

    if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt $MaximumBytes) {
        $backup = "$Path.1"
        if (Test-Path -LiteralPath $backup) {
            Remove-Item -LiteralPath $backup -Force
        }
        Move-Item -LiteralPath $Path -Destination $backup
    }
}

function Write-WidgetLog {
    param(
        [string]$Level,
        [string]$Message
    )

    try {
        Initialize-WidgetDirectories
        Rotate-WidgetLog -Path $script:WidgetLogPath
        $timestamp = (Get-Date).ToUniversalTime().ToString("o")
        $line = "$timestamp level=$Level $Message"
        Add-Content -LiteralPath $script:WidgetLogPath -Value $line -Encoding UTF8
    } catch {
        # Logging must never take the widget down.
    }
}

function Write-WidgetRuntime {
    param([string]$State)

    try {
        Initialize-WidgetDirectories
        $windowHandle = [IntPtr]::Zero
        $rect = $null
        $topmost = $false
        if ($null -ne $script:Window) {
            $windowHandle = Get-WidgetWindowHandle
            $rect = Get-WidgetWindowRect
            if ($windowHandle -ne [IntPtr]::Zero) {
                $topmost = (
                    ([CcsWidgetNative.Native]::GetWindowLong($windowHandle, -20) -band 0x00000008) -ne 0
                )
            }
        }
        $payload = [ordered]@{
            app = "CCSwitchUsageWidget"
            state = $State
            pid = $PID
            taskHost = [bool]$TaskHost
            updatedAt = (Get-Date).ToUniversalTime().ToString("o")
            windowHandle = if ($windowHandle -ne [IntPtr]::Zero) { $windowHandle.ToInt64() } else { $null }
            topmost = [bool]$topmost
            dpi = if ($null -ne $script:Window) { Get-WidgetWindowDpi } else { $null }
            glassMode = [string]$script:GlassMode
            hidden = [bool]$script:IsHidden
            row1 = [string]$script:LastRow1
            row2 = [string]$script:LastRow2
            connectionState = [string]$script:LastConnectionState
            settings = $script:Settings
            lastSuccessAt = $script:LastSuccessAt
            totals = if ($script:LastUsage) {
                [ordered]@{
                    totalTokens = $script:LastUsage.TotalTokens
                    cacheHitRate = $script:LastUsage.CacheHitRate
                    costCny = $script:LastUsage.CostCny
                    generatedAt = $script:LastUsage.GeneratedAt
                    usdToCny = $script:LastUsage.RateCny
                    rateSource = $script:LastUsage.RateSource
                    rateState = $script:LastUsage.RateState
                }
            } else {
                $null
            }
            window = if ($rect) {
                [ordered]@{
                    left = [int][math]::Round($rect.Left)
                    top = [int][math]::Round($rect.Top)
                    width = [int][math]::Round($rect.Width)
                    height = [int][math]::Round($rect.Height)
                }
            } else {
                $null
            }
        }
        $temporaryPath = "$script:RuntimePath.tmp"
        $payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
        Move-Item -LiteralPath $temporaryPath -Destination $script:RuntimePath -Force
    } catch {
        Write-WidgetLog -Level "warn" -Message "runtime_write_failed error=$($_.Exception.Message)"
    }
}

function Save-WidgetSettings {
    try {
        Write-WidgetSettings -Path $script:SettingsPath -Settings $script:Settings
    } catch {
        Write-WidgetLog -Level "warn" -Message "settings_save_failed error=$($_.Exception.Message)"
    }
}

function Get-WidgetScreens {
    return @(
        [System.Windows.Forms.Screen]::AllScreens | ForEach-Object {
            New-WidgetScreen `
                -DeviceName $_.DeviceName `
                -Primary $_.Primary `
                -Left $_.Bounds.Left `
                -Top $_.Bounds.Top `
                -Width $_.Bounds.Width `
                -Height $_.Bounds.Height `
                -WorkingLeft $_.WorkingArea.Left `
                -WorkingTop $_.WorkingArea.Top `
                -WorkingWidth $_.WorkingArea.Width `
                -WorkingHeight $_.WorkingArea.Height
        }
    )
}

function Get-WidgetWindowHandle {
    if ($null -eq $script:Window) {
        return [IntPtr]::Zero
    }
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:Window)
    return $helper.Handle
}

function Get-WidgetWindowRect {
    if ($null -eq $script:Window) {
        return $null
    }
    $handle = Get-WidgetWindowHandle
    if ($handle -eq [IntPtr]::Zero -or -not [CcsWidgetNative.Native]::IsWindow($handle)) {
        return $null
    }
    $nativeRect = New-Object CcsWidgetNative.Native+RECT
    if (-not [CcsWidgetNative.Native]::GetWindowRect($handle, [ref]$nativeRect)) {
        return $null
    }
    return New-WidgetRect `
        -Left $nativeRect.Left `
        -Top $nativeRect.Top `
        -Width ($nativeRect.Right - $nativeRect.Left) `
        -Height ($nativeRect.Bottom - $nativeRect.Top)
}

function Move-WidgetWindow {
    param(
        [double]$Left,
        [double]$Top,
        [switch]$NoSize
    )

    if ($null -eq $script:Window) {
        return
    }
    $handle = Get-WidgetWindowHandle
    if ($handle -eq [IntPtr]::Zero) {
        return
    }
    $flags = 0x0004 -bor 0x0010 -bor 0x0040
    if ($NoSize) {
        $flags = $flags -bor 0x0001
    }
    [CcsWidgetNative.Native]::SetWindowPos(
        $handle,
        [IntPtr](-1),
        [int][math]::Round($Left),
        [int][math]::Round($Top),
        0,
        0,
        $flags
    ) | Out-Null
}

function Get-CursorPoint {
    $point = New-Object CcsWidgetNative.Native+POINT
    [CcsWidgetNative.Native]::GetCursorPos([ref]$point) | Out-Null
    return [pscustomobject][ordered]@{
        X = [double]$point.X
        Y = [double]$point.Y
    }
}

function Get-WidgetWindowDpi {
    $handle = Get-WidgetWindowHandle
    if ($handle -eq [IntPtr]::Zero) {
        return 96.0
    }
    $dpi = [CcsWidgetNative.Native]::GetDpiForWindow($handle)
    if ($dpi -le 0) {
        return 96.0
    }
    return [double]$dpi
}

function Enable-WidgetGlass {
    $handle = Get-WidgetWindowHandle
    if ($handle -eq [IntPtr]::Zero) {
        $script:GlassMode = "translucent-fallback"
        return
    }

    $accentApplied = $false
    $accentState = 4
    foreach ($state in @(4, 3)) {
        $accent = New-Object CcsWidgetNative.Native+ACCENT_POLICY
        $accent.AccentState = $state
        $accent.AccentFlags = 2
        $accent.GradientColor = [Convert]::ToInt32("CC172823", 16)
        $accent.AnimationId = 0
        $size = [System.Runtime.InteropServices.Marshal]::SizeOf($accent)
        $pointer = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($size)
        try {
            [System.Runtime.InteropServices.Marshal]::StructureToPtr($accent, $pointer, $false)
            $data = New-Object CcsWidgetNative.Native+WINDOWCOMPOSITIONATTRIBDATA
            $data.Attrib = 19
            $data.pvData = $pointer
            $data.cbData = $size
            $accentApplied = [bool][CcsWidgetNative.Native]::SetWindowCompositionAttribute(
                $handle,
                [ref]$data
            )
        } finally {
            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pointer)
        }
        if ($accentApplied) {
            $accentState = $state
            break
        }
    }

    $darkMode = 1
    try {
        [CcsWidgetNative.Native]::DwmSetWindowAttribute(
            $handle,
            20,
            [ref]$darkMode,
            4
        ) | Out-Null
    } catch {
    }
    $cornerPreference = 2
    try {
        [CcsWidgetNative.Native]::DwmSetWindowAttribute(
            $handle,
            33,
            [ref]$cornerPreference,
            4
        ) | Out-Null
        $systemBackdrop = 3
        [CcsWidgetNative.Native]::DwmSetWindowAttribute(
            $handle,
            38,
            [ref]$systemBackdrop,
            4
        ) | Out-Null
    } catch {
    }

    if ($accentApplied -and $accentState -eq 4) {
        $script:GlassMode = "acrylic"
    } elseif ($accentApplied -and $accentState -eq 3) {
        $script:GlassMode = "blur"
    } else {
        $script:GlassMode = "translucent-fallback"
    }
    Write-WidgetLog `
        -Level "info" `
        -Message "glass_mode=$script:GlassMode acrylic_supported=$accentApplied windows_build=$([Environment]::OSVersion.Version.Build)"
}

function Get-WidgetTickMilliseconds {
    return [long](
        ([System.Diagnostics.Stopwatch]::GetTimestamp() * 1000.0) /
        [System.Diagnostics.Stopwatch]::Frequency
    )
}

function Test-PointInsideRect {
    param(
        $Point,
        $Rect
    )

    return (
        $Point.X -ge $Rect.Left -and
        $Point.X -lt $Rect.Right -and
        $Point.Y -ge $Rect.Top -and
        $Point.Y -lt $Rect.Bottom
    )
}

function Sync-WidgetSettingsScreen {
    param(
        $Placement
    )

    $script:Settings = $Placement.Settings
    Save-WidgetSettings
}

function Apply-WidgetPlacement {
    param(
        [bool]$Hidden
    )

    $rect = Get-WidgetWindowRect
    $width = $script:WidgetDefaultWidth
    $height = $script:WidgetDefaultHeight
    if ($rect) {
        $width = $rect.Width
        $height = $rect.Height
    }
    $placement = Resolve-WidgetPlacement `
        -Settings $script:Settings `
        -Screens (Get-WidgetScreens) `
        -WindowWidth $width `
        -WindowHeight $height `
        -Hidden $Hidden
    Move-WidgetWindow -Left $placement.Left -Top $placement.Top
    $script:IsHidden = $placement.Hidden
    $script:HideDeadline = $null
    Sync-WidgetSettingsScreen -Placement $placement
    Update-WidgetCue
    $runtimeState = if ($script:IsHidden) { "hidden" } else { "visible" }
    Write-WidgetRuntime -State $runtimeState
}

function Show-WidgetFully {
    Apply-WidgetPlacement -Hidden $false
}

function Hide-WidgetAtEdge {
    if (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none") {
        Apply-WidgetPlacement -Hidden $true
    }
}

function Update-WidgetCue {
    if ($null -eq $script:Window) {
        return
    }
    $pinCue = $script:Window.FindName("PinCue")
    if ($null -eq $pinCue) {
        return
    }
    if ($script:Settings.Pinned) {
        $pinCue.Opacity = 1.0
        $pinCue.ToolTip = "已固定，保持完整显示"
    } else {
        $pinCue.Opacity = 0.34
        $pinCue.ToolTip = "自动隐藏"
    }
    if ($null -ne $script:PinMenuItem) {
        $script:PinMenuItem.Checked = [bool]$script:Settings.Pinned
    }
}

function Set-WidgetTextRows {
    param(
        [string]$Row1,
        [string]$Row2,
        [string]$State,
        [string]$RateToolTip
    )

    $script:LastRow1 = $Row1
    $script:LastRow2 = $Row2
    $script:LastConnectionState = $State
    if ($null -ne $script:Window) {
        $token = $script:Window.FindName("TokenText")
        $cache = $script:Window.FindName("CacheText")
        $secondary = $script:Window.FindName("SecondaryText")
        $tokenValue = $Row1
        $cacheValue = ""
        if ($Row1 -match "^Token (.+?) · 缓存 (.+)$") {
            $tokenValue = "Token $($Matches[1])"
            $cacheValue = "缓存 $($Matches[2])"
        }
        if ($token) {
            $token.Text = $tokenValue
        }
        if ($cache) {
            $cache.Text = $cacheValue
        }
        if ($secondary) {
            $secondary.Text = $Row2
            $secondary.ToolTip = $RateToolTip
        }
    }
    Write-WidgetRuntime -State "running"
}

function Open-Dashboard {
    try {
        Start-Process $script:DashboardUrl | Out-Null
    } catch {
        Write-WidgetLog -Level "warn" -Message "open_dashboard_failed error=$($_.Exception.Message)"
    }
}

function Get-WidgetManifestValue {
    param(
        [string]$Name,
        [string]$DefaultValue
    )

    if (-not (Test-Path -LiteralPath $script:ManifestPath)) {
        return $DefaultValue
    }
    try {
        $manifest = Get-Content -LiteralPath $script:ManifestPath -Raw | ConvertFrom-Json
        if ($manifest.PSObject.Properties[$Name] -and $manifest.$Name) {
            return [string]$manifest.$Name
        }
    } catch {
        Write-WidgetLog -Level "warn" -Message "manifest_read_failed error=$($_.Exception.Message)"
    }
    return $DefaultValue
}

function Start-DashboardDurably {
    $now = Get-WidgetTickMilliseconds
    if (
        $null -ne $script:LastLauncherAttemptAt -and
        ($now - $script:LastLauncherAttemptAt) -lt 90000
    ) {
        return $false
    }
    $managerPath = Get-WidgetManifestValue `
        -Name "dashboardManagerPath" `
        -DefaultValue (Join-Path (Split-Path -Parent $script:WidgetRoot) "manage-dashboard.ps1")
    if (-not (Test-Path -LiteralPath $managerPath)) {
        Write-WidgetLog -Level "warn" -Message "dashboard_manager_missing path=$managerPath"
        return $false
    }
    try {
        Initialize-WidgetDirectories
        Rotate-WidgetLog -Path $script:DashboardStartOutLog
        Rotate-WidgetLog -Path $script:DashboardStartErrLog
        $escapedManagerPath = $managerPath.Replace('"', '""')
        $arguments = (
            '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass ' +
            "-File `"$escapedManagerPath`" -Action start"
        )
        Start-Process `
            -FilePath "powershell.exe" `
            -ArgumentList $arguments `
            -WindowStyle Hidden `
            -RedirectStandardOutput $script:DashboardStartOutLog `
            -RedirectStandardError $script:DashboardStartErrLog | Out-Null
        $script:LastLauncherAttemptAt = $now
        Write-WidgetLog -Level "info" -Message "dashboard_start_requested manager=$managerPath"
        return $true
    } catch {
        Write-WidgetLog -Level "error" -Message "dashboard_start_failed error=$($_.Exception.Message)"
        return $false
    }
}

function Schedule-WidgetRefreshRetry {
    if ($null -eq $script:RetryTimer) {
        $script:RetryTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:RetryTimer.Interval = [TimeSpan]::FromSeconds(4)
        $script:RetryTimer.Add_Tick({
            $script:RetryTimer.Stop()
            Refresh-WidgetUsage -AllowLauncherStart $false
        })
    }
    $script:RetryTimer.Stop()
    $script:RetryTimer.Start()
}

function Refresh-WidgetUsage {
    param(
        [bool]$AllowLauncherStart = $true
    )

    if ($script:Refreshing -or $script:Exiting) {
        return
    }
    $script:Refreshing = $true
    try {
        $today = Get-ShanghaiToday
        $uri = "$script:ApiBaseUrl/api/usage?start=$today&end=$today"
        try {
            $response = $script:HttpClient.GetAsync($uri).GetAwaiter().GetResult()
            $response.EnsureSuccessStatusCode() | Out-Null
            $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $usage = ConvertFrom-WidgetUsageJson -Json $json
            if ($usage.TotalTokens -lt 0 -or $usage.CostCny -lt 0) {
                throw "Usage response contained a negative total."
            }
            if (
                $null -ne $usage.CacheHitRate -and
                ($usage.CacheHitRate -lt 0 -or $usage.CacheHitRate -gt 1)
            ) {
                throw "Usage response contained an invalid cache hit rate."
            }
            $rows = Get-WidgetDisplayRows -State "data" -Usage $usage
            $rateToolTip = Get-WidgetRateToolTip -Usage $usage
            $script:LastUsage = $usage
            $script:LastSuccessAt = (Get-Date).ToUniversalTime().ToString("o")
            Set-WidgetTextRows `
                -Row1 $rows.Row1 `
                -Row2 $rows.Row2 `
                -State "connected" `
                -RateToolTip $rateToolTip
            Write-WidgetLog -Level "info" -Message "refresh_ok date=$today total_tokens=$($usage.TotalTokens) cache_hit_rate=$($usage.CacheHitRate) cost_cny=$($usage.CostCny) usd_to_cny=$($usage.RateCny) rate_source=$($usage.RateSource) rate_state=$($usage.RateState)"
        } catch {
            $message = $_.Exception.Message.Replace("`r", " ").Replace("`n", " ")
            Write-WidgetLog -Level "warn" -Message "refresh_failed date=$today error=$message"
            $launcherStarted = $false
            if ($AllowLauncherStart) {
                $launcherStarted = Start-DashboardDurably
            }
            if ($launcherStarted) {
                if ($script:LastUsage) {
                    $rows = Get-WidgetDisplayRows `
                        -State "data" `
                        -Usage $script:LastUsage `
                        -Detail "正在启动本地看板"
                    $rateToolTip = Get-WidgetRateToolTip -Usage $script:LastUsage
                } else {
                    $rows = Get-WidgetDisplayRows -State "loading" -Detail "正在启动本地看板"
                    $rateToolTip = $null
                }
                Set-WidgetTextRows `
                    -Row1 $rows.Row1 `
                    -Row2 $rows.Row2 `
                    -State "starting" `
                    -RateToolTip $rateToolTip
                Schedule-WidgetRefreshRetry
            } elseif ($script:LastUsage) {
                $rows = Get-WidgetDisplayRows `
                    -State "data" `
                    -Usage $script:LastUsage `
                    -Detail "本地看板离线"
                $rateToolTip = Get-WidgetRateToolTip -Usage $script:LastUsage
                Set-WidgetTextRows `
                    -Row1 $rows.Row1 `
                    -Row2 $rows.Row2 `
                    -State "offline" `
                    -RateToolTip $rateToolTip
            } else {
                $rows = Get-WidgetDisplayRows -State "offline"
                Set-WidgetTextRows `
                    -Row1 $rows.Row1 `
                    -Row2 $rows.Row2 `
                    -State "offline" `
                    -RateToolTip $null
            }
        }
    } finally {
        $script:Refreshing = $false
    }
}

function Toggle-WidgetPinned {
    $script:Settings.Pinned = -not $script:Settings.Pinned
    if ($script:Settings.Pinned -and $script:Settings.Edge -eq "none") {
        $script:Settings.Edge = "right"
    }
    Apply-WidgetPlacement -Hidden $false
    if (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none") {
        $script:HideDeadline = (Get-WidgetTickMilliseconds) + 700
    }
    Update-WidgetCue
    Write-WidgetLog -Level "info" -Message "pin_toggled pinned=$($script:Settings.Pinned) edge=$($script:Settings.Edge)"
}

function Reset-WidgetPosition {
    $pinned = [bool]$script:Settings.Pinned
    $script:Settings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = $pinned
        Edge = "right"
        Left = $null
        Top = $null
        ScreenDeviceName = $null
        ScreenBounds = $null
    }
    Apply-WidgetPlacement -Hidden (-not $pinned)
    Save-WidgetSettings
    Write-WidgetLog -Level "info" -Message "position_reset"
}

function Complete-WidgetDrag {
    $rect = Get-WidgetWindowRect
    if ($null -eq $rect) {
        return
    }
    $releasePoint = Get-CursorPoint
    $centerPoint = [pscustomobject][ordered]@{
        X = ($rect.Left + $rect.Right) / 2
        Y = ($rect.Top + $rect.Bottom) / 2
    }
    $screens = @(Get-WidgetScreens)
    $screen = Select-WidgetScreenForPoint -Screens $screens -Point $releasePoint
    if ($null -eq $screen) {
        $screen = Select-WidgetScreenForPoint -Screens $screens -Point $centerPoint
    }
    if ($null -eq $screen) {
        return
    }
    $workingArea = $screen.WorkingArea
    $dpi = Get-WidgetWindowDpi
    $edge = Resolve-WidgetDockEdge `
        -Rect $rect `
        -WorkingArea $workingArea `
        -ReleasePoint $releasePoint `
        -Dpi $dpi `
        -Pinned $script:Settings.Pinned

    if ($edge -ne "none") {
        $script:Settings.Edge = $edge
        $script:Settings.Left = $rect.Left
        $script:Settings.Top = $rect.Top
        Apply-WidgetPlacement -Hidden $false
        if (-not $script:Settings.Pinned) {
            $script:HideDeadline = (Get-WidgetTickMilliseconds) + 650
        }
        Write-WidgetLog `
            -Level "info" `
            -Message "docked edge=$edge pinned=$($script:Settings.Pinned) release=$($releasePoint.X),$($releasePoint.Y) dpi=$dpi work=$($workingArea.Left),$($workingArea.Top),$($workingArea.Width),$($workingArea.Height)"
        return
    }

    $clamped = Clamp-WidgetRectWithinArea -Rect $rect -WorkingArea $workingArea
    Move-WidgetWindow -Left $clamped.Left -Top $clamped.Top
    $script:Settings.Edge = "none"
    $script:Settings.Left = $clamped.Left
    $script:Settings.Top = $clamped.Top
    $screenBounds = "{0},{1},{2},{3}" -f `
        $screen.Bounds.Left, `
        $screen.Bounds.Top, `
        $screen.Bounds.Width, `
        $screen.Bounds.Height
    $script:Settings.ScreenDeviceName = $screen.DeviceName
    $script:Settings.ScreenBounds = $screenBounds
    $script:IsHidden = $false
    Save-WidgetSettings
    Update-WidgetCue
    Write-WidgetRuntime -State "visible"
    Write-WidgetLog `
        -Level "info" `
        -Message "floating left=$($clamped.Left) top=$($clamped.Top) release=$($releasePoint.X),$($releasePoint.Y) dpi=$dpi"
}

function Invoke-WidgetInteractionTick {
    if ($null -eq $script:Window -or $script:Exiting) {
        return
    }
    $rect = Get-WidgetWindowRect
    if ($null -eq $rect) {
        return
    }
    $cursor = Get-CursorPoint
    $inside = Test-PointInsideRect -Point $cursor -Rect $rect
    $now = Get-WidgetTickMilliseconds

    if ($script:IsHidden) {
        $revealHit = $false
        if ($script:Settings.Edge -ne "none") {
            $screens = @(Get-WidgetScreens)
            $screen = Select-WidgetScreenForPoint -Screens $screens -Point $cursor
            if ($screen) {
                $hitArea = Get-WidgetRevealHitArea `
                    -Edge $script:Settings.Edge `
                    -WorkingArea $screen.WorkingArea `
                    -WindowRect $rect `
                    -RevealPixels $script:WidgetRevealPixels
                $revealHit = Test-PointInsideRect -Point $cursor -Rect $hitArea
            }
        }
        if ($inside -or $revealHit) {
            Show-WidgetFully
        }
        return
    }

    if ($script:Settings.Pinned -or $script:Settings.Edge -eq "none" -or $script:Dragging) {
        $script:HideDeadline = $null
        return
    }
    if ($inside) {
        $script:HideDeadline = $null
        return
    }
    if ($null -eq $script:HideDeadline) {
        $script:HideDeadline = $now + 500
    } elseif ($now -ge $script:HideDeadline) {
        Hide-WidgetAtEdge
    }
}

function Register-DisplayChangeHandler {
    $script:DisplaySettingsHandler = [System.EventHandler]{
        param($sender, $eventArgs)
        if ($null -eq $script:Window -or $script:Exiting) {
            return
        }
        $script:Window.Dispatcher.BeginInvoke(
            [Action]{
                Write-WidgetLog -Level "info" -Message "display_configuration_changed"
                Apply-WidgetPlacement -Hidden (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none")
            }
        ) | Out-Null
    }
    [Microsoft.Win32.SystemEvents]::add_DisplaySettingsChanged($script:DisplaySettingsHandler)
}

function Create-WidgetTrayIcon {
    $script:TrayBitmap = New-Object System.Drawing.Bitmap 32, 32
    $graphics = [System.Drawing.Graphics]::FromImage($script:TrayBitmap)
    try {
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $graphics.Clear([System.Drawing.Color]::Transparent)
        $tealBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 11, 95, 87))
        $whitePen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 2.4
        try {
            $graphics.FillEllipse($tealBrush, 1, 1, 30, 30)
            $graphics.DrawLine($whitePen, 8, 23, 8, 18)
            $graphics.DrawLine($whitePen, 14, 23, 14, 13)
            $graphics.DrawLine($whitePen, 20, 23, 20, 9)
            $graphics.DrawLine($whitePen, 6, 25, 25, 25)
        } finally {
            $tealBrush.Dispose()
            $whitePen.Dispose()
        }
        $script:TrayIcon = [System.Drawing.Icon]::FromHandle($script:TrayBitmap.GetHicon())
    } finally {
        $graphics.Dispose()
    }
}

function Initialize-WidgetTray {
    Create-WidgetTrayIcon
    $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
    $script:NotifyIcon.Icon = $script:TrayIcon
    $script:NotifyIcon.Text = "CC Switch 今日用量"
    $script:NotifyIcon.Visible = $true

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $menu.Font = New-Object System.Drawing.Font "Microsoft YaHei UI", 9
    $script:PinMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem "固定显示"
    $script:PinMenuItem.CheckOnClick = $false
    $script:PinMenuItem.Add_Click({ Toggle-WidgetPinned })

    $refreshItem = New-Object System.Windows.Forms.ToolStripMenuItem "立即刷新"
    $refreshItem.Add_Click({ Refresh-WidgetUsage })

    $openItem = New-Object System.Windows.Forms.ToolStripMenuItem "打开完整看板"
    $openItem.Add_Click({ Open-Dashboard })

    $resetItem = New-Object System.Windows.Forms.ToolStripMenuItem "重置位置"
    $resetItem.Add_Click({ Reset-WidgetPosition })

    $exitItem = New-Object System.Windows.Forms.ToolStripMenuItem "退出"
    $exitItem.Add_Click({ Exit-Widget })

    $menu.Items.Add($script:PinMenuItem) | Out-Null
    $menu.Items.Add($refreshItem) | Out-Null
    $menu.Items.Add($openItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $menu.Items.Add($resetItem) | Out-Null
    $menu.Items.Add($exitItem) | Out-Null
    $script:NotifyIcon.ContextMenuStrip = $menu
    $script:NotifyIcon.Add_DoubleClick({ Open-Dashboard })
    Update-WidgetCue
}

function Initialize-WidgetWindow {
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CC Switch Usage Widget"
        Width="192"
        Height="52"
        WindowStyle="None"
        ResizeMode="NoResize"
        AllowsTransparency="True"
        Background="Transparent"
        ShowInTaskbar="False"
        Topmost="True"
        ShowActivated="False"
        SnapsToDevicePixels="True"
        UseLayoutRounding="True"
        FontFamily="Segoe UI, Microsoft YaHei UI"
        TextOptions.TextFormattingMode="Display"
        TextOptions.TextHintingMode="Fixed"
        Opacity="0">
    <Border x:Name="Surface"
            Margin="0"
            CornerRadius="14"
            Background="#D9152723"
            BorderBrush="#806E8D86"
            BorderThickness="1"
            SnapsToDevicePixels="True">
        <Grid Margin="9,6,8,6">
            <Grid.RowDefinitions>
                <RowDefinition Height="22" />
                <RowDefinition Height="16" />
            </Grid.RowDefinitions>
            <Rectangle Grid.RowSpan="2"
                       Height="1"
                       Margin="16,1,16,0"
                       VerticalAlignment="Top"
                       Fill="#40FFFFFF"
                       IsHitTestVisible="False" />
            <Grid Grid.Row="0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="4" />
                    <ColumnDefinition Width="*" />
                    <ColumnDefinition Width="Auto" />
                </Grid.ColumnDefinitions>
                <Rectangle x:Name="PinCue"
                           Grid.Column="0"
                           Width="2"
                           Height="12"
                           RadiusX="1"
                           RadiusY="1"
                           HorizontalAlignment="Left"
                           VerticalAlignment="Center"
                           Fill="#71B8AA"
                           Opacity="0.34"
                           ToolTip="自动隐藏" />
                <TextBlock x:Name="TokenText"
                           Grid.Column="1"
                           Margin="1,0,0,0"
                           VerticalAlignment="Center"
                           FontSize="13"
                           FontWeight="SemiBold"
                           Foreground="#F4F1E8"
                           Text="Token 获取中"
                           TextTrimming="CharacterEllipsis"
                           AutomationProperties.Name="今日总 Token" />
                <TextBlock x:Name="CacheText"
                           Grid.Column="2"
                           Margin="6,0,0,0"
                           VerticalAlignment="Center"
                           FontSize="11"
                           FontWeight="SemiBold"
                           Foreground="#A8CBC2"
                           Text="缓存 —"
                           TextTrimming="CharacterEllipsis"
                           AutomationProperties.Name="今日缓存命中率" />
            </Grid>
            <TextBlock x:Name="SecondaryText"
                       Grid.Row="1"
                       Margin="5,0,0,0"
                       VerticalAlignment="Center"
                       FontSize="10.5"
                       FontWeight="SemiBold"
                       Foreground="#EFAE54"
                       Text="≈ ¥— · 正在连接本地看板"
                       TextTrimming="CharacterEllipsis"
                       AutomationProperties.Name="今日估算人民币费用" />
        </Grid>
    </Border>
</Window>
"@

    $script:Window = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $script:Window.SizeToContent = [System.Windows.SizeToContent]::Manual
    $script:Window.MinWidth = $script:WidgetDefaultWidth
    $script:Window.MaxWidth = $script:WidgetDefaultWidth
    $script:Window.MinHeight = $script:WidgetDefaultHeight
    $script:Window.MaxHeight = $script:WidgetDefaultHeight
    $script:Window.Width = $script:WidgetDefaultWidth
    $script:Window.Height = $script:WidgetDefaultHeight
    $script:Window.Add_MouseLeftButtonDown({
        param($sender, $eventArgs)
        if ($script:Exiting) {
            return
        }
        $script:PointerPressed = $true
        $script:Dragging = $false
        $script:PressCursor = Get-CursorPoint
        $script:PressRect = Get-WidgetWindowRect
        $script:Window.CaptureMouse() | Out-Null
        $eventArgs.Handled = $true
    })
    $script:Window.Add_MouseMove({
        param($sender, $eventArgs)
        if (-not $script:PointerPressed -or $null -eq $script:PressRect) {
            return
        }
        if ($eventArgs.LeftButton -ne [System.Windows.Input.MouseButtonState]::Pressed) {
            return
        }
        $cursor = Get-CursorPoint
        $deltaX = $cursor.X - $script:PressCursor.X
        $deltaY = $cursor.Y - $script:PressCursor.Y
        if (-not $script:Dragging -and [math]::Sqrt(($deltaX * $deltaX) + ($deltaY * $deltaY)) -ge 5) {
            $script:Dragging = $true
            $script:LastClickAt = $null
            $script:LastClickPoint = $null
        }
        if ($script:Dragging) {
            Move-WidgetWindow `
                -Left ($script:PressRect.Left + $deltaX) `
                -Top ($script:PressRect.Top + $deltaY) `
                -NoSize
            $eventArgs.Handled = $true
        }
    })
    $script:Window.Add_MouseLeftButtonUp({
        param($sender, $eventArgs)
        if (-not $script:PointerPressed) {
            return
        }
        $script:PointerPressed = $false
        $script:Window.ReleaseMouseCapture()
        $wasDragging = $script:Dragging
        $script:Dragging = $false
        if ($wasDragging) {
            Complete-WidgetDrag
            $eventArgs.Handled = $true
            return
        }

        $now = Get-WidgetTickMilliseconds
        $point = Get-CursorPoint
        $isDoubleClick = (
            $null -ne $script:LastClickAt -and
            ($now - $script:LastClickAt) -le [System.Windows.Forms.SystemInformation]::DoubleClickTime -and
            $null -ne $script:LastClickPoint -and
            [math]::Abs($point.X - $script:LastClickPoint.X) -le 6 -and
            [math]::Abs($point.Y - $script:LastClickPoint.Y) -le 6
        )
        if ($isDoubleClick) {
            $script:LastClickAt = $null
            $script:LastClickPoint = $null
            Open-Dashboard
        } else {
            $script:LastClickAt = $now
            $script:LastClickPoint = $point
        }
        $eventArgs.Handled = $true
    })
    $script:Window.Add_MouseEnter({
        if ($script:IsHidden) {
            Show-WidgetFully
        } else {
            $script:HideDeadline = $null
        }
    })
    $script:Window.Add_MouseLeave({
        if (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none") {
            $script:HideDeadline = (Get-WidgetTickMilliseconds) + 500
        }
    })
    $script:Window.Add_Closing({
        param($sender, $eventArgs)
        if (-not $script:Exiting) {
            $eventArgs.Cancel = $true
            Exit-Widget
        }
    })
}

function Initialize-WidgetTimers {
    $script:RefreshTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:RefreshTimer.Interval = [TimeSpan]::FromSeconds(30)
    $script:RefreshTimer.Add_Tick({
        Refresh-WidgetUsage
    })
    $script:RefreshTimer.Start()

    $script:InteractionTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:InteractionTimer.Interval = [TimeSpan]::FromMilliseconds(180)
    $script:InteractionTimer.Add_Tick({
        Invoke-WidgetInteractionTick
    })
    $script:InteractionTimer.Start()
}

function Exit-Widget {
    if ($script:Exiting) {
        return
    }
    $script:Exiting = $true
    try {
        if ($script:RefreshTimer) {
            $script:RefreshTimer.Stop()
        }
        if ($script:RetryTimer) {
            $script:RetryTimer.Stop()
        }
        if ($script:InteractionTimer) {
            $script:InteractionTimer.Stop()
        }
        if ($script:DisplaySettingsHandler) {
            [Microsoft.Win32.SystemEvents]::remove_DisplaySettingsChanged($script:DisplaySettingsHandler)
        }
        if ($script:NotifyIcon) {
            $script:NotifyIcon.Visible = $false
            $script:NotifyIcon.Dispose()
        }
        if ($script:TrayIcon) {
            $script:TrayIcon.Dispose()
        }
        if ($script:TrayBitmap) {
            $script:TrayBitmap.Dispose()
        }
        if ($script:HttpClient) {
            $script:HttpClient.Dispose()
        }
        Write-WidgetLog -Level "info" -Message "widget_exit"
        Write-WidgetRuntime -State "stopped"
        if ($script:Application) {
            $script:Application.Shutdown()
        }
    } catch {
        Write-WidgetLog -Level "warn" -Message "exit_failed error=$($_.Exception.Message)"
    } finally {
        if ($script:Mutex) {
            $script:Mutex.Dispose()
        }
    }
}

try {
    Initialize-WidgetDirectories
    Rotate-WidgetLog -Path $script:WidgetLogPath

    $script:MutexCreatedNew = $false
    $script:Mutex = New-Object System.Threading.Mutex(
        $false,
        "Local\CCSwitchUsageWidget",
        [ref]$script:MutexCreatedNew
    )
    if (-not $script:MutexCreatedNew) {
        Write-WidgetLog -Level "info" -Message "duplicate_instance_exit"
        $script:Mutex.Dispose()
        exit 0
    }

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Net.Http
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

namespace CcsWidgetNative {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)]
        public struct RECT {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct POINT {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct ACCENT_POLICY {
            public int AccentState;
            public int AccentFlags;
            public int GradientColor;
            public int AnimationId;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct WINDOWCOMPOSITIONATTRIBDATA {
            public int Attrib;
            public IntPtr pvData;
            public int cbData;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool GetCursorPos(out POINT point);

        [DllImport("user32.dll")]
        public static extern uint GetDpiForWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool SetWindowCompositionAttribute(
            IntPtr hWnd,
            ref WINDOWCOMPOSITIONATTRIBDATA data
        );

        [DllImport("dwmapi.dll")]
        public static extern int DwmSetWindowAttribute(
            IntPtr hWnd,
            int attribute,
            ref int value,
            int size
        );

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetWindowPos(
            IntPtr hWnd,
            IntPtr hWndInsertAfter,
            int x,
            int y,
            int cx,
            int cy,
            uint flags
        );

        [DllImport("user32.dll", SetLastError = true)]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll")]
        public static extern bool IsWindow(IntPtr hWnd);

    }
}
"@
    try {
        [CcsWidgetNative.Native]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
    } catch {
        Write-WidgetLog -Level "warn" -Message "dpi_awareness_failed error=$($_.Exception.Message)"
    }

    $script:Settings = Read-WidgetSettings -Path $script:SettingsPath
    $script:HttpClient = New-Object System.Net.Http.HttpClient
    $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(3)
    $script:HttpClient.DefaultRequestHeaders.CacheControl = [System.Net.Http.Headers.CacheControlHeaderValue]::new()
    $script:HttpClient.DefaultRequestHeaders.CacheControl.NoCache = $true

    $script:Application = New-Object System.Windows.Application
    $script:Application.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
    Initialize-WidgetWindow
    $script:Application.MainWindow = $script:Window
    $script:Window.Show()
    $script:Window.UpdateLayout()
    Enable-WidgetGlass
    Write-WidgetLog `
        -Level "info" `
        -Message "window_layout requested=$($script:Window.Width)x$($script:Window.Height) actual=$($script:Window.ActualWidth)x$($script:Window.ActualHeight)"
    $initialHidden = (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none")
    Apply-WidgetPlacement -Hidden $initialHidden
    $script:Window.Opacity = 1.0

    Initialize-WidgetTray
    Initialize-WidgetTimers
    Register-DisplayChangeHandler
    $initialRows = Get-WidgetDisplayRows -State "loading"
    Set-WidgetTextRows -Row1 $initialRows.Row1 -Row2 $initialRows.Row2 -State "loading"
    $script:Window.Dispatcher.BeginInvoke([Action]{
        Refresh-WidgetUsage
    }) | Out-Null

    Write-WidgetLog `
        -Level "info" `
        -Message "widget_started pid=$PID task_host=$TaskHost settings=$script:SettingsPath"
    $script:Application.Run($script:Window)
} catch {
    $message = $_.Exception.Message.Replace("`r", " ").Replace("`n", " ")
    Write-WidgetLog -Level "error" -Message "fatal error=$message"
    throw
} finally {
    if (-not $script:Exiting) {
        $script:Exiting = $true
        try {
            if ($script:NotifyIcon) {
                $script:NotifyIcon.Visible = $false
                $script:NotifyIcon.Dispose()
            }
            if ($script:TrayIcon) {
                $script:TrayIcon.Dispose()
            }
            if ($script:TrayBitmap) {
                $script:TrayBitmap.Dispose()
            }
            if ($script:HttpClient) {
                $script:HttpClient.Dispose()
            }
        } catch {
        }
        if ($script:Mutex) {
            $script:Mutex.Dispose()
        }
    }
}
