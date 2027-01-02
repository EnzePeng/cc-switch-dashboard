[CmdletBinding()]
param(
    [switch]$TaskHost
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$script:WidgetRoot = $PSScriptRoot
. (Join-Path $script:WidgetRoot "widget-common.ps1")
. (Join-Path $script:WidgetRoot "lifecycle-common.ps1")

$script:AppName = "CCSwitchUsageWidget"
$script:ApiBaseUrl = "http://127.0.0.1:8787"
$script:DashboardUrl = "$script:ApiBaseUrl/"
$script:StateRoot = Join-Path $env:LOCALAPPDATA $script:AppName
$script:LogRoot = Join-Path $script:StateRoot "logs"
$script:SettingsPath = Join-Path $script:StateRoot "settings.json"
$script:RuntimePath = Join-Path $script:StateRoot "runtime.json"
$script:LifecycleSettingsPath = Join-Path $script:StateRoot "lifecycle.json"
$script:WidgetLogPath = Join-Path $script:LogRoot "widget.log"
$script:ManifestPath = Join-Path $script:WidgetRoot "manifest.json"
$script:HiddenLauncherPath = Join-Path $script:WidgetRoot "hidden-launcher.exe"

$script:Window = $null
$script:Application = $null
$script:NotifyIcon = $null
$script:TrayIcon = $null
$script:TrayBitmap = $null
$script:RefreshTimer = $null
$script:RetryTimer = $null
$script:InteractionTimer = $null
$script:ActivityTimer = $null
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
$script:ManuallyHidden = $false
$script:HideDeadline = $null
$script:Refreshing = $false
$script:LastLauncherAttemptAt = $null
$script:Exiting = $false
$script:DisplaySettingsHandler = $null
$script:PinMenuItem = $null
$script:WidgetPinMenuItem = $null
$script:TrayHideMenuItem = $null
$script:TrayShowMenuItem = $null
$script:TrayAutoFollowMenuItem = $null
$script:WidgetHideMenuItem = $null
$script:WidgetShowMenuItem = $null
$script:WidgetAutoFollowMenuItem = $null
$script:WidgetMenu = $null
$script:Mutex = $null
$script:WidgetMenus = @()
$script:WidgetBrushConverter = $null
$script:MenuOpen = $false
$script:LastActiveFamilies = @()
$script:ModeItemRefs = @()
$script:PresetItemRefs = @()
$script:ModelFilterItemRefs = @()
$script:RecentMinutePresets = @(1, 5, 10, 15, 30, 60)
$script:LifecycleSettings = $null
$script:LifecycleWatcher = $null
$script:LifecycleWatcherHandler = $null
$script:LifecycleLastWriteTimeUtc = $null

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
            manualHidden = [bool]$script:ManuallyHidden
            fullShutdown = if ($script:LifecycleSettings) {
                [bool]$script:LifecycleSettings.FullShutdown
            } else {
                $false
            }
            row1 = [string]$script:LastRow1
            row2 = [string]$script:LastRow2
            connectionState = [string]$script:LastConnectionState
            mode = if ($null -ne $script:Settings) { [string]$script:Settings.Mode } else { "today" }
            modelFilter = if ($null -ne $script:Settings) { [string]$script:Settings.ModelFilter } else { "" }
            modelFilterLabel = if ($null -ne $script:Settings) { Get-WidgetModelFilterLabel -Filter $script:Settings.ModelFilter } else { "" }
            recentMinutes = if ($null -ne $script:Settings) { [int]$script:Settings.RecentMinutes } else { $script:WidgetDefaultRecentMinutes }
            activeFamilies = @($script:LastActiveFamilies)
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
        # Milky lavender acrylic tint (Win32 color is 0xAABBGGRR).
        $accent.GradientColor = [Convert]::ToInt32("D0FFEFF4", 16)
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

    $darkMode = 0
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
    if ($script:GlassMode -eq "translucent-fallback" -and $null -ne $script:Window) {
        try {
            $surface = $script:Window.FindName("Surface")
            if ($null -ne $surface -and $null -ne $script:WidgetBrushConverter) {
                $surface.Background = $script:WidgetBrushConverter.ConvertFromString("#F7F4F0FF")
                $surface.Opacity = 0.98
            }
        } catch {
        }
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
        if ($null -ne $script:WidgetBrushConverter) {
            $pinCue.Fill = $script:WidgetBrushConverter.ConvertFromString("#FF9C7C")
        }
    } else {
        $pinCue.Opacity = 0.55
        $pinCue.ToolTip = "自动隐藏"
        if ($null -ne $script:WidgetBrushConverter) {
            $pinCue.Fill = $script:WidgetBrushConverter.ConvertFromString("#8E9AF2")
        }
    }
    if ($null -ne $script:PinMenuItem) {
        $script:PinMenuItem.Checked = [bool]$script:Settings.Pinned
    }
    if ($null -ne $script:WidgetPinMenuItem) {
        $script:WidgetPinMenuItem.IsChecked = [bool]$script:Settings.Pinned
    }
    Update-WidgetLifecycleMenuState
}

