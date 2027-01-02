Set-StrictMode -Version 2.0

$script:DefaultLifecycleProcessName = "cc-switch"

function Get-DefaultLifecycleSettings {
    return [pscustomobject][ordered]@{
        Version = 2
        AutoFollow = $true
        ProcessName = $script:DefaultLifecycleProcessName
        ManualHidden = $false
        FullShutdown = $false
    }
}

function Normalize-LifecycleProcessName {
    param([string]$ProcessName)

    $normalized = [string]$ProcessName
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        $normalized = $script:DefaultLifecycleProcessName
    }
    $normalized = $normalized.Trim()
    if ($normalized.EndsWith(".exe", [StringComparison]::OrdinalIgnoreCase)) {
        $normalized = $normalized.Substring(0, $normalized.Length - 4)
    }
    if ($normalized -notmatch "^[A-Za-z0-9._-]+$") {
        throw "Invalid lifecycle process name: $ProcessName"
    }
    return $normalized.ToLowerInvariant()
}

function Normalize-LifecycleSettings {
    param($Settings)

    $normalized = Get-DefaultLifecycleSettings
    if ($null -eq $Settings) {
        return $normalized
    }
    if ($Settings.PSObject.Properties["AutoFollow"]) {
        $normalized.AutoFollow = [bool]$Settings.AutoFollow
    }
    if ($Settings.PSObject.Properties["ProcessName"]) {
        $normalized.ProcessName = Normalize-LifecycleProcessName `
            -ProcessName ([string]$Settings.ProcessName)
    }
    if ($Settings.PSObject.Properties["ManualHidden"]) {
        $normalized.ManualHidden = [bool]$Settings.ManualHidden
    }
    if ($Settings.PSObject.Properties["FullShutdown"]) {
        $normalized.FullShutdown = [bool]$Settings.FullShutdown
    }
    return $normalized
}

function ConvertFrom-LifecycleSettingsJson {
    param([string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return Get-DefaultLifecycleSettings
    }
    try {
        return Normalize-LifecycleSettings -Settings ($Json | ConvertFrom-Json)
    } catch {
        return Get-DefaultLifecycleSettings
    }
}

function Read-LifecycleSettings {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return Get-DefaultLifecycleSettings
    }
    try {
        return ConvertFrom-LifecycleSettingsJson `
            -Json (Get-Content -LiteralPath $Path -Raw -Encoding UTF8)
    } catch {
        return Get-DefaultLifecycleSettings
    }
}

function Write-LifecycleSettings {
    param(
        [string]$Path,
        $Settings
    )

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $normalized = Normalize-LifecycleSettings -Settings $Settings
    $temporaryPath = "$Path.tmp"
    $normalized | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Get-LifecycleAction {
    param(
        [bool]$AutoFollow,
        [bool]$SupervisorRunning,
        [bool]$TargetRunning,
        [int]$WidgetProcessCount,
        [bool]$WidgetTaskRunning,
        [bool]$ManualHidden = $false,
        [bool]$FullShutdown = $false
    )

    if ($FullShutdown -or -not $SupervisorRunning -or -not $AutoFollow) {
        return "idle"
    }
    if ($TargetRunning) {
        if ($ManualHidden) {
            if ($WidgetProcessCount -gt 1) {
                return "collapse-widgets"
            }
            return "none"
        }
        if ($WidgetProcessCount -eq 0) {
            if ($WidgetTaskRunning) {
                return "none"
            }
            return "start-widget"
        }
        if ($WidgetProcessCount -gt 1) {
            return "collapse-widgets"
        }
        return "none"
    }
    if ($WidgetTaskRunning -or $WidgetProcessCount -gt 0) {
        return "stop-widget"
    }
    return "none"
}

function Test-LifecycleProcessName {
    param(
        [string]$ActualName,
        [string]$ExpectedName
    )

    $actual = Normalize-LifecycleProcessName -ProcessName $ActualName
    $expected = Normalize-LifecycleProcessName -ProcessName $ExpectedName
    return $actual -eq $expected
}
