[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$manager = Join-Path $root "widget\manage-widget.ps1"
. (Join-Path $root "widget\widget-common.ps1")

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class WidgetDockVerifyNative {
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

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetCursorPos(out POINT point);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    public static extern void mouse_event(
        uint flags,
        uint dx,
        uint dy,
        uint data,
        UIntPtr extraInfo
    );
}
"@ -ReferencedAssemblies "System.Drawing"

$stateRoot = Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget"
$settingsPath = Join-Path $stateRoot "settings.json"
$runtimePath = Join-Path $stateRoot "runtime.json"
$verificationRoot = Join-Path $root "verification"
$resultPath = Join-Path $verificationRoot "widget-docking-result.json"
$leftMouseDown = 0x0002
$leftMouseUp = 0x0004

function Invoke-WidgetManager {
    param([ValidateSet("stop", "start")] [string]$Action)

    $output = & powershell.exe `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File $manager `
        -Action $Action 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Widget manager action '$Action' failed: $($output -join ' ')"
    }
}

function Read-WidgetRuntime {
    return Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Wait-Until {
    param(
        [scriptblock]$Condition,
        [int]$TimeoutMilliseconds = 4000,
        [string]$FailureMessage = "Condition timed out."
    )

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMilliseconds)
    do {
        try {
            if (& $Condition) {
                return $true
            }
        } catch {
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    throw $FailureMessage
}

function Get-WidgetNativeRect {
    param([int64]$Handle)

    $rect = New-Object WidgetDockVerifyNative+RECT
    if (-not [WidgetDockVerifyNative]::GetWindowRect([IntPtr]$Handle, [ref]$rect)) {
        throw "GetWindowRect failed for handle $Handle"
    }
    return New-WidgetRect `
        -Left $rect.Left `
        -Top $rect.Top `
        -Width ($rect.Right - $rect.Left) `
        -Height ($rect.Bottom - $rect.Top)
}

function Invoke-NativeDrag {
    param(
        [int]$FromX,
        [int]$FromY,
        [int]$ToX,
        [int]$ToY
    )

    [WidgetDockVerifyNative]::SetCursorPos($FromX, $FromY) | Out-Null
    Start-Sleep -Milliseconds 120
    [WidgetDockVerifyNative]::mouse_event($leftMouseDown, 0, 0, 0, [UIntPtr]::Zero)
    try {
        Start-Sleep -Milliseconds 120
        for ($step = 1; $step -le 14; $step++) {
            $x = [int][math]::Round($FromX + (($ToX - $FromX) * $step / 14.0))
            $y = [int][math]::Round($FromY + (($ToY - $FromY) * $step / 14.0))
            [WidgetDockVerifyNative]::SetCursorPos($x, $y) | Out-Null
            Start-Sleep -Milliseconds 25
        }
    } finally {
        [WidgetDockVerifyNative]::mouse_event($leftMouseUp, 0, 0, 0, [UIntPtr]::Zero)
    }
    Start-Sleep -Milliseconds 350
}

function Get-CursorProbe {
    $point = New-Object WidgetDockVerifyNative+POINT
    [WidgetDockVerifyNative]::GetCursorPos([ref]$point) | Out-Null
    return [pscustomobject]@{ X = $point.X; Y = $point.Y }
}

function Get-WorkingAreaFromRuntime {
    param($Runtime)

    $screen = $null
    if ($Runtime.settings.ScreenDeviceName) {
        $screen = @(
            [System.Windows.Forms.Screen]::AllScreens |
                Where-Object { $_.DeviceName -eq $Runtime.settings.ScreenDeviceName }
        ) | Select-Object -First 1
    }
    if ($null -eq $screen) {
        $point = [System.Drawing.Point]::new(
            [int](($Runtime.window.left + $Runtime.window.width) / 2),
            [int](($Runtime.window.top + $Runtime.window.height) / 2)
        )
        $screen = [System.Windows.Forms.Screen]::FromPoint($point)
    }
    return [pscustomobject][ordered]@{
        Screen = $screen
        Rect = New-WidgetRect `
            -Left $screen.WorkingArea.Left `
            -Top $screen.WorkingArea.Top `
            -Width $screen.WorkingArea.Width `
            -Height $screen.WorkingArea.Height
    }
}

function Get-RevealPoint {
    param(
        $Runtime,
        $WorkingArea
    )

    $rect = $Runtime.window
    switch ([string]$Runtime.settings.Edge) {
        "left" {
            return [pscustomobject]@{
                X = $WorkingArea.Left + 8
                Y = [int]($Runtime.settings.Top + ($rect.height / 2))
            }
        }
        "right" {
            return [pscustomobject]@{
                X = $WorkingArea.Right - 8
                Y = [int]($Runtime.settings.Top + ($rect.height / 2))
            }
        }
        "top" {
            return [pscustomobject]@{
                X = [int]($Runtime.settings.Left + ($rect.width / 2))
                Y = $WorkingArea.Top + 8
            }
        }
        "bottom" {
            return [pscustomobject]@{
                X = [int]($Runtime.settings.Left + ($rect.width / 2))
                Y = $WorkingArea.Bottom - 8
            }
        }
    }
    throw "Cannot reveal a widget without a docked edge."
}

function Show-WidgetForDrag {
    $runtime = Read-WidgetRuntime
    if (-not $runtime.hidden) {
        return
    }
    $workingArea = (Get-WorkingAreaFromRuntime -Runtime $runtime).Rect
    $point = Get-RevealPoint -Runtime $runtime -WorkingArea $workingArea
    $revealed = $false
    foreach ($offset in @(
        [pscustomobject]@{ X = 0; Y = 0 },
        [pscustomobject]@{ X = 3; Y = 3 },
        [pscustomobject]@{ X = -3; Y = -3 }
    )) {
        [WidgetDockVerifyNative]::SetCursorPos(
            [int]$point.X + $offset.X,
            [int]$point.Y + $offset.Y
        ) | Out-Null
        $cursor = Get-CursorProbe
        Write-Host "Reveal attempt edge=$($runtime.settings.Edge) target=$($point.X + $offset.X),$($point.Y + $offset.Y) cursor=$($cursor.X),$($cursor.Y)"
        try {
            Wait-Until `
                -Condition { -not (Read-WidgetRuntime).hidden } `
                -TimeoutMilliseconds 1800 `
                -FailureMessage "Widget did not reveal from edge $($runtime.settings.Edge)." | Out-Null
            $revealed = $true
            break
        } catch {
        }
    }
    if (-not $revealed) {
        throw "Widget did not reveal from edge $($runtime.settings.Edge)."
    }
    Start-Sleep -Milliseconds 150
}

function Get-EdgeDragTarget {
    param(
        [string]$Edge,
        $WorkingArea
    )

    switch ($Edge) {
        "left" {
            return [pscustomobject]@{
                X = $WorkingArea.Left + 8
                Y = [int](($WorkingArea.Top + $WorkingArea.Bottom) / 2)
            }
        }
        "right" {
            return [pscustomobject]@{
                X = $WorkingArea.Right - 8
                Y = [int](($WorkingArea.Top + $WorkingArea.Bottom) / 2)
            }
        }
        "top" {
            return [pscustomobject]@{
                X = [int](($WorkingArea.Left + $WorkingArea.Right) / 2)
                Y = $WorkingArea.Top + 8
            }
        }
        "bottom" {
            return [pscustomobject]@{
                X = [int](($WorkingArea.Left + $WorkingArea.Right) / 2)
                Y = $WorkingArea.Bottom - 8
            }
        }
    }
}

function Save-ScreenCapture {
    param([string]$Path)

    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen(
            $bounds.Left,
            $bounds.Top,
            0,
            0,
            $bounds.Size,
            [System.Drawing.CopyPixelOperation]::SourceCopy
        )
    } finally {
        $graphics.Dispose()
    }
    $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    return $bitmap
}

function Save-Crop {
    param(
        $Bitmap,
        [System.Drawing.Rectangle]$Rectangle,
        [string]$Path
    )

    $bounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $safeX = [math]::Max($bounds.Left, $Rectangle.Left)
    $safeY = [math]::Max($bounds.Top, $Rectangle.Top)
    $safeRight = [math]::Min($bounds.Right, $Rectangle.Right)
    $safeBottom = [math]::Min($bounds.Bottom, $Rectangle.Bottom)
    $safeRect = [System.Drawing.Rectangle]::new(
        [int]($safeX - $bounds.Left),
        [int]($safeY - $bounds.Top),
        [math]::Max(1, $safeRight - $safeX),
        [math]::Max(1, $safeBottom - $safeY)
    )
    $crop = $Bitmap.Clone($safeRect, $Bitmap.PixelFormat)
    try {
        $crop.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $crop.Dispose()
    }
}

$results = New-Object System.Collections.ArrayList
$failures = New-Object System.Collections.ArrayList
$previousRuntime = $null
if (Test-Path -LiteralPath $runtimePath) {
    $previousRuntime = Read-WidgetRuntime
}

$virtualBounds = [System.Windows.Forms.SystemInformation]::VirtualScreen
$primary = [System.Windows.Forms.Screen]::PrimaryScreen
$initialSettings = [pscustomobject][ordered]@{
    Version = 1
    Pinned = $false
    Edge = "none"
    Left = $primary.WorkingArea.Left + (($primary.WorkingArea.Width - 192) / 2)
    Top = $primary.WorkingArea.Top + (($primary.WorkingArea.Height - 52) / 2)
    ScreenDeviceName = $primary.DeviceName
    ScreenBounds = "{0},{1},{2},{3}" -f `
        $primary.Bounds.Left, `
        $primary.Bounds.Top, `
        $primary.Bounds.Width, `
        $primary.Bounds.Height
}

Invoke-WidgetManager -Action stop
Write-WidgetSettings -Path $settingsPath -Settings $initialSettings
Invoke-WidgetManager -Action start

Wait-Until `
    -Condition {
        $runtime = Read-WidgetRuntime
        (-not $previousRuntime -or $runtime.pid -ne $previousRuntime.pid) -and
            $runtime.connectionState -eq "connected" -and
            -not $runtime.hidden
    } `
    -TimeoutMilliseconds 8000 `
    -FailureMessage "Restarted widget did not become visible and connected." | Out-Null

$initialRuntime = Read-WidgetRuntime
$initialRect = Get-WidgetNativeRect -Handle $initialRuntime.windowHandle
$overlayPath = Join-Path $verificationRoot "widget-desktop-over-window.png"
$overlayBitmap = Save-ScreenCapture -Path $overlayPath
try {
    $padding = 48
    $cropRect = [System.Drawing.Rectangle]::new(
        [int]$initialRect.Left - $padding,
        [int]$initialRect.Top - $padding,
        [int]$initialRect.Width + ($padding * 2),
        [int]$initialRect.Height + ($padding * 2)
    )
    Save-Crop `
        -Bitmap $overlayBitmap `
        -Rectangle $cropRect `
        -Path (Join-Path $verificationRoot "widget-compact-closeup.png")
} finally {
    $overlayBitmap.Dispose()
}

foreach ($edge in @("left", "top", "bottom", "right")) {
    try {
        Show-WidgetForDrag
        $runtime = Read-WidgetRuntime
        $rect = Get-WidgetNativeRect -Handle $runtime.windowHandle
        $workingArea = (Get-WorkingAreaFromRuntime -Runtime $runtime).Rect
        $target = Get-EdgeDragTarget -Edge $edge -WorkingArea $workingArea
        $fromX = [int]($rect.Left + ($rect.Width / 2))
        $fromY = [int]($rect.Top + ($rect.Height / 2))
        Invoke-NativeDrag -FromX $fromX -FromY $fromY -ToX $target.X -ToY $target.Y
        Wait-Until `
            -Condition { (Read-WidgetRuntime).settings.Edge -eq $edge } `
            -TimeoutMilliseconds 3000 `
            -FailureMessage "Actual drag did not dock to $edge." | Out-Null

        [WidgetDockVerifyNative]::SetCursorPos(
            [int](($workingArea.Left + $workingArea.Right) / 2),
            [int](($workingArea.Top + $workingArea.Bottom) / 2)
        ) | Out-Null
        Wait-Until `
            -Condition { (Read-WidgetRuntime).hidden } `
            -TimeoutMilliseconds 3000 `
            -FailureMessage "Docked $edge widget did not auto-hide." | Out-Null

        $hiddenRuntime = Read-WidgetRuntime
        $hiddenRect = Get-WidgetNativeRect -Handle $hiddenRuntime.windowHandle
        $results.Add([pscustomobject][ordered]@{
            edge = $edge
            docked = $true
            autoHidden = $true
            dpi = $hiddenRuntime.dpi
            window = [pscustomobject][ordered]@{
                left = $hiddenRect.Left
                top = $hiddenRect.Top
                width = $hiddenRect.Width
                height = $hiddenRect.Height
            }
        }) | Out-Null
    } catch {
        $failures.Add("${edge}: $($_.Exception.Message)") | Out-Null
    }
}

try {
    $finalRuntime = Read-WidgetRuntime
    $hiddenBitmap = Save-ScreenCapture -Path (Join-Path $verificationRoot "widget-desktop-auto-hidden.png")
    try {
        $screen = [System.Windows.Forms.Screen]::FromPoint(
            [System.Drawing.Point]::new(
                [int](($finalRuntime.window.left + $finalRuntime.window.width) / 2),
                [int](($finalRuntime.window.top + $finalRuntime.window.height) / 2)
            )
        )
        $cropRect = [System.Drawing.Rectangle]::new(
            $screen.Bounds.Right - 300,
            [math]::Max($screen.Bounds.Top, [int]$finalRuntime.window.top - 60),
            300,
            160
        )
        Save-Crop `
            -Bitmap $hiddenBitmap `
            -Rectangle $cropRect `
            -Path (Join-Path $verificationRoot "widget-auto-hidden-right.png")
    } finally {
        $hiddenBitmap.Dispose()
    }
} catch {
    $failures.Add("screenshot: $($_.Exception.Message)") | Out-Null
}

$final = Read-WidgetRuntime
if ($final.glassMode -notin @("acrylic", "blur", "translucent-fallback")) {
    $failures.Add("glass: unexpected runtime glass mode '$($final.glassMode)'") | Out-Null
}
$screenPayload = @(
    foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
        [pscustomobject][ordered]@{
            deviceName = $screen.DeviceName
            primary = $screen.Primary
            bounds = $screen.Bounds.ToString()
            workingArea = $screen.WorkingArea.ToString()
        }
    }
)
$payload = [ordered]@{
    passed = ($failures.Count -eq 0 -and $results.Count -eq 4)
    timestamp = (Get-Date).ToUniversalTime().ToString("o")
    pid = $final.pid
    dpi = $final.dpi
    finalEdge = $final.settings.Edge
    finalHidden = $final.hidden
    finalWindow = [ordered]@{
        left = $final.window.left
        top = $final.window.top
        width = $final.window.width
        height = $final.window.height
        topmost = $final.topmost
        glassMode = $final.glassMode
    }
    screens = $screenPayload
    edges = @($results)
    failures = @($failures)
    screenshots = [ordered]@{
        window = $overlayPath
        closeup = Join-Path $verificationRoot "widget-compact-closeup.png"
        autoHiddenDesktop = Join-Path $verificationRoot "widget-desktop-auto-hidden.png"
        autoHiddenEdge = Join-Path $verificationRoot "widget-auto-hidden-right.png"
    }
}
$payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $resultPath -Encoding UTF8
$payload | ConvertTo-Json -Depth 8
if (-not $payload.passed) {
    exit 1
}