function Get-WidgetLifecycleSettingsState {
    $script:LifecycleSettings = Read-LifecycleSettings `
        -Path $script:LifecycleSettingsPath
    if (Test-Path -LiteralPath $script:LifecycleSettingsPath) {
        $script:LifecycleLastWriteTimeUtc = (
            Get-Item -LiteralPath $script:LifecycleSettingsPath
        ).LastWriteTimeUtc
    }
    return $script:LifecycleSettings
}

function Save-WidgetLifecycleSettingsState {
    param($Settings)

    $script:LifecycleSettings = Normalize-LifecycleSettings -Settings $Settings
    Write-LifecycleSettings `
        -Path $script:LifecycleSettingsPath `
        -Settings $script:LifecycleSettings
}

function Update-WidgetLifecycleMenuState {
    if ($null -eq $script:LifecycleSettings) {
        return
    }
    if ($null -ne $script:TrayHideMenuItem) {
        $script:TrayHideMenuItem.Enabled = -not $script:ManuallyHidden
    }
    if ($null -ne $script:TrayShowMenuItem) {
        $script:TrayShowMenuItem.Enabled = [bool]$script:ManuallyHidden
    }
    if ($null -ne $script:TrayAutoFollowMenuItem) {
        $script:TrayAutoFollowMenuItem.Checked = [bool]$script:LifecycleSettings.AutoFollow
        $script:TrayAutoFollowMenuItem.Enabled = -not $script:LifecycleSettings.FullShutdown
    }
    if ($null -ne $script:WidgetHideMenuItem) {
        $script:WidgetHideMenuItem.IsEnabled = -not $script:ManuallyHidden
    }
    if ($null -ne $script:WidgetShowMenuItem) {
        $script:WidgetShowMenuItem.IsEnabled = [bool]$script:ManuallyHidden
    }
    if ($null -ne $script:WidgetAutoFollowMenuItem) {
        $script:WidgetAutoFollowMenuItem.IsChecked = [bool]$script:LifecycleSettings.AutoFollow
        $script:WidgetAutoFollowMenuItem.IsEnabled = -not $script:LifecycleSettings.FullShutdown
    }
}

function Hide-WidgetSurface {
    if ($null -eq $script:Window) {
        return
    }
    $script:ManuallyHidden = $true
    $script:HideDeadline = $null
    if ($script:Window.IsVisible) {
        $script:Window.Hide()
    }
    Update-WidgetLifecycleMenuState
    Write-WidgetRuntime -State "manual-hidden"
    Write-WidgetLog -Level "info" -Message "widget_manual_hidden"
}

function Show-WidgetSurface {
    if ($null -eq $script:Window) {
        return
    }
    $script:ManuallyHidden = $false
    if (-not $script:Window.IsVisible) {
        $script:Window.Show()
    }
    $script:Window.UpdateLayout()
    $script:Window.Opacity = 1.0
    Apply-WidgetPlacement -Hidden $false
    if (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none") {
        $script:HideDeadline = (Get-WidgetTickMilliseconds) + 650
    }
    Update-WidgetLifecycleMenuState
    Write-WidgetLog -Level "info" -Message "widget_manual_shown"
}

function Set-WidgetManualHiddenState {
    param([bool]$Hidden)

    $settings = Get-WidgetLifecycleSettingsState
    $settings.ManualHidden = $Hidden
    if (-not $Hidden) {
        $settings.FullShutdown = $false
    }
    Save-WidgetLifecycleSettingsState -Settings $settings
    if ($Hidden) {
        Hide-WidgetSurface
    } else {
        Show-WidgetSurface
    }
}

function Toggle-WidgetAutoFollow {
    $settings = Get-WidgetLifecycleSettingsState
    $settings.AutoFollow = -not $settings.AutoFollow
    if ($settings.AutoFollow) {
        $settings.FullShutdown = $false
    }
    Save-WidgetLifecycleSettingsState -Settings $settings
    Update-WidgetLifecycleMenuState
    Write-WidgetLog `
        -Level "info" `
        -Message "auto_follow_toggled enabled=$($settings.AutoFollow)"
}

function Sync-WidgetLifecycleStateFromDisk {
    if ($script:Exiting) {
        return
    }
    $settings = Get-WidgetLifecycleSettingsState
    if ($settings.FullShutdown) {
        Exit-Widget
        return
    }
    if ($settings.ManualHidden -ne $script:ManuallyHidden) {
        if ($settings.ManualHidden) {
            Hide-WidgetSurface
        } else {
            Show-WidgetSurface
        }
    } else {
        Update-WidgetLifecycleMenuState
    }
}

function Sync-WidgetLifecycleStateIfChanged {
    if (-not (Test-Path -LiteralPath $script:LifecycleSettingsPath)) {
        return
    }
    $lastWriteTimeUtc = (
        Get-Item -LiteralPath $script:LifecycleSettingsPath
    ).LastWriteTimeUtc
    if (
        $null -ne $script:LifecycleLastWriteTimeUtc -and
        $lastWriteTimeUtc -eq $script:LifecycleLastWriteTimeUtc
    ) {
        return
    }
    Sync-WidgetLifecycleStateFromDisk
}

function Start-WidgetLifecycleWatcher {
    if (-not (Test-Path -LiteralPath $script:StateRoot)) {
        New-Item -ItemType Directory -Path $script:StateRoot -Force | Out-Null
    }
    $script:LifecycleWatcher = New-Object System.IO.FileSystemWatcher
    $script:LifecycleWatcher.Path = $script:StateRoot
    $script:LifecycleWatcher.Filter = "lifecycle.json"
    $script:LifecycleWatcher.NotifyFilter = (
        [System.IO.NotifyFilters]::FileName -bor
        [System.IO.NotifyFilters]::LastWrite -bor
        [System.IO.NotifyFilters]::Size
    )
    $script:LifecycleWatcherHandler = [System.IO.FileSystemEventHandler]{
        param($sender, $eventArgs)
        if ($null -eq $script:Window -or $script:Exiting) {
            return
        }
        $script:Window.Dispatcher.BeginInvoke(
            [Action]{ Sync-WidgetLifecycleStateFromDisk }
        ) | Out-Null
    }
    $script:LifecycleWatcher.Add_Changed($script:LifecycleWatcherHandler)
    $script:LifecycleWatcher.Add_Created($script:LifecycleWatcherHandler)
    $script:LifecycleWatcher.EnableRaisingEvents = $true
}

function Invoke-WidgetFullBackgroundShutdown {
    $settings = Get-WidgetLifecycleSettingsState
    $settings.AutoFollow = $false
    $settings.ManualHidden = $false
    $settings.FullShutdown = $true
    Save-WidgetLifecycleSettingsState -Settings $settings

    $managerPath = Get-WidgetManifestValue `
        -Name "widgetManagerPath" `
        -DefaultValue (Join-Path $script:WidgetRoot "manage-widget.ps1")
    if (-not (Test-Path -LiteralPath $managerPath)) {
        throw "Widget manager was not found at $managerPath"
    }
    if (-not (Test-Path -LiteralPath $script:HiddenLauncherPath)) {
        throw "Hidden launcher was not found at $script:HiddenLauncherPath"
    }
    $escapedManagerPath = $managerPath.Replace('"', '\"')
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:HiddenLauncherPath
    $startInfo.Arguments = "full-shutdown `"$escapedManagerPath`""
    $startInfo.WorkingDirectory = $script:WidgetRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    [System.Diagnostics.Process]::Start($startInfo) | Out-Null
    Write-WidgetLog -Level "info" -Message "full_background_shutdown_requested"
    Exit-Widget
}

$script:MascotDefinitions = [ordered]@{
    MascotDs = @{
        Family = "ds"; Name = "DeepSeek"; Glow = "MascotDsGlow"; Select = "MascotDsSelect"
        IdlePlate = "#DCE8FF"; ActivePlate = "#2A4BE6"; ActiveRing = "#1B39C8"
        FocusRing = "#2A4BE6"
    }
    MascotClaude = @{
        Family = "claude"; Name = "Claude"; Glow = "MascotClaudeGlow"; Select = "MascotClaudeSelect"
        IdlePlate = "#FFE8D9"; ActivePlate = "#F45806"; ActiveRing = "#D9430A"
        FocusRing = "#F45806"
    }
    MascotGpt = @{
        Family = "gpt"; Name = "GPT"; Glow = "MascotGptGlow"; Select = "MascotGptSelect"
        IdlePlate = "#E4D9FF"; ActivePlate = "#6B46E0"; ActiveRing = "#5B2BD6"
        FocusRing = "#7C52E8"
        ArtOutline = "MascotGptBody"; IdleOutline = "#C9B6F5"; ActiveOutline = "#5B2BD6"
        IdleOutlineThickness = 1.2; ActiveOutlineThickness = 2
    }
    MascotGrok = @{
        Family = "grok"; Name = "Grok"; Glow = "MascotGrokGlow"; Select = "MascotGrokSelect"
        IdlePlate = "#DADAE3"; ActivePlate = "#23232B"; ActiveRing = "#2B2B33"
        FocusRing = "#101016"
    }
    MascotGemini = @{
        Family = "gemini"; Name = "Gemini"; Glow = "MascotGeminiGlow"; Select = "MascotGeminiSelect"
        IdlePlate = "#E6D8FF"; ActivePlate = "#5C26C6"; ActiveRing = "#5A21C8"
        FocusRing = "#7A3FE0"
    }
}

