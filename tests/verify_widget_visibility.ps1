[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$manager = Join-Path $root "widget\manage-widget.ps1"
$dashboardManager = Join-Path $root "manage-dashboard.ps1"
$launcher = Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget\app\hidden-launcher.exe"
$resultPath = Join-Path $root "verification\widget-visibility-result.json"
$checks = [ordered]@{
    hideLeavesDashboardHealthy = $false
    hideLeavesSupervisorRunning = $false
    hideKeepsTrayProcessAlive = $false
    hideHasNoVisibleWidget = $false
    hidePersistsAcrossPoll = $false
    showRestoresOneWidget = $false
    fullShutdownStopsTasks = $false
    fullShutdownStopsProcesses = $false
    restartRestoresSystem = $false
    zeroVisibleConsoles = $false
}
$restored = $false

function Invoke-Manager {
    param([string]$Action)

    $output = & powershell.exe `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File $manager `
        -Action $Action 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Manager action $Action failed: $($output -join ' ')"
    }
}

function Get-LifecycleStatus {
    return & powershell.exe `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File $manager `
        -Action lifecycle-status `
        -Json | ConvertFrom-Json
}

function Wait-Until {
    param(
        [scriptblock]$Condition,
        [int]$TimeoutMilliseconds = 8000,
        [string]$FailureMessage = "Condition timed out."
    )

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMilliseconds)
    do {
        if (& $Condition) {
            return $true
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    throw $FailureMessage
}

try {
    Invoke-Manager -Action "start"
    Wait-Until `
        -Condition {
            $status = Get-LifecycleStatus
            $status.followState -eq "following" -and
            $status.visibleWidgetWindowCount -eq 1
        } `
        -FailureMessage "Widget lifecycle did not start." | Out-Null

    Invoke-Manager -Action "hide-widget"
    $hidden = Get-LifecycleStatus
    $checks.hideLeavesDashboardHealthy = (
        (Invoke-RestMethod "http://127.0.0.1:8787/api/health").status -eq "ok"
    )
    $checks.hideLeavesSupervisorRunning = (
        $hidden.status -eq "running-task-managed"
    )
    $checks.hideKeepsTrayProcessAlive = $hidden.widgetProcessCount -eq 1
    $checks.hideHasNoVisibleWidget = $hidden.visibleWidgetWindowCount -eq 0
    $checks.zeroVisibleConsoles = $hidden.visibleConsoleWindowCount -eq 0

    Start-Sleep -Seconds 3
    $hiddenAfterPoll = Get-LifecycleStatus
    $checks.hidePersistsAcrossPoll = (
        $hiddenAfterPoll.manualHidden -eq $true -and
        $hiddenAfterPoll.widgetProcessCount -eq 1 -and
        $hiddenAfterPoll.visibleWidgetWindowCount -eq 0
    )

    Invoke-Manager -Action "show-widget"
    $shown = Get-LifecycleStatus
    $checks.showRestoresOneWidget = (
        $shown.manualHidden -eq $false -and
        $shown.widgetProcessCount -eq 1 -and
        $shown.visibleWidgetWindowCount -eq 1
    )
    $checks.zeroVisibleConsoles = (
        $checks.zeroVisibleConsoles -and
        $shown.visibleConsoleWindowCount -eq 0
    )

    $shutdownProcess = Start-Process `
        -FilePath $launcher `
        -ArgumentList "full-shutdown", $manager `
        -Wait `
        -PassThru
    if ($shutdownProcess.ExitCode -ne 0) {
        throw "Hidden full-shutdown launcher exited with $($shutdownProcess.ExitCode)."
    }
    $checks.fullShutdownStopsTasks = (
        (Get-ScheduledTask -TaskName "CCSwitchUsageWidget").State -eq "Ready" -and
        (Get-ScheduledTask -TaskName "CCSwitchUsageWidgetSupervisor").State -eq "Ready" -and
        (Get-ScheduledTask -TaskName "CCSwitchUsageDashboard").State -eq "Ready"
    )
    $widgetProcesses = @(
        Get-CimInstance Win32_Process |
            Where-Object {
                $_.CommandLine -and
                $_.CommandLine -match "CCSwitchUsageWidget\\app\\widget\.ps1"
            }
    )
    $supervisorProcesses = @(
        Get-CimInstance Win32_Process |
            Where-Object {
                $_.CommandLine -and
                $_.CommandLine -match "CCSwitchUsageWidget\\app\\widget-supervisor\.ps1"
            }
    )
    $dashboardListeners = @(
        Get-NetTCPConnection -LocalPort 8787 -State Listen -ErrorAction SilentlyContinue
    )
    $checks.fullShutdownStopsProcesses = (
        $widgetProcesses.Count -eq 0 -and
        $supervisorProcesses.Count -eq 0 -and
        $dashboardListeners.Count -eq 0
    )

    $dashboardStart = & powershell.exe `
        -NoProfile `
        -ExecutionPolicy Bypass `
        -File $dashboardManager `
        -Action start 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Dashboard restart failed: $($dashboardStart -join ' ')"
    }
    Invoke-Manager -Action "enable-autofollow"
    Wait-Until `
        -Condition {
            $status = Get-LifecycleStatus
            $status.followState -eq "following" -and
            $status.visibleWidgetWindowCount -eq 1 -and
            $status.visibleConsoleWindowCount -eq 0
        } `
        -TimeoutMilliseconds 15000 `
        -FailureMessage "Widget lifecycle did not restart." | Out-Null
    $restoredStatus = Get-LifecycleStatus
    $checks.restartRestoresSystem = (
        (Invoke-RestMethod "http://127.0.0.1:8787/api/health").status -eq "ok" -and
        $restoredStatus.status -eq "running-task-managed" -and
        $restoredStatus.widgetProcessCount -eq 1 -and
        $restoredStatus.visibleWidgetWindowCount -eq 1
    )
    $checks.zeroVisibleConsoles = (
        $checks.zeroVisibleConsoles -and
        $restoredStatus.visibleConsoleWindowCount -eq 0
    )
    $restored = $true
} finally {
    if (-not $restored) {
        try {
            & powershell.exe `
                -NoProfile `
                -ExecutionPolicy Bypass `
                -File $dashboardManager `
                -Action start | Out-Null
            Invoke-Manager -Action "enable-autofollow"
        } catch {
        }
    }
}

$passed = -not ($checks.Values -contains $false)
$payload = [ordered]@{
    passed = $passed
    timestamp = (Get-Date).ToUniversalTime().ToString("o")
    realCcSwitchTouched = $false
    checks = $checks
    status = Get-LifecycleStatus
}
$payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $resultPath -Encoding UTF8
$payload | ConvertTo-Json -Depth 8
if (-not $passed) {
    exit 1
}
