[CmdletBinding()]
param(
    [ValidateSet(
        "install",
        "start",
        "status",
        "stop",
        "uninstall",
        "publish",
        "validate",
        "enable-autostart",
        "disable-autostart"
    )]
    [string]$Action = "status",

    [switch]$Json,

    [switch]$RemoveData
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$TaskName = "CCSwitchUsageWidget"
$SourceRoot = $PSScriptRoot
$RepositoryRoot = Split-Path -Parent $SourceRoot
$StateRoot = Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget"
$PackageRoot = Join-Path $StateRoot "app"
$LogRoot = Join-Path $StateRoot "logs"
$SettingsPath = Join-Path $StateRoot "settings.json"
$RuntimePath = Join-Path $StateRoot "runtime.json"
$ManagerLogPath = Join-Path $LogRoot "manager.log"
$WidgetSourcePath = Join-Path $SourceRoot "widget.ps1"
$CommonSourcePath = Join-Path $SourceRoot "widget-common.ps1"
$WidgetPackagePath = Join-Path $PackageRoot "widget.ps1"
$CommonPackagePath = Join-Path $PackageRoot "widget-common.ps1"
$ManifestPath = Join-Path $PackageRoot "manifest.json"
$DashboardManagerPath = Join-Path $RepositoryRoot "manage-dashboard.ps1"

function Initialize-ManagerDirectories {
    foreach ($path in @($StateRoot, $LogRoot)) {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
    }
}

function Write-ManagerLog {
    param([string]$Message)

    try {
        Initialize-ManagerDirectories
        if (
            (Test-Path -LiteralPath $ManagerLogPath) -and
            (Get-Item -LiteralPath $ManagerLogPath).Length -gt 2097152
        ) {
            $backup = "$ManagerLogPath.1"
            if (Test-Path -LiteralPath $backup) {
                Remove-Item -LiteralPath $backup -Force
            }
            Move-Item -LiteralPath $ManagerLogPath -Destination $backup
        }
        $timestamp = (Get-Date).ToUniversalTime().ToString("o")
        Add-Content -LiteralPath $ManagerLogPath -Value "$timestamp $Message" -Encoding UTF8
    } catch {
    }
}

function Assert-PowerShellSyntax {
    param([string]$Path)

    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $Path,
        [ref]$tokens,
        [ref]$errors
    ) | Out-Null
    if ($errors -and $errors.Count -gt 0) {
        $messages = @($errors | ForEach-Object {
            "$($_.Extent.StartLineNumber):$($_.Extent.StartColumnNumber) $($_.Message)"
        })
        throw "PowerShell syntax validation failed for $Path`n$($messages -join "`n")"
    }
}

function Publish-WidgetPackage {
    Initialize-ManagerDirectories
    Assert-PowerShellSyntax -Path $WidgetSourcePath
    Assert-PowerShellSyntax -Path $CommonSourcePath
    if (-not (Test-Path -LiteralPath $DashboardManagerPath)) {
        throw "The durable dashboard manager was not found at $DashboardManagerPath"
    }
    if (-not (Test-Path -LiteralPath $PackageRoot)) {
        New-Item -ItemType Directory -Path $PackageRoot -Force | Out-Null
    }
    Copy-Item -LiteralPath $WidgetSourcePath -Destination $WidgetPackagePath -Force
    Copy-Item -LiteralPath $CommonSourcePath -Destination $CommonPackagePath -Force

    $manifest = [ordered]@{
        name = "CCSwitchUsageWidget"
        version = "1.0.0"
        publishedAt = (Get-Date).ToUniversalTime().ToString("o")
        sourceRoot = $RepositoryRoot
        packageRoot = $PackageRoot
        dashboardManagerPath = $DashboardManagerPath
        entryPoint = $WidgetPackagePath
    }
    $temporaryManifest = "$ManifestPath.tmp"
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryManifest -Encoding UTF8
    Move-Item -LiteralPath $temporaryManifest -Destination $ManifestPath -Force
    Write-ManagerLog "published package=$PackageRoot source=$RepositoryRoot"

    return [pscustomobject][ordered]@{
        packageRoot = $PackageRoot
        entryPoint = $WidgetPackagePath
        manifest = $ManifestPath
        dashboardManagerPath = $DashboardManagerPath
        publishedAt = $manifest.publishedAt
    }
}

function Ensure-WidgetPackage {
    if (
        -not (Test-Path -LiteralPath $WidgetPackagePath) -or
        -not (Test-Path -LiteralPath $CommonPackagePath) -or
        -not (Test-Path -LiteralPath $ManifestPath)
    ) {
        return Publish-WidgetPackage
    }
    return $null
}

function Get-WidgetTaskSnapshot {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return $null
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    $triggerCount = @($task.Triggers | Where-Object { $null -ne $_ }).Count
    return [pscustomobject][ordered]@{
        installed = $true
        state = $task.State.ToString()
        lastRunTime = if ($info) { $info.LastRunTime } else { $null }
        lastTaskResult = if ($info) { $info.LastTaskResult } else { $null }
        nextRunTime = if ($info) { $info.NextRunTime } else { $null }
        automaticTrigger = [bool]($triggerCount -gt 0)
    }
}

function Get-WidgetRuntimeState {
    if (-not (Test-Path -LiteralPath $RuntimePath)) {
        return $null
    }
    try {
        return Get-Content -LiteralPath $RuntimePath -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Get-WidgetProcess {
    $runtime = Get-WidgetRuntimeState
    if ($runtime -and $runtime.pid) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$runtime.pid)" -ErrorAction SilentlyContinue
        if (
            $process -and
            $process.Name -eq "powershell.exe" -and
            $process.CommandLine -and
            $process.CommandLine.IndexOf($WidgetPackagePath, [StringComparison]::OrdinalIgnoreCase) -ge 0
        ) {
            return $process
        }
    }

    return Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -eq "powershell.exe" -and
            $_.CommandLine -and
            $_.CommandLine.IndexOf($WidgetPackagePath, [StringComparison]::OrdinalIgnoreCase) -ge 0
        } |
        Select-Object -First 1
}

function Get-ProcessLineage {
    param([int]$ProcessId)

    $lineage = @()
    $currentId = $ProcessId
    $seen = @{}
    while ($currentId -and -not $seen.ContainsKey($currentId) -and $lineage.Count -lt 8) {
        $seen[$currentId] = $true
        $process = Get-CimInstance Win32_Process -Filter "ProcessId = $currentId" -ErrorAction SilentlyContinue
        if (-not $process) {
            break
        }
        $lineage += [pscustomobject][ordered]@{
            processId = [int]$process.ProcessId
            parentProcessId = [int]$process.ParentProcessId
            name = $process.Name
            commandLine = $process.CommandLine
        }
        $currentId = [int]$process.ParentProcessId
    }
    return @($lineage)
}

function Get-WidgetWindowInspection {
    param($Runtime)

    if (-not $Runtime -or -not $Runtime.windowHandle) {
        return $null
    }
    $handle = [IntPtr][int64]$Runtime.windowHandle
    if (-not [CcsWidgetManagerNative.Native]::IsWindow($handle)) {
        return $null
    }
    $nativeRect = New-Object CcsWidgetManagerNative.Native+RECT
    if (-not [CcsWidgetManagerNative.Native]::GetWindowRect($handle, [ref]$nativeRect)) {
        return $null
    }
    $exStyle = [CcsWidgetManagerNative.Native]::GetWindowLong($handle, -20)
    return [pscustomobject][ordered]@{
        handle = $handle.ToInt64()
        left = $nativeRect.Left
        top = $nativeRect.Top
        width = $nativeRect.Right - $nativeRect.Left
        height = $nativeRect.Bottom - $nativeRect.Top
        topmost = [bool](($exStyle -band 0x00000008) -ne 0)
        visible = [bool][CcsWidgetManagerNative.Native]::IsWindowVisible($handle)
    }
}

function Get-WidgetStatus {
    $task = Get-WidgetTaskSnapshot
    $process = Get-WidgetProcess
    $runtime = Get-WidgetRuntimeState
    $window = Get-WidgetWindowInspection -Runtime $runtime
    $schedulerService = Get-CimInstance Win32_Service -Filter "Name='Schedule'" -ErrorAction SilentlyContinue
    $schedulerServicePid = if ($schedulerService) { [int]$schedulerService.ProcessId } else { $null }
    $lineage = @()
    $taskSchedulerAncestor = $false
    if ($process) {
        $lineage = @(Get-ProcessLineage -ProcessId ([int]$process.ProcessId))
        $taskSchedulerAncestor = @(
            $lineage | Where-Object {
                ($schedulerServicePid -and $_.processId -eq $schedulerServicePid) -or
                $_.name -match "^taskhostw\.exe$" -or
                ($_.name -match "^svchost\.exe$" -and $_.commandLine -match "Schedule")
            }
        ).Count -gt 0
    }

    $managedByTaskScheduler = [bool](
        $process -and
        $task -and
        $task.state -eq "Running" -and
        $taskSchedulerAncestor
    )
    $status = "stopped"
    if (-not $task) {
        $status = "not-installed"
    }
    if ($process -and $window -and $managedByTaskScheduler) {
        $status = "running-task-managed"
    } elseif ($process -and $window) {
        $status = "running-unmanaged"
    } elseif ($task -and $task.state -eq "Running") {
        $status = "task-running-no-window"
    }

    return [pscustomobject][ordered]@{
        status = $status
        taskName = $TaskName
        task = $task
        process = if ($process) {
            [pscustomobject][ordered]@{
                processId = [int]$process.ProcessId
                parentProcessId = [int]$process.ParentProcessId
                name = $process.Name
                commandLine = $process.CommandLine
            }
        } else {
            $null
        }
        processLineage = $lineage
        managedByTaskScheduler = $managedByTaskScheduler
        taskSchedulerAncestor = $taskSchedulerAncestor
        taskSchedulerServicePid = $schedulerServicePid
        window = $window
        runtime = $runtime
        packageRoot = $PackageRoot
        settingsPath = $SettingsPath
        logs = [pscustomobject][ordered]@{
            manager = $ManagerLogPath
            widget = (Join-Path $LogRoot "widget.log")
        }
    }
}

function Write-WidgetStatus {
    param($Status)

    if ($Json) {
        $payload = [ordered]@{
            status = [string]$Status.status
            taskName = [string]$Status.taskName
            task = if ($Status.task) {
                [ordered]@{
                    installed = [bool]$Status.task.installed
                    state = [string]$Status.task.state
                    lastRunTime = if ($Status.task.lastRunTime) {
                        $Status.task.lastRunTime.ToString("o")
                    } else {
                        $null
                    }
                    lastTaskResult = $Status.task.lastTaskResult
                    nextRunTime = if ($Status.task.nextRunTime) {
                        $Status.task.nextRunTime.ToString("o")
                    } else {
                        $null
                    }
                    automaticTrigger = [bool]$Status.task.automaticTrigger
                }
            } else {
                $null
            }
            process = if ($Status.process) {
                [ordered]@{
                    processId = [int]$Status.process.processId
                    parentProcessId = [int]$Status.process.parentProcessId
                    name = [string]$Status.process.name
                    commandLine = [string]$Status.process.commandLine
                }
            } else {
                $null
            }
            processLineage = @($Status.processLineage | ForEach-Object {
                [ordered]@{
                    processId = [int]$_.processId
                    parentProcessId = [int]$_.parentProcessId
                    name = [string]$_.name
                    commandLine = [string]$_.commandLine
                }
            })
            managedByTaskScheduler = [bool]$Status.managedByTaskScheduler
            taskSchedulerAncestor = [bool]$Status.taskSchedulerAncestor
            taskSchedulerServicePid = $Status.taskSchedulerServicePid
            window = if ($Status.window) {
                [ordered]@{
                    handle = [int64]$Status.window.handle
                    left = [int]$Status.window.left
                    top = [int]$Status.window.top
                    width = [int]$Status.window.width
                    height = [int]$Status.window.height
                    topmost = [bool]$Status.window.topmost
                    visible = [bool]$Status.window.visible
                }
            } else {
                $null
            }
            runtime = $Status.runtime
            packageRoot = [string]$Status.packageRoot
            settingsPath = [string]$Status.settingsPath
            logs = [ordered]@{
                manager = [string]$Status.logs.manager
                widget = [string]$Status.logs.widget
            }
        }
        $payload | ConvertTo-Json -Depth 10
        return
    }

    Write-Host "CC Switch floating usage widget"
    Write-Host "Status: $($Status.status)"
    Write-Host "Task: $($Status.taskName)"
    if ($Status.task) {
        Write-Host "Task state: $($Status.task.state)"
        Write-Host "Automatic trigger: $($Status.task.automaticTrigger)"
        Write-Host "Last task result: $($Status.task.lastTaskResult)"
    } else {
        Write-Host "Task state: not installed"
    }
    if ($Status.process) {
        Write-Host "Process: PID $($Status.process.processId) $($Status.process.name)"
        Write-Host "Managed by Task Scheduler: $($Status.managedByTaskScheduler)"
        Write-Host "Task Scheduler ancestor present: $($Status.taskSchedulerAncestor)"
        foreach ($entry in $Status.processLineage) {
            Write-Host ("  {0} (PID {1}, parent {2})" -f $entry.name, $entry.processId, $entry.parentProcessId)
        }
    } else {
        Write-Host "Process: none"
    }
    if ($Status.window) {
        Write-Host (
            "Window: {0}x{1} at ({2},{3}), topmost={4}, visible={5}" -f
            $Status.window.width,
            $Status.window.height,
            $Status.window.left,
            $Status.window.top,
            $Status.window.topmost,
            $Status.window.visible
        )
    } else {
        Write-Host "Window: none"
    }
    if ($Status.runtime) {
        Write-Host "Rows: $($Status.runtime.row1) | $($Status.runtime.row2)"
    }
    Write-Host "Package: $($Status.packageRoot)"
    Write-Host "Settings: $($Status.settingsPath)"
}

function Register-WidgetTask {
    param([bool]$Autostart)

    Publish-WidgetPackage | Out-Null
    $powerShellPath = (Get-Command powershell.exe -CommandType Application | Select-Object -First 1).Source
    $arguments = (
        '-NoProfile -STA -NonInteractive -WindowStyle Hidden ' +
        "-ExecutionPolicy Bypass -File `"$WidgetPackagePath`" -TaskHost"
    )
    $taskAction = New-ScheduledTaskAction -Execute $powerShellPath -Argument $arguments
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal `
        -UserId $identity `
        -LogonType Interactive `
        -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -Hidden
    $parameters = @{
        TaskName = $TaskName
        Action = $taskAction
        Principal = $principal
        Settings = $settings
        Description = "Always-on-top local CC Switch usage widget. Separate from CCSwitchUsageDashboard."
        Force = $true
    }
    if ($Autostart) {
        $parameters["Trigger"] = New-ScheduledTaskTrigger -AtLogOn -User $identity
    }
    Register-ScheduledTask @parameters | Out-Null
    Write-ManagerLog "task_registered autostart=$Autostart entry=$WidgetPackagePath"
}

function Start-WidgetTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Task $TaskName is not installed. Run: widget-task.bat install"
    }
    $existing = Get-WidgetStatus
    if ($existing.status -eq "running-task-managed") {
        Write-WidgetStatus -Status $existing
        return
    }
    if ($existing.process -and $existing.window) {
        Write-WidgetStatus -Status $existing
        Write-Warning "A widget process already exists, but it is not task-managed. It was not duplicated."
        return
    }

    Write-ManagerLog "start_requested user=$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
    Start-ScheduledTask -TaskName $TaskName
    $ready = $false
    for ($attempt = 0; $attempt -lt 50; $attempt++) {
        Start-Sleep -Milliseconds 250
        $current = Get-WidgetStatus
        if ($current.status -eq "running-task-managed") {
            $ready = $true
            break
        }
        $currentTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $currentTask -or $currentTask.State -ne "Running") {
            break
        }
    }
    if (-not $ready) {
        $status = Get-WidgetStatus
        Write-WidgetStatus -Status $status
        throw "The widget task did not expose a task-managed top-level window."
    }
    $status = Get-WidgetStatus
    Write-WidgetStatus -Status $status
}

function Stop-WidgetTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Host "Widget task is not installed."
        return
    }
    Write-ManagerLog "stop_requested"
    if ($task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $TaskName
    }
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        Start-Sleep -Milliseconds 250
        $process = Get-WidgetProcess
        if (-not $process) {
            Write-ManagerLog "stop_completed"
            Write-Host "Widget stopped."
            return
        }
    }
    $process = Get-WidgetProcess
    if ($process) {
        Stop-Process -Id ([int]$process.ProcessId) -Force
        Start-Sleep -Milliseconds 250
    }
    if (Get-WidgetProcess) {
        throw "The widget process is still running after stop."
    }
    Write-ManagerLog "stop_completed_with_cleanup"
    Write-Host "Widget stopped."
}

function Uninstall-WidgetTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        try {
            Stop-WidgetTask | Out-Null
        } catch {
            if ($task.State -eq "Running") {
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            }
        }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    if (Test-Path -LiteralPath $RuntimePath) {
        Remove-Item -LiteralPath $RuntimePath -Force
    }
    Write-ManagerLog "task_uninstalled remove_data=$RemoveData"
    if ($RemoveData) {
        $resolvedStateRoot = [System.IO.Path]::GetFullPath($StateRoot)
        $expectedRoot = [System.IO.Path]::GetFullPath(
            (Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget")
        )
        if (-not $resolvedStateRoot.Equals($expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove unexpected state path: $resolvedStateRoot"
        }
        if (Test-Path -LiteralPath $resolvedStateRoot) {
            Remove-Item -LiteralPath $resolvedStateRoot -Recurse -Force
        }
    }
    Write-Host "Uninstalled task: $TaskName"
    if (-not $RemoveData) {
        Write-Host "Settings, package, and logs were kept at: $StateRoot"
    }
}

function Invoke-WidgetValidation {
    Assert-PowerShellSyntax -Path $WidgetSourcePath
    Assert-PowerShellSyntax -Path $CommonSourcePath
    $task = Get-WidgetTaskSnapshot
    $result = [ordered]@{
        valid = $true
        taskName = $TaskName
        repositoryRoot = $RepositoryRoot
        sourceRoot = $SourceRoot
        packageRoot = $PackageRoot
        widgetSource = $WidgetSourcePath
        dashboardManager = $DashboardManagerPath
        dashboardManagerExists = (Test-Path -LiteralPath $DashboardManagerPath)
        scheduledTaskCmdlets = [bool](
            (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue) -and
            (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue) -and
            (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue)
        )
        windowsPowerShell = [bool](Get-Command powershell.exe -ErrorAction SilentlyContinue)
        autonomousDashboardTask = "CCSwitchUsageDashboard"
        taskInstalled = [bool]$task
        taskState = if ($task) { $task.state } else { $null }
    }
    if ($Json) {
        $result | ConvertTo-Json -Depth 4
    } else {
        $result | Format-List
    }
}

function Set-WidgetTaskAutostart {
    param([bool]$Enabled)

    if (-not (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) {
        throw "Task $TaskName is not installed. Run: widget-task.bat install"
    }
    Register-WidgetTask -Autostart $Enabled
    $state = if ($Enabled) { "enabled" } else { "disabled" }
    Write-Host "Widget login autostart $state."
}

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

namespace CcsWidgetManagerNative {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)]
        public struct RECT {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [DllImport("user32.dll")]
        public static extern bool IsWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

        [DllImport("user32.dll")]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    }
}
"@

try {
    switch ($Action) {
        "install" {
            Register-WidgetTask -Autostart $false
            Write-Host "Installed task: $TaskName (no login trigger)"
            Write-Host "Run: widget-task.bat start"
        }
        "start" { Start-WidgetTask }
        "status" {
            $status = Get-WidgetStatus
            Write-WidgetStatus -Status $status
            if ($status.status -ne "running-task-managed") {
                exit 1
            }
            exit 0
        }
        "stop" { Stop-WidgetTask }
        "uninstall" { Uninstall-WidgetTask }
        "publish" {
            $published = Publish-WidgetPackage
            if ($Json) {
                $published | ConvertTo-Json -Depth 4
            } else {
                Write-Host "Published widget: $($published.packageRoot)"
                Write-Host "Entry point: $($published.entryPoint)"
                Write-Host "Dashboard manager: $($published.dashboardManagerPath)"
            }
        }
        "validate" { Invoke-WidgetValidation }
        "enable-autostart" { Set-WidgetTaskAutostart -Enabled $true }
        "disable-autostart" { Set-WidgetTaskAutostart -Enabled $false }
    }
} catch {
    Write-ManagerLog "action_failed action=$Action error=$($_.Exception.Message)"
    Write-Error $_
    exit 1
}