function Set-WidgetMascotState {
    param([string[]]$Families = @())

    $script:LastActiveFamilies = @($Families)
    if ($null -eq $script:Window) {
        return
    }
    $filter = @(Get-WidgetModelFilterFamilies -Filter $script:Settings.ModelFilter)
    $filtering = $filter.Count -gt 0
    foreach ($controlName in $script:MascotDefinitions.Keys) {
        $element = $script:Window.FindName($controlName)
        if ($null -eq $element) {
            continue
        }
        $def = $script:MascotDefinitions[$controlName]
        $selected = $filtering -and ($filter -contains $def.Family)
        $recent = $Families -contains $def.Family
        # Three contrast tiers: filter selection outranks recency, and recency
        # outranks a family without a request in the recency window.
        if ($selected) {
            $element.Opacity = 1.0
            $ring = [string]$def.FocusRing
            $element.BorderThickness = New-Object System.Windows.Thickness 2.5
            $plate = [string]$def.ActivePlate
            $glowOpacity = 1.0
            $selectOpacity = 1.0
            $outlineActive = $true
        } elseif ($recent) {
            $element.Opacity = 1.0
            $ring = [string]$def.ActiveRing
            $element.BorderThickness = New-Object System.Windows.Thickness 2
            $plate = [string]$def.IdlePlate
            $glowOpacity = 0.0
            $selectOpacity = 0.0
            $outlineActive = $true
        } else {
            $element.Opacity = 0.32
            $ring = "#FFFFFF"
            $element.BorderThickness = New-Object System.Windows.Thickness 1.5
            $plate = [string]$def.IdlePlate
            $glowOpacity = 0.0
            $selectOpacity = 0.0
            $outlineActive = $false
        }
        $element.BorderBrush = $script:WidgetBrushConverter.ConvertFromString($ring)
        $element.Background = $script:WidgetBrushConverter.ConvertFromString($plate)
        if ($def.ContainsKey("ArtOutline")) {
            $artOutline = $script:Window.FindName([string]$def.ArtOutline)
            if ($null -ne $artOutline) {
                $outline = if ($outlineActive) { [string]$def.ActiveOutline } else { [string]$def.IdleOutline }
                $artOutline.Stroke = $script:WidgetBrushConverter.ConvertFromString($outline)
                $artOutline.StrokeThickness = if ($outlineActive) {
                    [double]$def.ActiveOutlineThickness
                } else {
                    [double]$def.IdleOutlineThickness
                }
            }
        }
        $glow = $script:Window.FindName([string]$def.Glow)
        if ($null -ne $glow) {
            $glow.Opacity = $glowOpacity
        }
        $select = $script:Window.FindName([string]$def.Select)
        if ($null -ne $select) {
            $select.Opacity = $selectOpacity
        }
        $recentText = if ($recent) { "最近 1 分钟有请求" } else { "最近 1 分钟无请求" }
        $stateText = if ($selected) {
            "已选中，再点一次取消（可多选）"
        } elseif ($filtering) {
            "点击加入筛选"
        } else {
            "点击只看该模型"
        }
        $element.ToolTip = "$($def.Name) · $recentText，$stateText"
    }
}

function Set-WidgetModelFilter {
    param([string]$Filter)

    $normalized = ConvertTo-WidgetModelFilterList -Filter $Filter
    if ([string]$script:Settings.ModelFilter -eq $normalized) {
        return
    }
    $script:Settings.ModelFilter = $normalized
    Save-WidgetSettings
    Update-WidgetModeUi
    Set-WidgetMascotState -Families $script:LastActiveFamilies
    Write-WidgetLog -Level "info" -Message "model_filter_changed families=$normalized"
    Refresh-WidgetUsage
}

function Toggle-WidgetModelFilter {
    param([string]$Family)

    $current = @(Get-WidgetModelFilterFamilies -Filter $script:Settings.ModelFilter)
    if ($current -contains $Family) {
        $next = @($current | Where-Object { $_ -ne $Family })
    } else {
        $next = @($current + $Family)
    }
    Set-WidgetModelFilter -Filter ($next -join ",")
}

function Update-WidgetModeUi {
    $mode = [string]$script:Settings.Mode
    $minutes = [int]$script:Settings.RecentMinutes
    if ($null -ne $script:Window) {
        $badge = $script:Window.FindName("ModeBadge")
        $pill = $script:Window.FindName("ModeBadgePill")
        if ($null -ne $badge) {
            $badge.Text = Get-WidgetModeLabel -Settings $script:Settings
            $badge.ToolTip = "当前统计范围：$(Get-WidgetPeriodName -Settings $script:Settings)（右键切换）"
        }
        if ($null -ne $pill -and $null -ne $script:WidgetBrushConverter) {
            if ($mode -eq "recent") {
                $pill.Background = $script:WidgetBrushConverter.ConvertFromString("#3DFF9676")
                if ($null -ne $badge) {
                    $badge.Foreground = $script:WidgetBrushConverter.ConvertFromString("#C25A40")
                }
            } else {
                $pill.Background = $script:WidgetBrushConverter.ConvertFromString("#2E6C7DF0")
                if ($null -ne $badge) {
                    $badge.Foreground = $script:WidgetBrushConverter.ConvertFromString("#5560DC")
                }
            }
        }
    }
    foreach ($ref in @($script:ModeItemRefs)) {
        $checked = $ref.Kind -eq $mode
        if ($ref.IsWpf) {
            $ref.Item.IsChecked = $checked
            if ($ref.Kind -eq "recent") {
                $ref.Item.Header = "统计最近 $minutes 分钟"
            }
        } else {
            $ref.Item.Checked = $checked
            if ($ref.Kind -eq "recent") {
                $ref.Item.Text = "统计最近 $minutes 分钟"
            }
        }
    }
    foreach ($ref in @($script:PresetItemRefs)) {
        $selected = [int]$ref.Minutes -eq $minutes
        if ($ref.IsWpf) {
            $ref.Item.IsChecked = $selected
        } else {
            $ref.Item.Checked = $selected
        }
    }
    $filterFamilies = @(Get-WidgetModelFilterFamilies -Filter $script:Settings.ModelFilter)
    foreach ($ref in @($script:ModelFilterItemRefs)) {
        $selected = if ($ref.Kind -eq "all") {
            $filterFamilies.Count -eq 0
        } else {
            $filterFamilies -contains $ref.Kind
        }
        if ($ref.IsWpf) {
            $ref.Item.IsChecked = $selected
        } else {
            $ref.Item.Checked = $selected
        }
    }
}

function Set-WidgetMode {
    param(
        [ValidateSet("today", "recent")]
        [string]$Mode
    )

    if ([string]$script:Settings.Mode -eq $Mode) {
        return
    }
    $script:Settings.Mode = $Mode
    Save-WidgetSettings
    Update-WidgetModeUi
    Write-WidgetLog -Level "info" -Message "mode_changed mode=$Mode recent_minutes=$($script:Settings.RecentMinutes)"
    Refresh-WidgetUsage
}

function Toggle-WidgetRecentMode {
    if ([string]$script:Settings.Mode -eq "recent") {
        Set-WidgetMode -Mode "today"
    } else {
        Set-WidgetMode -Mode "recent"
    }
}

function Set-WidgetRecentMinutes {
    param(
        [int]$Minutes,
        [bool]$Activate = $true
    )

    $clamped = [int][math]::Min(
        $script:WidgetMaxRecentMinutes,
        [math]::Max($script:WidgetMinRecentMinutes, $Minutes)
    )
    $modeBefore = [string]$script:Settings.Mode
    $minutesBefore = [int]$script:Settings.RecentMinutes
    $script:Settings.RecentMinutes = $clamped
    if ($Activate) {
        $script:Settings.Mode = "recent"
    }
    Save-WidgetSettings
    Update-WidgetModeUi
    Write-WidgetLog -Level "info" -Message "recent_minutes_changed minutes=$clamped mode=$($script:Settings.Mode)"
    if ($clamped -ne $minutesBefore -or [string]$script:Settings.Mode -ne $modeBefore) {
        Refresh-WidgetUsage
    }
}

function Show-WidgetMinutesDialog {
    $current = [int]$script:Settings.RecentMinutes
    $prompt = "请输入「最近 N 分钟」的分钟数（$($script:WidgetMinRecentMinutes) 到 $($script:WidgetMaxRecentMinutes)）："
    try {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        $answer = [Microsoft.VisualBasic.Interaction]::InputBox($prompt, "悬浮框统计时长", [string]$current)
    } catch {
        Write-WidgetLog -Level "warn" -Message "minutes_dialog_failed error=$($_.Exception.Message)"
        return
    }
    if ([string]::IsNullOrWhiteSpace($answer)) {
        return
    }
    $minutes = 0
    if (-not [int]::TryParse(([string]$answer).Trim(), [ref]$minutes)) {
        Write-WidgetLog -Level "warn" -Message "minutes_dialog_invalid input=$answer"
        return
    }
    Set-WidgetRecentMinutes -Minutes $minutes -Activate $true
}

function Set-WidgetTextRows {
    param(
        [string]$Row1,
        [string]$Row2,
        [string]$State,
        [string]$RateToolTip,
        [string]$DetailToolTip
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
            $tokenValue = $Matches[1]
            $cacheValue = "缓存 $($Matches[2])"
        } elseif ($Row1 -match "^Token 暂不可用 · 缓存 (.+)$") {
            $tokenValue = "暂不可用"
            $cacheValue = "缓存 $($Matches[1])"
        }
        if ($token) {
            $token.Text = $tokenValue
            if (-not [string]::IsNullOrWhiteSpace($DetailToolTip)) {
                $token.ToolTip = $DetailToolTip
            }
        }
        if ($cache) {
            $cache.Text = $cacheValue
            if (-not [string]::IsNullOrWhiteSpace($DetailToolTip)) {
                $cache.ToolTip = $DetailToolTip
            }
        }
        if ($secondary) {
            $secondary.Text = $Row2
            $secondary.ToolTip = $RateToolTip
        }
        Update-WidgetModeUi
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
        if (-not (Test-Path -LiteralPath $script:HiddenLauncherPath)) {
            throw "Hidden launcher was not found at $script:HiddenLauncherPath"
        }
        $escapedManagerPath = $managerPath.Replace('"', '\"')
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $script:HiddenLauncherPath
        $startInfo.Arguments = "dashboard-start `"$escapedManagerPath`""
        $startInfo.WorkingDirectory = $script:WidgetRoot
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        [System.Diagnostics.Process]::Start($startInfo) | Out-Null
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

function Refresh-WidgetActivity {
    if ($script:Exiting) {
        return
    }
    try {
        # Recency is anchored to real request timestamps on the dashboard, so it
        # stays independent of the selected statistics window and family filter.
        $uri = "$script:ApiBaseUrl/api/activity?window=$script:WidgetActivityWindowSeconds"
        $response = $script:HttpClient.GetAsync($uri).GetAwaiter().GetResult()
        $response.EnsureSuccessStatusCode() | Out-Null
        $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $activity = ConvertFrom-WidgetActivityJson -Json $json
        $families = @($activity.Families)
        $previous = (@($script:LastActiveFamilies) -join ",")
        Set-WidgetMascotState -Families $families
        if ($previous -ne ($families -join ",")) {
            $changeMessage = "activity_changed window_seconds=$($activity.WindowSeconds) recent_models=$(@($activity.Models) -join ',') recent_families=$($families -join ',') latest_request_at=$($activity.LatestRequestAt)"
            Write-WidgetLog -Level "info" -Message $changeMessage
        }
    } catch {
        $message = $_.Exception.Message.Replace("`r", " ").Replace("`n", " ")
        Write-WidgetLog -Level "warn" -Message "activity_failed error=$message"
    }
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
        $periodName = Get-WidgetPeriodName -Settings $script:Settings
        $filterLabel = Get-WidgetModelFilterLabel -Filter $script:Settings.ModelFilter
        if ([string]$script:Settings.Mode -eq "recent") {
            $recentMinutes = [int]$script:Settings.RecentMinutes
            $uri = "$script:ApiBaseUrl/api/usage?window=${recentMinutes}m"
        } else {
            $uri = "$script:ApiBaseUrl/api/usage?start=$today&end=$today"
        }
        $filterFamilies = ConvertTo-WidgetModelFilterList -Filter $script:Settings.ModelFilter
        if ($filterFamilies) {
            $uri = "$uri&family=$filterFamilies"
        }
        $tooltipPrefix = if ($filterLabel) { "$periodName · $filterLabel 用量" } else { "$periodName 用量" }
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
            $detailToolTip = Get-WidgetDetailToolTip -Usage $usage -Prefix $tooltipPrefix
            $script:LastUsage = $usage
            $script:LastSuccessAt = (Get-Date).ToUniversalTime().ToString("o")
            # Avatar recency comes from request timestamps, never from period totals.
            Refresh-WidgetActivity
            Set-WidgetTextRows `
                -Row1 $rows.Row1 `
                -Row2 $rows.Row2 `
                -State "connected" `
                -RateToolTip $rateToolTip `
                -DetailToolTip $detailToolTip
            Write-WidgetLog -Level "info" -Message "refresh_ok period=$periodName family_filter=$filterFamilies total_tokens=$($usage.TotalTokens) cache_hit_rate=$($usage.CacheHitRate) cost_cny=$($usage.CostCny) usd_to_cny=$($usage.RateCny) rate_source=$($usage.RateSource) rate_state=$($usage.RateState)"
        } catch {
            $message = $_.Exception.Message.Replace("`r", " ").Replace("`n", " ")
            Write-WidgetLog -Level "warn" -Message "refresh_failed period=$periodName error=$message"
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
        Mode = [string]$script:Settings.Mode
        RecentMinutes = [int]$script:Settings.RecentMinutes
        ModelFilter = [string]$script:Settings.ModelFilter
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
    Sync-WidgetLifecycleStateIfChanged
    if ($script:ManuallyHidden) {
        return
    }
    # Keep the widget visible while one of its menus is open.
    if ($script:MenuOpen) {
        $script:HideDeadline = $null
        return
    }
    # While visible with no docking behavior to watch, skip native polling entirely.
    if (-not $script:IsHidden -and -not $script:Dragging -and ($script:Settings.Pinned -or $script:Settings.Edge -eq "none")) {
        $script:HideDeadline = $null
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
        $badgeBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 108, 125, 240))
        $whitePen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 255, 246, 238)), 2.4
        $ringPen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(210, 255, 255, 255)), 1.6
        try {
            $graphics.FillEllipse($badgeBrush, 1, 1, 30, 30)
            $graphics.DrawEllipse($ringPen, 1.6, 1.6, 28.8, 28.8)
            $graphics.DrawLine($whitePen, 8, 23, 8, 18)
            $graphics.DrawLine($whitePen, 14, 23, 14, 13)
            $graphics.DrawLine($whitePen, 20, 23, 20, 9)
            $graphics.DrawLine($whitePen, 6, 25, 25, 25)
        } finally {
            $badgeBrush.Dispose()
            $whitePen.Dispose()
            $ringPen.Dispose()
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

    $script:TrayAutoFollowMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem "自动跟随 CC Switch"
    $script:TrayAutoFollowMenuItem.CheckOnClick = $false
    $script:TrayAutoFollowMenuItem.Add_Click({ Toggle-WidgetAutoFollow })

    $script:TrayHideMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem "隐藏悬浮框（看板继续运行）"
    $script:TrayHideMenuItem.Add_Click({ Set-WidgetManualHiddenState -Hidden $true })

    $script:TrayShowMenuItem = New-Object System.Windows.Forms.ToolStripMenuItem "显示悬浮框"
    $script:TrayShowMenuItem.Add_Click({ Set-WidgetManualHiddenState -Hidden $false })

    $refreshItem = New-Object System.Windows.Forms.ToolStripMenuItem "立即刷新"
    $refreshItem.Add_Click({ Refresh-WidgetUsage })

    $openItem = New-Object System.Windows.Forms.ToolStripMenuItem "打开完整看板"
    $openItem.Add_Click({ Open-Dashboard })

    $resetItem = New-Object System.Windows.Forms.ToolStripMenuItem "重置位置"
    $resetItem.Add_Click({ Reset-WidgetPosition })

    $shutdownItem = New-Object System.Windows.Forms.ToolStripMenuItem "完全关闭看板后台"
    $shutdownItem.Add_Click({ Invoke-WidgetFullBackgroundShutdown })

    $todayItem = New-Object System.Windows.Forms.ToolStripMenuItem "统计今日"
    $todayItem.CheckOnClick = $false
    $todayItem.Add_Click({ Set-WidgetMode -Mode "today" })

    $recentItem = New-Object System.Windows.Forms.ToolStripMenuItem "统计最近 5 分钟"
    $recentItem.CheckOnClick = $false
    $recentItem.Add_Click({ Toggle-WidgetRecentMode })

    $minutesMenu = New-Object System.Windows.Forms.ToolStripMenuItem "最近时长"
    foreach ($preset in @($script:RecentMinutePresets)) {
        $presetItem = New-Object System.Windows.Forms.ToolStripMenuItem
        $presetItem.Text = if ($preset -ge 60 -and ($preset % 60) -eq 0) { "$($preset / 60) 小时（$preset 分钟）" } else { "$preset 分钟" }
        $presetItem.CheckOnClick = $false
        $presetItem.Tag = $preset
        $presetItem.Add_Click({
            $value = [int]$this.Tag
            Set-WidgetRecentMinutes -Minutes $value -Activate $true
        })
        $minutesMenu.DropDownItems.Add($presetItem) | Out-Null
        $script:PresetItemRefs += @{ Minutes = $preset; Item = $presetItem; IsWpf = $false }
    }
    $minutesMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $customItem = New-Object System.Windows.Forms.ToolStripMenuItem "自定义…"
    $customItem.Add_Click({ Show-WidgetMinutesDialog })
    $minutesMenu.DropDownItems.Add($customItem) | Out-Null

    $script:ModeItemRefs += @{ Kind = "today"; Item = $todayItem; IsWpf = $false }
    $script:ModeItemRefs += @{ Kind = "recent"; Item = $recentItem; IsWpf = $false }

    $filterMenu = New-Object System.Windows.Forms.ToolStripMenuItem "模型筛选（可多选）"
    $allFilterItem = New-Object System.Windows.Forms.ToolStripMenuItem "全部模型"
    $allFilterItem.CheckOnClick = $false
    $allFilterItem.Tag = "all"
    $allFilterItem.Add_Click({ Set-WidgetModelFilter -Filter "" })
    $filterMenu.DropDownItems.Add($allFilterItem) | Out-Null
    $filterMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $script:ModelFilterItemRefs += @{ Kind = "all"; Item = $allFilterItem; IsWpf = $false }
    foreach ($family in @($script:WidgetModelFamilies)) {
        $familyItem = New-Object System.Windows.Forms.ToolStripMenuItem (Get-WidgetModelFilterName -Family $family)
        $familyItem.CheckOnClick = $false
        $familyItem.Tag = $family
        $familyItem.Add_Click({ Toggle-WidgetModelFilter -Family ([string]$this.Tag) })
        $filterMenu.DropDownItems.Add($familyItem) | Out-Null
        $script:ModelFilterItemRefs += @{ Kind = $family; Item = $familyItem; IsWpf = $false }
    }

    $menu.Items.Add($script:PinMenuItem) | Out-Null
    $menu.Items.Add($script:TrayAutoFollowMenuItem) | Out-Null
    $menu.Items.Add($script:TrayHideMenuItem) | Out-Null
    $menu.Items.Add($script:TrayShowMenuItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $menu.Items.Add($todayItem) | Out-Null
    $menu.Items.Add($recentItem) | Out-Null
    $menu.Items.Add($minutesMenu) | Out-Null
    $menu.Items.Add($filterMenu) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $menu.Items.Add($refreshItem) | Out-Null
    $menu.Items.Add($openItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $menu.Items.Add($resetItem) | Out-Null
    $menu.Items.Add($shutdownItem) | Out-Null
    $script:NotifyIcon.ContextMenuStrip = $menu
    $script:NotifyIcon.Add_DoubleClick({ Open-Dashboard })
    Update-WidgetModeUi
    Update-WidgetCue
}

function New-WidgetContextItem {
    param(
        [string]$Header,
        [scriptblock]$OnClick,
        [switch]$Checkable,
        [switch]$SeparatorBefore
    )

    $item = New-Object System.Windows.Controls.MenuItem
    $item.Header = $Header
    $item.FontFamily = New-Object System.Windows.Media.FontFamily "Microsoft YaHei UI"
    $item.FontSize = 12
    $item.Padding = New-Object System.Windows.Thickness 8, 5, 12, 5
    if ($Checkable) {
        $item.IsCheckable = $true
    }
    if ($SeparatorBefore) {
        $item.Margin = New-Object System.Windows.Thickness 0, 4, 0, 0
    }
    if ($null -ne $OnClick) {
        $item.Add_Click($OnClick)
    }
    return $item
}

function Initialize-WidgetContextMenu {
    if ($null -eq $script:Window) {
        return
    }
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.FontFamily = New-Object System.Windows.Media.FontFamily "Microsoft YaHei UI"
    $menu.FontSize = 12
    $menu.HasDropShadow = $false
    if ($null -ne $script:WidgetBrushConverter) {
        $menu.Background = $script:WidgetBrushConverter.ConvertFromString("#FFFCF9FF")
        $menu.BorderBrush = $script:WidgetBrushConverter.ConvertFromString("#E0D8FA")
        $menu.Foreground = $script:WidgetBrushConverter.ConvertFromString("#30356E")
    }

    $script:WidgetPinMenuItem = New-WidgetContextItem -Header "固定显示" -Checkable -OnClick { Toggle-WidgetPinned }
    $script:WidgetAutoFollowMenuItem = New-WidgetContextItem -Header "自动跟随 CC Switch" -Checkable -OnClick { Toggle-WidgetAutoFollow }
    $script:WidgetHideMenuItem = New-WidgetContextItem -Header "隐藏悬浮框（看板继续运行）" -OnClick { Set-WidgetManualHiddenState -Hidden $true }
    $script:WidgetShowMenuItem = New-WidgetContextItem -Header "显示悬浮框" -OnClick { Set-WidgetManualHiddenState -Hidden $false }
    $refreshItem = New-WidgetContextItem -Header "立即刷新" -OnClick { Refresh-WidgetUsage }
    $openItem = New-WidgetContextItem -Header "打开完整看板" -OnClick { Open-Dashboard }
    $resetItem = New-WidgetContextItem -Header "重置位置" -Checkable:$false -SeparatorBefore -OnClick { Reset-WidgetPosition }
    $shutdownItem = New-WidgetContextItem -Header "完全关闭看板后台" -OnClick { Invoke-WidgetFullBackgroundShutdown }

    $todayItem = New-WidgetContextItem -Header "统计今日" -Checkable -OnClick { Set-WidgetMode -Mode "today" }
    $recentItem = New-WidgetContextItem -Header "统计最近 5 分钟" -Checkable -OnClick { Toggle-WidgetRecentMode }
    $minutesItem = New-WidgetContextItem -Header "最近时长"
    foreach ($preset in @($script:RecentMinutePresets)) {
        $presetLabel = if ($preset -ge 60 -and ($preset % 60) -eq 0) { "$($preset / 60) 小时（$preset 分钟）" } else { "$preset 分钟" }
        $presetItem = New-WidgetContextItem -Checkable -Header $presetLabel
        $presetItem.Tag = $preset
        $presetItem.Add_Click({ Set-WidgetRecentMinutes -Minutes ([int]$this.Tag) -Activate $true })
        $minutesItem.Items.Add($presetItem) | Out-Null
        $script:PresetItemRefs += @{ Minutes = $preset; Item = $presetItem; IsWpf = $true }
    }
    $customItem = New-WidgetContextItem -Header "自定义…" -OnClick { Show-WidgetMinutesDialog }
    $minutesItem.Items.Add($customItem) | Out-Null

    $script:ModeItemRefs += @{ Kind = "today"; Item = $todayItem; IsWpf = $true }
    $script:ModeItemRefs += @{ Kind = "recent"; Item = $recentItem; IsWpf = $true }

    $filterItem = New-WidgetContextItem -Header "模型筛选（可多选）"
    $allFilterItem = New-WidgetContextItem -Header "全部模型" -Checkable
    $allFilterItem.Tag = "all"
    $allFilterItem.Add_Click({ Set-WidgetModelFilter -Filter "" })
    $filterItem.Items.Add($allFilterItem) | Out-Null
    $filterItem.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $script:ModelFilterItemRefs += @{ Kind = "all"; Item = $allFilterItem; IsWpf = $true }
    foreach ($family in @($script:WidgetModelFamilies)) {
        $familyItem = New-WidgetContextItem -Checkable -Header (Get-WidgetModelFilterName -Family $family)
        $familyItem.Tag = $family
        $familyItem.Add_Click({ Toggle-WidgetModelFilter -Family ([string]$this.Tag) })
        $filterItem.Items.Add($familyItem) | Out-Null
        $script:ModelFilterItemRefs += @{ Kind = $family; Item = $familyItem; IsWpf = $true }
    }

    $menu.Items.Add($script:WidgetPinMenuItem) | Out-Null
    $menu.Items.Add($script:WidgetAutoFollowMenuItem) | Out-Null
    $menu.Items.Add($script:WidgetHideMenuItem) | Out-Null
    $menu.Items.Add($script:WidgetShowMenuItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $menu.Items.Add($todayItem) | Out-Null
    $menu.Items.Add($recentItem) | Out-Null
    $menu.Items.Add($minutesItem) | Out-Null
    $menu.Items.Add($filterItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $menu.Items.Add($refreshItem) | Out-Null
    $menu.Items.Add($openItem) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $menu.Items.Add($resetItem) | Out-Null
    $menu.Items.Add($shutdownItem) | Out-Null
    $menu.Add_Opened({
        $script:MenuOpen = $true
        Update-WidgetLifecycleMenuState
    })
    $menu.Add_Closed({
        $script:MenuOpen = $false
        if (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none") {
            $script:HideDeadline = (Get-WidgetTickMilliseconds) + 650
        }
    })
    $script:WidgetMenu = $menu
    $script:Window.ContextMenu = $menu
    Update-WidgetModeUi
    Set-WidgetMascotState -Families $script:LastActiveFamilies
    Update-WidgetCue
}

function Initialize-WidgetWindow {
    $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CC Switch Usage Widget"
        Width="168"
        Height="58"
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
            BorderBrush="#D9FFFFFF"
            BorderThickness="1"
            SnapsToDevicePixels="True">
        <Border.Background>
            <RadialGradientBrush GradientOrigin="0.04,0.0" Center="0.04,0.0" RadiusX="1.35" RadiusY="1.9">
                <GradientStop Color="#FAFFFFFF" Offset="0" />
                <GradientStop Color="#F0EEF2FF" Offset="0.5" />
                <GradientStop Color="#F4FFE7EA" Offset="1" />
            </RadialGradientBrush>
        </Border.Background>
        <Grid Margin="8,5,7,5">
            <Grid.RowDefinitions>
                <RowDefinition Height="24" />
                <RowDefinition Height="*" />
            </Grid.RowDefinitions>
            <Rectangle Grid.RowSpan="2"
                       Height="1"
                       Margin="12,0,12,0"
                       VerticalAlignment="Top"
                       Fill="#CCFFFFFF"
                       IsHitTestVisible="False" />
            <Grid Grid.Row="0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="5" />
                    <ColumnDefinition Width="*" />
                    <ColumnDefinition Width="Auto" />
                </Grid.ColumnDefinitions>
                <Rectangle x:Name="PinCue"
                           Grid.Column="0"
                           Width="3"
                           Height="14"
                           RadiusX="1.5"
                           RadiusY="1.5"
                           HorizontalAlignment="Left"
                           VerticalAlignment="Center"
                           Fill="#8E9AF2"
                           Opacity="0.55"
                           ToolTip="自动隐藏" />
                <TextBlock x:Name="TokenText"
                           Grid.Column="1"
                           Margin="1,0,0,0"
                           VerticalAlignment="Center"
                           FontSize="13"
                           FontWeight="SemiBold"
                           Foreground="#30356E"
                           Text="获取中"
                           TextTrimming="CharacterEllipsis"
                           AutomationProperties.Name="总 Token" />
                <StackPanel Grid.Column="2"
                            Margin="3,0,0,0"
                            Orientation="Horizontal"
                            VerticalAlignment="Center">
                    <Grid Width="16" Height="16">
                        <Ellipse x:Name="MascotDsGlow"
                                 Margin="-3"
                                 Opacity="0"
                                 IsHitTestVisible="False">
                            <Ellipse.Fill>
                                <RadialGradientBrush>
                                    <GradientStop Color="#00405FE8" Offset="0.62" />
                                    <GradientStop Color="#40405FE8" Offset="0.9" />
                                    <GradientStop Color="#00405FE8" Offset="1" />
                                </RadialGradientBrush>
                            </Ellipse.Fill>
                        </Ellipse>
                        <Ellipse x:Name="MascotDsSelect"
                                 Margin="-2"
                                 Stroke="#FFFFFF"
                                 StrokeThickness="1.2"
                                 Opacity="0"
                                 IsHitTestVisible="False" />
                        <Border x:Name="MascotDs"
                                Width="16"
                                Height="16"
                                CornerRadius="8"
                                Background="#DCE8FF"
                                BorderBrush="#FFFFFF"
                                BorderThickness="1.5"
                                Opacity="0.32"
                                ToolTip="DeepSeek · 点击筛选">
                            <Viewbox Stretch="Uniform">
                                <Canvas Width="24" Height="24">
                                    <Ellipse Canvas.Left="2" Canvas.Top="2" Width="20" Height="21" Fill="#5B7AE6" />
                                    <Ellipse Canvas.Left="5.5" Canvas.Top="8.5" Width="13" Height="12.5" Fill="#FFEADF" />
                                    <Path Data="M3,12 C3,5.5 7,2.5 12,2.5 C17,2.5 21,5.5 21,12 C19,8.5 16.5,7.5 14,7.5 C14,9.5 12.5,10.5 11,10.5 C11,8.5 10.2,6.5 9.2,5.5 C8,8.5 6,10.5 3,12 Z" Fill="#5674E6" />
                                    <Path Data="M4,7.5 C6.5,1.5 17.5,1.5 20,7.5" Stroke="#FFFFFF" StrokeThickness="3" StrokeStartLineCap="Round" StrokeEndLineCap="Round" />
                                    <Ellipse Canvas.Left="7.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#263A99" />
                                    <Ellipse Canvas.Left="14.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#263A99" />
                                </Canvas>
                            </Viewbox>
                        </Border>
                    </Grid>
                    <Grid Width="16" Height="16" Margin="-5,0,0,0">
                        <Ellipse x:Name="MascotClaudeGlow"
                                 Margin="-3"
                                 Opacity="0"
                                 IsHitTestVisible="False">
                            <Ellipse.Fill>
                                <RadialGradientBrush>
                                    <GradientStop Color="#00F47026" Offset="0.62" />
                                    <GradientStop Color="#40F47026" Offset="0.9" />
                                    <GradientStop Color="#00F47026" Offset="1" />
                                </RadialGradientBrush>
                            </Ellipse.Fill>
                        </Ellipse>
                        <Ellipse x:Name="MascotClaudeSelect"
                                 Margin="-2"
                                 Stroke="#FFFFFF"
                                 StrokeThickness="1.2"
                                 Opacity="0"
                                 IsHitTestVisible="False" />
                        <Border x:Name="MascotClaude"
                                Width="16"
                                Height="16"
                                CornerRadius="8"
                                Background="#FFE8D9"
                                BorderBrush="#FFFFFF"
                                BorderThickness="1.5"
                                Opacity="0.32"
                                ToolTip="Claude · 点击筛选">
                            <Viewbox Stretch="Uniform">
                                <Canvas Width="24" Height="24">
                                    <Ellipse Canvas.Left="2" Canvas.Top="2" Width="20" Height="21" Fill="#FF8A4C" />
                                    <Ellipse Canvas.Left="5.5" Canvas.Top="8.5" Width="13" Height="12.5" Fill="#FFEADF" />
                                    <Path Data="M3,12.5 C3,5.5 7,2.5 12,2.5 C17,2.5 21,5.5 21,12.5 C19,9 16,7.5 13.5,7.5 C13.5,9.5 12,10.5 10.5,10.5 C10.5,8.5 9.5,6.5 8.5,5.5 C7.2,8.5 5.5,10.5 3,12.5 Z" Fill="#F2743B" />
                                    <Ellipse Canvas.Left="15.5" Canvas.Top="1" Width="6.2" Height="6.2" Fill="#FFC857" />
                                    <Ellipse Canvas.Left="17.4" Canvas.Top="2.9" Width="2.4" Height="2.4" Fill="#E8931A" />
                                    <Ellipse Canvas.Left="7.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#A8451C" />
                                    <Ellipse Canvas.Left="14.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#A8451C" />
                                </Canvas>
                            </Viewbox>
                        </Border>
                    </Grid>
                    <Grid Width="16" Height="16" Margin="-5,0,0,0">
                        <Ellipse x:Name="MascotGptGlow"
                                 Margin="-3"
                                 Opacity="0"
                                 IsHitTestVisible="False">
                            <Ellipse.Fill>
                                <RadialGradientBrush>
                                    <GradientStop Color="#007C52E8" Offset="0.62" />
                                    <GradientStop Color="#407C52E8" Offset="0.9" />
                                    <GradientStop Color="#007C52E8" Offset="1" />
                                </RadialGradientBrush>
                            </Ellipse.Fill>
                        </Ellipse>
                        <Ellipse x:Name="MascotGptSelect"
                                 Margin="-2"
                                 Stroke="#FFFFFF"
                                 StrokeThickness="1.2"
                                 Opacity="0"
                                 IsHitTestVisible="False" />
                        <Border x:Name="MascotGpt"
                                Width="16"
                                Height="16"
                                CornerRadius="8"
                                Background="#E4D9FF"
                                BorderBrush="#FFFFFF"
                                BorderThickness="1.5"
                                Opacity="0.32"
                                ToolTip="GPT · 点击筛选">
                            <Viewbox Stretch="Uniform">
                                <Canvas Width="24" Height="24">
                                    <Path Data="M5.5,6.8 L6.8,1.2 L10.4,4 Z" Fill="#EFD7A6" />
                                    <Path Data="M18.5,6.8 L17.2,1.2 L13.6,4 Z" Fill="#EFD7A6" />
                                    <Ellipse x:Name="MascotGptBody" Canvas.Left="2" Canvas.Top="3" Width="20" Height="20" Fill="#FCF9FF" Stroke="#C9B6F5" StrokeThickness="1.2" />
                                    <Ellipse Canvas.Left="5.5" Canvas.Top="9" Width="13" Height="12" Fill="#FFF0E8" />
                                    <Path Data="M3.5,13 C3.5,6.5 7,3.5 12,3.5 C17,3.5 20.5,6.5 20.5,13 C18.5,9.5 16,8.5 13.5,8.5 C13.5,10.5 12,11.5 10.5,11.5 C10.5,9.5 9.5,7.5 8.5,6.5 C7.2,9.5 5.5,11.5 3.5,13 Z" Fill="#FFFFFF" Stroke="#D6C8F8" StrokeThickness="0.8" />
                                    <Ellipse Canvas.Left="7.3" Canvas.Top="13.5" Width="2.4" Height="3.2" Fill="#8B6FE6" />
                                    <Ellipse Canvas.Left="14.3" Canvas.Top="13.5" Width="2.4" Height="3.2" Fill="#8B6FE6" />
                                </Canvas>
                            </Viewbox>
                        </Border>
                    </Grid>
                    <Grid Width="16" Height="16" Margin="-5,0,0,0">
                        <Ellipse x:Name="MascotGrokGlow"
                                 Margin="-3"
                                 Opacity="0"
                                 IsHitTestVisible="False">
                            <Ellipse.Fill>
                                <RadialGradientBrush>
                                    <GradientStop Color="#003F3F4C" Offset="0.62" />
                                    <GradientStop Color="#403F3F4C" Offset="0.9" />
                                    <GradientStop Color="#003F3F4C" Offset="1" />
                                </RadialGradientBrush>
                            </Ellipse.Fill>
                        </Ellipse>
                        <Ellipse x:Name="MascotGrokSelect"
                                 Margin="-2"
                                 Stroke="#FFFFFF"
                                 StrokeThickness="1.2"
                                 Opacity="0"
                                 IsHitTestVisible="False" />
                        <Border x:Name="MascotGrok"
                                Width="16"
                                Height="16"
                                CornerRadius="8"
                                Background="#DADAE3"
                                BorderBrush="#FFFFFF"
                                BorderThickness="1.5"
                                Opacity="0.32"
                                ToolTip="Grok · 点击筛选">
                            <Viewbox Stretch="Uniform">
                                <Canvas Width="24" Height="24">
                                    <Ellipse Canvas.Left="2" Canvas.Top="2" Width="20" Height="21" Fill="#2B2B33" />
                                    <Ellipse Canvas.Left="5.5" Canvas.Top="8.5" Width="13" Height="12.5" Fill="#F4EDE6" />
                                    <Path Data="M3,12 C3,5.5 7,2.5 12,2.5 C17,2.5 21,5.5 21,12 C19,8.5 16.5,7.5 14,7.5 C14,9.5 12.5,10.5 11,10.5 C11,8.5 10.2,6.5 9.2,5.5 C8,8.5 6,10.5 3,12 Z" Fill="#1C1C24" />
                                    <Path Data="M6.5,11.2 L9.4,9.2 M17.5,11.2 L14.6,9.2" Stroke="#E8E8F2" StrokeThickness="1.6" StrokeStartLineCap="Round" StrokeEndLineCap="Round" />
                                    <Ellipse Canvas.Left="7.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#1C1C24" />
                                    <Ellipse Canvas.Left="14.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#1C1C24" />
                                </Canvas>
                            </Viewbox>
                        </Border>
                    </Grid>
                    <Grid Width="16" Height="16" Margin="-5,0,0,0">
                        <Ellipse x:Name="MascotGeminiGlow"
                                 Margin="-3"
                                 Opacity="0"
                                 IsHitTestVisible="False">
                            <Ellipse.Fill>
                                <RadialGradientBrush>
                                    <GradientStop Color="#007A3FE0" Offset="0.62" />
                                    <GradientStop Color="#407A3FE0" Offset="0.9" />
                                    <GradientStop Color="#007A3FE0" Offset="1" />
                                </RadialGradientBrush>
                            </Ellipse.Fill>
                        </Ellipse>
                        <Ellipse x:Name="MascotGeminiSelect"
                                 Margin="-2"
                                 Stroke="#FFFFFF"
                                 StrokeThickness="1.2"
                                 Opacity="0"
                                 IsHitTestVisible="False" />
                        <Border x:Name="MascotGemini"
                                Width="16"
                                Height="16"
                                CornerRadius="8"
                                Background="#E6D8FF"
                                BorderBrush="#FFFFFF"
                                BorderThickness="1.5"
                                Opacity="0.32"
                                ToolTip="Gemini · 点击筛选">
                            <Viewbox Stretch="Uniform">
                                <Canvas Width="24" Height="24">
                                    <Ellipse Canvas.Left="2" Canvas.Top="2" Width="20" Height="21" Fill="#5B2E9E" />
                                    <Ellipse Canvas.Left="5.5" Canvas.Top="8.5" Width="13" Height="12.5" Fill="#FFEADF" />
                                    <Path Data="M3,12.5 C3,5.5 7,2.5 12,2.5 C17,2.5 21,5.5 21,12.5 C19,9 16,7.5 13.5,7.5 C13.5,9.5 12,10.5 10.5,10.5 C10.5,8.5 9.5,6.5 8.5,5.5 C7.2,8.5 5.5,10.5 3,12.5 Z" Fill="#7C3FD1" />
                                    <Path Data="M18.2,0.8 L19.3,3.1 L21.6,4.2 L19.3,5.3 L18.2,7.6 L17.1,5.3 L14.8,4.2 L17.1,3.1 Z" Fill="#FFE08A" />
                                    <Ellipse Canvas.Left="7.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#3E1F7A" />
                                    <Ellipse Canvas.Left="14.3" Canvas.Top="13" Width="2.4" Height="3.2" Fill="#3E1F7A" />
                                </Canvas>
                            </Viewbox>
                        </Border>
                    </Grid>
                </StackPanel>
            </Grid>
            <Grid Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="3" Margin="5,0,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*" />
                    <ColumnDefinition Width="Auto" />
                    <ColumnDefinition Width="Auto" />
                </Grid.ColumnDefinitions>
                <TextBlock x:Name="SecondaryText"
                           Grid.Column="0"
                           VerticalAlignment="Center"
                           FontSize="10"
                           FontWeight="SemiBold"
                           Foreground="#E0705A"
                           Text="≈ ¥— · 正在连接本地看板"
                           TextTrimming="CharacterEllipsis"
                           AutomationProperties.Name="估算人民币费用" />
                <Border Grid.Column="1"
                        Margin="3,0,0,0"
                        Padding="3,0,3,1"
                        VerticalAlignment="Center"
                        CornerRadius="7"
                        Background="#2E6C7DF0">
                    <TextBlock x:Name="CacheText"
                               VerticalAlignment="Center"
                               FontSize="9.5"
                               FontWeight="SemiBold"
                               Foreground="#5560DC"
                               Text="缓存 —"
                               TextTrimming="CharacterEllipsis"
                               AutomationProperties.Name="缓存命中率" />
                </Border>
                <Border x:Name="ModeBadgePill"
                        Grid.Column="2"
                        Margin="3,0,0,0"
                        Padding="3,0,3,1"
                        VerticalAlignment="Center"
                        CornerRadius="7"
                        Background="#2E6C7DF0">
                    <TextBlock x:Name="ModeBadge"
                               VerticalAlignment="Center"
                               FontSize="9.5"
                               FontWeight="SemiBold"
                               Foreground="#5560DC"
                               Text="今日"
                               AutomationProperties.Name="统计范围" />
                </Border>
            </Grid>
        </Grid>
    </Border>
</Window>
"@

    $script:Window = [System.Windows.Markup.XamlReader]::Parse($xaml)
    foreach ($controlName in $script:MascotDefinitions.Keys) {
        $mascot = $script:Window.FindName($controlName)
        if ($null -eq $mascot) {
            continue
        }
        $mascot.Cursor = [System.Windows.Input.Cursors]::Hand
        $mascot.Tag = $script:MascotDefinitions[$controlName].Family
        $mascot.Add_MouseLeftButtonDown({
            param($sender, $eventArgs)
            $eventArgs.Handled = $true
            Toggle-WidgetModelFilter -Family ([string]$sender.Tag)
        })
    }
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

    $script:ActivityTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:ActivityTimer.Interval = [TimeSpan]::FromSeconds(15)
    $script:ActivityTimer.Add_Tick({
        Refresh-WidgetActivity
    })
    $script:ActivityTimer.Start()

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
        if ($script:ActivityTimer) {
            $script:ActivityTimer.Stop()
        }
        if ($script:InteractionTimer) {
            $script:InteractionTimer.Stop()
        }
        if ($script:DisplaySettingsHandler) {
            [Microsoft.Win32.SystemEvents]::remove_DisplaySettingsChanged($script:DisplaySettingsHandler)
        }
        if ($script:LifecycleWatcher) {
            $script:LifecycleWatcher.EnableRaisingEvents = $false
            if ($script:LifecycleWatcherHandler) {
                $script:LifecycleWatcher.Remove_Changed($script:LifecycleWatcherHandler)
                $script:LifecycleWatcher.Remove_Created($script:LifecycleWatcherHandler)
            }
            $script:LifecycleWatcher.Dispose()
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
    $script:LifecycleSettings = Read-LifecycleSettings -Path $script:LifecycleSettingsPath
    if ($script:LifecycleSettings.FullShutdown) {
        Write-WidgetLog -Level "info" -Message "widget_start_skipped_full_shutdown"
        $script:Mutex.Dispose()
        exit 0
    }
    $script:ManuallyHidden = [bool]$script:LifecycleSettings.ManualHidden
    $script:HttpClient = New-Object System.Net.Http.HttpClient
    $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(3)
    $script:HttpClient.DefaultRequestHeaders.CacheControl = [System.Net.Http.Headers.CacheControlHeaderValue]::new()
    $script:HttpClient.DefaultRequestHeaders.CacheControl.NoCache = $true

    $script:Application = New-Object System.Windows.Application
    $script:Application.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
    $script:WidgetBrushConverter = New-Object System.Windows.Media.BrushConverter
    Initialize-WidgetWindow
    $script:Application.MainWindow = $script:Window
    $script:Window.Show()
    $script:Window.UpdateLayout()
    Enable-WidgetGlass
    Initialize-WidgetContextMenu
    Write-WidgetLog `
        -Level "info" `
        -Message "window_layout requested=$($script:Window.Width)x$($script:Window.Height) actual=$($script:Window.ActualWidth)x$($script:Window.ActualHeight)"
    $initialHidden = (-not $script:Settings.Pinned -and $script:Settings.Edge -ne "none")
    Apply-WidgetPlacement -Hidden $initialHidden
    if ($script:ManuallyHidden) {
        $script:Window.Opacity = 0.0
        $script:Window.Dispatcher.BeginInvoke(
            [Action]{ Hide-WidgetSurface }
        ) | Out-Null
        Write-WidgetRuntime -State "manual-hidden"
    } else {
        $script:Window.Opacity = 1.0
    }

    Initialize-WidgetTray
    Initialize-WidgetTimers
    Start-WidgetLifecycleWatcher
    Register-DisplayChangeHandler
    $initialRows = Get-WidgetDisplayRows -State "loading"
    Set-WidgetTextRows -Row1 $initialRows.Row1 -Row2 $initialRows.Row2 -State "loading"
    $script:Window.Dispatcher.BeginInvoke([Action]{
        Refresh-WidgetActivity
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
            if ($script:LifecycleWatcher) {
                $script:LifecycleWatcher.EnableRaisingEvents = $false
                if ($script:LifecycleWatcherHandler) {
                    $script:LifecycleWatcher.Remove_Changed($script:LifecycleWatcherHandler)
                    $script:LifecycleWatcher.Remove_Created($script:LifecycleWatcherHandler)
                }
                $script:LifecycleWatcher.Dispose()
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
        } catch {
        }
        if ($script:Mutex) {
            $script:Mutex.Dispose()
        }
    }
}
