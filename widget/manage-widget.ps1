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
        "disable-autostart",
        "enable-autofollow",
        "disable-autofollow",
        "lifecycle-status",
        "hide-widget",
        "show-widget",
        "full-shutdown"
    )]
    [string]$Action = "status",

    [switch]$Json,

    [switch]$RemoveData,

    [string]$LifecycleProcessName = ""
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$TaskName = "CCSwitchUsageWidget"
$SupervisorTaskName = "CCSwitchUsageWidgetSupervisor"
$SourceRoot = $PSScriptRoot
$RepositoryRoot = Split-Path -Parent $SourceRoot
$StateRoot = Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget"
$PackageRoot = Join-Path $StateRoot "app"
$LogRoot = Join-Path $StateRoot "logs"
$SettingsPath = Join-Path $StateRoot "settings.json"
$RuntimePath = Join-Path $StateRoot "runtime.json"
$SupervisorRuntimePath = Join-Path $StateRoot "supervisor-runtime.json"
$LifecycleSettingsPath = Join-Path $StateRoot "lifecycle.json"
$ManagerLogPath = Join-Path $LogRoot "manager.log"
$WidgetSourcePath = Join-Path $SourceRoot "widget.ps1"
$CommonSourcePath = Join-Path $SourceRoot "widget-common.ps1"
$LifecycleCommonSourcePath = Join-Path $SourceRoot "lifecycle-common.ps1"
$SupervisorSourcePath = Join-Path $SourceRoot "widget-supervisor.ps1"
$LauncherSourcePath = Join-Path $SourceRoot "hidden-launcher.cs"
$WidgetPackagePath = Join-Path $PackageRoot "widget.ps1"
$CommonPackagePath = Join-Path $PackageRoot "widget-common.ps1"
$LifecycleCommonPackagePath = Join-Path $PackageRoot "lifecycle-common.ps1"
$SupervisorPackagePath = Join-Path $PackageRoot "widget-supervisor.ps1"
$LauncherPackagePath = Join-Path $PackageRoot "hidden-launcher.exe"
$DashboardLauncherPath = Join-Path $env:LOCALAPPDATA "CCSwitchDashboard\bin\hidden-launcher.exe"
$ManifestPath = Join-Path $PackageRoot "manifest.json"
$DashboardManagerPath = Join-Path $RepositoryRoot "manage-dashboard.ps1"

. (Join-Path $SourceRoot "lifecycle-common.ps1")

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

function Compile-HiddenLauncher {
    $compilerCandidates = @(
        (Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"),
        (Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe")
    )
    $compiler = $compilerCandidates |
        Where-Object { Test-Path -LiteralPath $_ } |
        Select-Object -First 1
    if (-not $compiler) {
        throw "The .NET Framework C# compiler was not found."
    }
    if (-not (Test-Path -LiteralPath $LauncherSourcePath)) {
        throw "Hidden launcher source was not found at $LauncherSourcePath"
    }
    if (
        (Test-Path -LiteralPath $LauncherPackagePath) -and
        (Get-Item -LiteralPath $LauncherPackagePath).LastWriteTimeUtc -ge
            (Get-Item -LiteralPath $LauncherSourcePath).LastWriteTimeUtc
    ) {
        return
    }
    $temporaryOutput = "$LauncherPackagePath.tmp.exe"
    $arguments = @(
        "/nologo",
        "/target:winexe",
        "/optimize+",
        "/out:$temporaryOutput",
        $LauncherSourcePath
    )
    $output = & $compiler @arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Hidden launcher compilation failed: $($output -join ' ')"
    }
    Move-Item -LiteralPath $temporaryOutput -Destination $LauncherPackagePath -Force
}

function Publish-WidgetPackage {
    Initialize-ManagerDirectories
    Assert-PowerShellSyntax -Path $WidgetSourcePath
    Assert-PowerShellSyntax -Path $CommonSourcePath
    Assert-PowerShellSyntax -Path $LifecycleCommonSourcePath
    Assert-PowerShellSyntax -Path $SupervisorSourcePath
    if (-not (Test-Path -LiteralPath $DashboardManagerPath)) {
        throw "The durable dashboard manager was not found at $DashboardManagerPath"
    }
    if (-not (Test-Path -LiteralPath $PackageRoot)) {
        New-Item -ItemType Directory -Path $PackageRoot -Force | Out-Null
    }
    Copy-Item -LiteralPath $WidgetSourcePath -Destination $WidgetPackagePath -Force
    Copy-Item -LiteralPath $CommonSourcePath -Destination $CommonPackagePath -Force
    Copy-Item -LiteralPath $LifecycleCommonSourcePath -Destination $LifecycleCommonPackagePath -Force
    Copy-Item -LiteralPath $SupervisorSourcePath -Destination $SupervisorPackagePath -Force
    Compile-HiddenLauncher

    $manifest = [ordered]@{
        name = "CCSwitchUsageWidget"
        version = "1.1.0"
        publishedAt = (Get-Date).ToUniversalTime().ToString("o")
        sourceRoot = $RepositoryRoot
        packageRoot = $PackageRoot
        dashboardManagerPath = $DashboardManagerPath
        widgetManagerPath = $PSCommandPath
        entryPoint = $WidgetPackagePath
        supervisorEntryPoint = $SupervisorPackagePath
        lifecycleCommon = $LifecycleCommonPackagePath
        launcher = $LauncherPackagePath
    }
    $temporaryManifest = "$ManifestPath.tmp"
    $manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryManifest -Encoding UTF8
    Move-Item -LiteralPath $temporaryManifest -Destination $ManifestPath -Force
    Write-ManagerLog "published package=$PackageRoot source=$RepositoryRoot"

    return [pscustomobject][ordered]@{
        packageRoot = $PackageRoot
        entryPoint = $WidgetPackagePath
        supervisorEntryPoint = $SupervisorPackagePath
        lifecycleCommon = $LifecycleCommonPackagePath
        launcher = $LauncherPackagePath
        manifest = $ManifestPath
        dashboardManagerPath = $DashboardManagerPath
        widgetManagerPath = $PSCommandPath
        publishedAt = $manifest.publishedAt
    }
}

function Ensure-WidgetPackage {
    if (
        -not (Test-Path -LiteralPath $WidgetPackagePath) -or
        -not (Test-Path -LiteralPath $CommonPackagePath) -or
        -not (Test-Path -LiteralPath $LifecycleCommonPackagePath) -or
        -not (Test-Path -LiteralPath $SupervisorPackagePath) -or
        -not (Test-Path -LiteralPath $LauncherPackagePath) -or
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

function Get-WidgetProcessList {
    $runtime = Get-WidgetRuntimeState
    $foundProcesses = New-Object System.Collections.ArrayList
    if ($runtime -and $runtime.pid) {
        $process = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$runtime.pid)" -ErrorAction SilentlyContinue
        if (
            $process -and
            $process.Name -eq "powershell.exe" -and
            $process.CommandLine -and
            $process.CommandLine.IndexOf($WidgetPackagePath, [StringComparison]::OrdinalIgnoreCase) -ge 0
        ) {
            $foundProcesses.Add($process) | Out-Null
        }
    }

    foreach ($process in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -eq "powershell.exe" -and
            $_.CommandLine -and
            $_.CommandLine.IndexOf($WidgetPackagePath, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
            $_.CommandLine -match "-TaskHost"
        })) {
        if (-not ($foundProcesses | Where-Object { $_.ProcessId -eq $process.ProcessId })) {
            $foundProcesses.Add($process) | Out-Null
        }
    }
    return @($foundProcesses)
}

function Get-WidgetProcess {
    return Get-WidgetProcessList | Select-Object -First 1
}

function Get-LifecycleSettingsState {
    $settings = Read-LifecycleSettings -Path $LifecycleSettingsPath
    if (-not [string]::IsNullOrWhiteSpace($LifecycleProcessName)) {
        $settings.ProcessName = Normalize-LifecycleProcessName `
            -ProcessName $LifecycleProcessName
    }
    return $settings
}

function Save-LifecycleSettingsState {
    param($Settings)

    Write-LifecycleSettings -Path $LifecycleSettingsPath -Settings $Settings
}

function Get-TargetProcesses {
    param([string]$ProcessName)

    return @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
}

function Get-SupervisorRuntimeState {
    if (-not (Test-Path -LiteralPath $SupervisorRuntimePath)) {
        return $null
    }
    try {
        return Get-Content -LiteralPath $SupervisorRuntimePath -Raw -Encoding UTF8 |
            ConvertFrom-Json
    } catch {
        return $null
    }
}

function Get-SupervisorProcessList {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -eq "powershell.exe" -and
            $_.CommandLine -and
            $_.CommandLine.IndexOf(
                $SupervisorPackagePath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0 -and
            $_.CommandLine -match "-TaskHost"
        })
}

function Get-SupervisorProcess {
    return Get-SupervisorProcessList | Select-Object -First 1
}

function Get-SupervisorTaskSnapshot {
    $task = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return $null
    }
    $info = Get-ScheduledTaskInfo -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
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

function Get-VisibleConsoleWindows {
    $windows = New-Object System.Collections.ArrayList
    [CcsWidgetManagerNative.Native]::EnumWindows(
        {
            param($handle, $parameter)
            if (-not [CcsWidgetManagerNative.Native]::IsWindowVisible($handle)) {
                return $true
            }
            $classBuffer = New-Object System.Text.StringBuilder 256
            $titleBuffer = New-Object System.Text.StringBuilder 512
            [CcsWidgetManagerNative.Native]::GetClassName(
                $handle,
                $classBuffer,
                $classBuffer.Capacity
            ) | Out-Null
            [CcsWidgetManagerNative.Native]::GetWindowText(
                $handle,
                $titleBuffer,
                $titleBuffer.Capacity
            ) | Out-Null
            $className = $classBuffer.ToString()
            if ($className -match "^(CASCADIA_HOSTING_WINDOW_CLASS|ConsoleWindowClass)$") {
                [uint32]$ownerPid = 0
                [CcsWidgetManagerNative.Native]::GetWindowThreadProcessId(
                    $handle,
                    [ref]$ownerPid
                ) | Out-Null
                $windows.Add([pscustomobject][ordered]@{
                    handle = $handle.ToInt64()
                    processId = [int]$ownerPid
                    className = $className
                    title = $titleBuffer.ToString()
                }) | Out-Null
            }
            return $true
        },
        [IntPtr]::Zero
    ) | Out-Null
    return @($windows)
}

function Get-PeSubsystem {
    param([string]$Path)

    $stream = [IO.File]::Open(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::ReadWrite
    )
    try {
        $reader = New-Object IO.BinaryReader($stream)
        try {
            if ($reader.ReadUInt16() -ne 0x5A4D) {
                return $null
            }
            $stream.Position = 0x3C
            $peOffset = $reader.ReadInt32()
            $stream.Position = $peOffset
            if ($reader.ReadUInt32() -ne 0x00004550) {
                return $null
            }
            $stream.Position = $peOffset + 24 + 68
            return $reader.ReadUInt16()
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Get-LifecycleChainInspection {
    $allProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $chain = New-Object System.Collections.ArrayList
    foreach ($process in $allProcesses) {
        if (-not $process.CommandLine) {
            continue
        }
        $role = $null
        if (
            $process.Name -eq "hidden-launcher.exe" -and
            $process.CommandLine.IndexOf(
                $DashboardLauncherPath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0 -and
            $process.CommandLine -match "\sdashboard-run(\s|$)"
        ) {
            $role = "dashboard-launcher"
        } elseif (
            $process.Name -eq "hidden-launcher.exe" -and
            $process.CommandLine.IndexOf(
                $LauncherPackagePath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0
        ) {
            if ($process.CommandLine -match "\ssupervisor(\s|$)") {
                $role = "supervisor-launcher"
            } elseif ($process.CommandLine -match "\swidget(\s|$)") {
                $role = "widget-launcher"
            } elseif ($process.CommandLine -match "\sdashboard-start(\s|$)") {
                $role = "dashboard-start-launcher"
            } else {
                $role = "lifecycle-launcher"
            }
        } elseif (
            $process.Name -eq "powershell.exe" -and
            $process.CommandLine.IndexOf(
                $SupervisorPackagePath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0
        ) {
            $role = "supervisor"
        } elseif (
            $process.Name -eq "powershell.exe" -and
            $process.CommandLine.IndexOf(
                $WidgetPackagePath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0
        ) {
            $role = "widget-host"
        } elseif (
            $process.Name -eq "powershell.exe" -and
            $process.CommandLine.IndexOf(
                $DashboardManagerPath,
                [StringComparison]::OrdinalIgnoreCase
            ) -ge 0 -and
            $process.CommandLine -match "-Action\s+(run|start)"
        ) {
            $role = "dashboard-runner"
        }
        if (-not $role) {
            continue
        }
        $mainWindow = Get-Process -Id ([int]$process.ProcessId) -ErrorAction SilentlyContinue
        $mainHandle = if ($mainWindow) { $mainWindow.MainWindowHandle } else { [IntPtr]::Zero }
        $mainVisible = [bool](
            $mainHandle -ne [IntPtr]::Zero -and
            [CcsWidgetManagerNative.Native]::IsWindowVisible($mainHandle)
        )
        $chain.Add([pscustomobject][ordered]@{
            processId = [int]$process.ProcessId
            parentProcessId = [int]$process.ParentProcessId
            name = [string]$process.Name
            role = $role
            mainWindowHandle = $mainHandle.ToInt64()
            mainWindowVisible = $mainVisible
            commandLine = [string]$process.CommandLine
        }) | Out-Null
    }

    $baseIds = @($chain | ForEach-Object { $_.processId })
    foreach ($conhost in @($allProcesses | Where-Object {
        $_.Name -eq "conhost.exe" -and $_.ParentProcessId -in $baseIds
    })) {
        $chain.Add([pscustomobject][ordered]@{
            processId = [int]$conhost.ProcessId
            parentProcessId = [int]$conhost.ParentProcessId
            name = [string]$conhost.Name
            role = "console-host"
            mainWindowHandle = [int64]0
            mainWindowVisible = $false
            commandLine = [string]$conhost.CommandLine
        }) | Out-Null
    }

    $visibleConsoleWindows = @(Get-VisibleConsoleWindows)
    $widgetRuntime = Get-WidgetRuntimeState
    $widgetWindow = Get-WidgetWindowInspection -Runtime $widgetRuntime
    $launcherSubsystem = Get-PeSubsystem -Path $LauncherPackagePath
    $helperVisibleWindowCount = @(
        $chain | Where-Object {
            $_.role -ne "widget-host" -and $_.mainWindowVisible
        }
    ).Count
    return [pscustomobject][ordered]@{
        processes = @($chain)
        processCount = $chain.Count
        consoleHostProcessCount = @($chain | Where-Object { $_.role -eq "console-host" }).Count
        helperVisibleWindowCount = $helperVisibleWindowCount
        visibleConsoleWindowCount = $visibleConsoleWindows.Count
        visibleConsoleWindows = $visibleConsoleWindows
        visibleWidgetWindowCount = if (
            $widgetRuntime -and
            -not $widgetRuntime.manualHidden -and
            $widgetWindow -and
            $widgetWindow.visible
        ) {
            1
        } else {
            0
        }
        launcher = $LauncherPackagePath
        launchMode = "winexe-create-no-window"
        launcherSubsystem = $launcherSubsystem
        windowsGuiSubsystem = $launcherSubsystem -eq 2
        createNoWindow = $true
    }
}

function Get-SupervisorStatus {
    $settings = Get-LifecycleSettingsState
    $targetProcesses = @(Get-TargetProcesses -ProcessName $settings.ProcessName)
    $widgetProcesses = @(Get-WidgetProcessList)
    $widgetTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $supervisorTask = Get-SupervisorTaskSnapshot
    $supervisorProcess = Get-SupervisorProcess
    $runtime = Get-SupervisorRuntimeState
    $schedulerService = Get-CimInstance Win32_Service -Filter "Name='Schedule'" -ErrorAction SilentlyContinue
    $schedulerServicePid = if ($schedulerService) { [int]$schedulerService.ProcessId } else { $null }
    $lineage = @()
    $taskSchedulerAncestor = $false
    if ($supervisorProcess) {
        $lineage = @(Get-ProcessLineage -ProcessId ([int]$supervisorProcess.ProcessId))
        $taskSchedulerAncestor = @(
            $lineage | Where-Object {
                ($schedulerServicePid -and $_.processId -eq $schedulerServicePid) -or
                $_.name -match "^taskhostw\.exe$" -or
                ($_.name -match "^svchost\.exe$" -and $_.commandLine -match "Schedule")
            }
        ).Count -gt 0
    }
    $managedByTaskScheduler = [bool](
        $supervisorProcess -and
        $supervisorTask -and
        $supervisorTask.state -eq "Running" -and
        $taskSchedulerAncestor
    )
    $status = "stopped"
    if (-not $supervisorTask) {
        $status = "not-installed"
    }
    if ($supervisorProcess -and $managedByTaskScheduler) {
        $status = "running-task-managed"
    } elseif ($supervisorProcess) {
        $status = "running-unmanaged"
    } elseif ($supervisorTask -and $supervisorTask.state -eq "Running") {
        $status = "task-running-no-process"
    }
    $action = Get-LifecycleAction `
        -AutoFollow ([bool]$settings.AutoFollow) `
        -SupervisorRunning ($status -eq "running-task-managed") `
        -TargetRunning ($targetProcesses.Count -gt 0) `
        -WidgetProcessCount $widgetProcesses.Count `
        -WidgetTaskRunning ([bool]($widgetTask -and $widgetTask.State -eq "Running")) `
        -ManualHidden ([bool]$settings.ManualHidden) `
        -FullShutdown ([bool]$settings.FullShutdown)
    $followState = if ($settings.FullShutdown) {
        "shutdown"
    } elseif (-not $settings.AutoFollow) {
        "disabled"
    } elseif ($settings.ManualHidden) {
        "manual-hidden"
    } elseif ($status -ne "running-task-managed") {
        "supervisor-unavailable"
    } elseif ($targetProcesses.Count -gt 0 -and $widgetProcesses.Count -eq 1) {
        "following"
    } elseif ($targetProcesses.Count -gt 0) {
        "waiting-for-widget"
    } elseif ($widgetProcesses.Count -gt 0) {
        "waiting-to-close-widget"
    } else {
        "waiting-for-cc-switch"
    }
    $chain = Get-LifecycleChainInspection
    return [pscustomobject][ordered]@{
        status = $status
        taskName = $SupervisorTaskName
        task = $supervisorTask
        process = if ($supervisorProcess) {
            [pscustomobject][ordered]@{
                processId = [int]$supervisorProcess.ProcessId
                parentProcessId = [int]$supervisorProcess.ParentProcessId
                name = $supervisorProcess.Name
                commandLine = $supervisorProcess.CommandLine
            }
        } else {
            $null
        }
        processLineage = $lineage
        managedByTaskScheduler = $managedByTaskScheduler
        taskSchedulerAncestor = $taskSchedulerAncestor
        settings = $settings
        targetProcessName = $settings.ProcessName
        targetProcesses = @(
            $targetProcesses | ForEach-Object {
                [pscustomobject][ordered]@{
                    processId = [int]$_.Id
                    processName = $_.ProcessName
                }
            }
        )
        widgetProcessCount = $widgetProcesses.Count
        widgetTaskRunning = [bool]($widgetTask -and $widgetTask.State -eq "Running")
        followState = $followState
        recommendedAction = $action
        runtime = $runtime
        lifecycleChain = $chain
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
    $lifecycle = Get-SupervisorStatus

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
        lifecycleSettingsPath = $LifecycleSettingsPath
        lifecycle = $lifecycle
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
            lifecycleSettingsPath = [string]$Status.lifecycleSettingsPath
            lifecycle = if ($Status.lifecycle) {
                [ordered]@{
                    status = [string]$Status.lifecycle.status
                    taskName = [string]$Status.lifecycle.taskName
                    taskState = if ($Status.lifecycle.task) {
                        [string]$Status.lifecycle.task.state
                    } else {
                        $null
                    }
                    automaticTrigger = if ($Status.lifecycle.task) {
                        [bool]$Status.lifecycle.task.automaticTrigger
                    } else {
                        $false
                    }
                    process = if ($Status.lifecycle.process) {
                        [ordered]@{
                            processId = [int]$Status.lifecycle.process.processId
                            parentProcessId = [int]$Status.lifecycle.process.parentProcessId
                            name = [string]$Status.lifecycle.process.name
                            commandLine = [string]$Status.lifecycle.process.commandLine
                        }
                    } else {
                        $null
                    }
                    managedByTaskScheduler = [bool]$Status.lifecycle.managedByTaskScheduler
                    taskSchedulerAncestor = [bool]$Status.lifecycle.taskSchedulerAncestor
                    autoFollow = [bool]$Status.lifecycle.settings.AutoFollow
                    manualHidden = [bool]$Status.lifecycle.settings.ManualHidden
                    fullShutdown = [bool]$Status.lifecycle.settings.FullShutdown
                    processName = [string]$Status.lifecycle.targetProcessName
                    targetProcesses = @($Status.lifecycle.targetProcesses)
                    widgetProcessCount = [int]$Status.lifecycle.widgetProcessCount
                    widgetTaskRunning = [bool]$Status.lifecycle.widgetTaskRunning
                    followState = [string]$Status.lifecycle.followState
                    recommendedAction = [string]$Status.lifecycle.recommendedAction
                    runtime = $Status.lifecycle.runtime
                    launcher = [string]$Status.lifecycle.lifecycleChain.launcher
                    launchMode = [string]$Status.lifecycle.lifecycleChain.launchMode
                    launcherSubsystem = [int]$Status.lifecycle.lifecycleChain.launcherSubsystem
                    windowsGuiSubsystem = [bool]$Status.lifecycle.lifecycleChain.windowsGuiSubsystem
                    createNoWindow = [bool]$Status.lifecycle.lifecycleChain.createNoWindow
                    lifecycleProcessCount = [int]$Status.lifecycle.lifecycleChain.processCount
                    consoleHostProcessCount = [int]$Status.lifecycle.lifecycleChain.consoleHostProcessCount
                    helperVisibleWindowCount = [int]$Status.lifecycle.lifecycleChain.helperVisibleWindowCount
                    visibleConsoleWindowCount = [int]$Status.lifecycle.lifecycleChain.visibleConsoleWindowCount
                    visibleWidgetWindowCount = [int]$Status.lifecycle.lifecycleChain.visibleWidgetWindowCount
                    visibleConsoleWindows = @($Status.lifecycle.lifecycleChain.visibleConsoleWindows)
                    lifecycleProcesses = @($Status.lifecycle.lifecycleChain.processes)
                }
            } else {
                $null
            }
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
    if ($Status.lifecycle) {
        Write-Host "Lifecycle supervisor: $($Status.lifecycle.status)"
        Write-Host "Auto-follow: $($Status.lifecycle.settings.AutoFollow)"
        Write-Host "Manual hidden: $($Status.lifecycle.settings.ManualHidden)"
        Write-Host "Full shutdown state: $($Status.lifecycle.settings.FullShutdown)"
        Write-Host "Follow state: $($Status.lifecycle.followState)"
        Write-Host "Target process: $($Status.lifecycle.targetProcessName)"
        Write-Host "Target processes: $($Status.lifecycle.targetProcesses.Count)"
        Write-Host "Widget process count: $($Status.lifecycle.widgetProcessCount)"
        Write-Host (
            "Visible console windows: " +
            "$($Status.lifecycle.lifecycleChain.visibleConsoleWindowCount)"
        )
        Write-Host (
            "Visible helper windows: " +
            "$($Status.lifecycle.lifecycleChain.helperVisibleWindowCount)"
        )
        Write-Host (
            "Visible widget windows: " +
            "$($Status.lifecycle.lifecycleChain.visibleWidgetWindowCount)"
        )
        Write-Host (
            "Lifecycle console-host processes: " +
            "$($Status.lifecycle.lifecycleChain.consoleHostProcessCount)"
        )
        Write-Host "Launcher create-no-window: $($Status.lifecycle.lifecycleChain.createNoWindow)"
        if ($Status.lifecycle.process) {
            Write-Host "Supervisor PID: $($Status.lifecycle.process.processId)"
            Write-Host (
                "Supervisor managed by Task Scheduler: " +
                "$($Status.lifecycle.managedByTaskScheduler)"
            )
        }
    }
    Write-Host "Package: $($Status.packageRoot)"
    Write-Host "Settings: $($Status.settingsPath)"
}

function Register-WidgetTask {
    Publish-WidgetPackage | Out-Null
    $taskAction = New-ScheduledTaskAction `
        -Execute $LauncherPackagePath `
        -Argument "widget"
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
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $taskAction `
        -Principal $principal `
        -Settings $settings `
        -Description "Always-on-top local CC Switch usage widget. Separate from CCSwitchUsageDashboard." `
        -Force | Out-Null
    Write-ManagerLog "widget_task_registered launcher=$LauncherPackagePath entry=$WidgetPackagePath"
}

function Register-SupervisorTask {
    param([switch]$StartNow)

    Publish-WidgetPackage | Out-Null
    $taskAction = New-ScheduledTaskAction `
        -Execute $LauncherPackagePath `
        -Argument "supervisor"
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
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    Register-ScheduledTask `
        -TaskName $SupervisorTaskName `
        -Action $taskAction `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description "Hidden per-user CC Switch desktop lifecycle supervisor." `
        -Force | Out-Null
    Write-ManagerLog "supervisor_task_registered launcher=$LauncherPackagePath entry=$SupervisorPackagePath"
    if ($StartNow) {
        Start-SupervisorTask | Out-Null
    }
}

function Start-SupervisorTask {
    $task = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Supervisor task $SupervisorTaskName is not installed."
    }
    $processes = @(Get-SupervisorProcessList)
    if ($task.State -eq "Running" -and $processes.Count -eq 1) {
        return
    }
    if ($task.State -eq "Running" -and $processes.Count -eq 0) {
        Stop-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 250
    }
    Write-ManagerLog "supervisor_start_requested"
    Start-ScheduledTask -TaskName $SupervisorTaskName
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        Start-Sleep -Milliseconds 250
        $currentTask = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
        $currentProcesses = @(Get-SupervisorProcessList)
        if ($currentTask -and $currentTask.State -eq "Running" -and $currentProcesses.Count -eq 1) {
            return
        }
    }
    throw "The lifecycle supervisor did not start as a single process."
}

function Stop-SupervisorTask {
    $task = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Write-ManagerLog "supervisor_stop_requested"
        Stop-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    }
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        Start-Sleep -Milliseconds 250
        if (-not (Get-SupervisorProcess)) {
            return
        }
    }
    foreach ($process in @(Get-SupervisorProcessList)) {
        Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction SilentlyContinue
    }
}

function Start-WidgetTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Task $TaskName is not installed. Run: widget-task.bat install"
    }
    Start-SupervisorTask
    $lifecycleSettings = Get-LifecycleSettingsState
    $targetProcesses = @(Get-TargetProcesses -ProcessName $lifecycleSettings.ProcessName)
    if ($lifecycleSettings.AutoFollow -and $targetProcesses.Count -eq 0) {
        $waitingStatus = Get-WidgetStatus
        Write-WidgetStatus -Status $waitingStatus
        Write-Host "Waiting for $($lifecycleSettings.ProcessName).exe before starting the widget."
        return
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
    param([switch]$KeepSupervisor)

    if (-not $KeepSupervisor) {
        Stop-SupervisorTask
    }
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
    $supervisorTask = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    if ($task -or $supervisorTask) {
        try {
            Stop-WidgetTask | Out-Null
        } catch {
            if ($task -and $task.State -eq "Running") {
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            }
            if ($supervisorTask -and $supervisorTask.State -eq "Running") {
                Stop-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
            }
        }
    }
    if ($task) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    if ($supervisorTask) {
        Unregister-ScheduledTask -TaskName $SupervisorTaskName -Confirm:$false
    }
    if (Test-Path -LiteralPath $RuntimePath) {
        Remove-Item -LiteralPath $RuntimePath -Force
    }
    if (Test-Path -LiteralPath $SupervisorRuntimePath) {
        Remove-Item -LiteralPath $SupervisorRuntimePath -Force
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
    Write-Host "Uninstalled tasks: $TaskName, $SupervisorTaskName"
    if (-not $RemoveData) {
        Write-Host "Settings, package, and logs were kept at: $StateRoot"
    }
}

function Install-WidgetLifecycle {
    $settings = Read-LifecycleSettings -Path $LifecycleSettingsPath
    if ($settings.FullShutdown) {
        $settings.AutoFollow = $true
        $settings.ManualHidden = $false
        $settings.FullShutdown = $false
    }
    if (-not [string]::IsNullOrWhiteSpace($LifecycleProcessName)) {
        $settings.ProcessName = Normalize-LifecycleProcessName `
            -ProcessName $LifecycleProcessName
    }
    Save-LifecycleSettingsState -Settings $settings

    Register-WidgetTask
    Register-SupervisorTask -StartNow

    $targetProcesses = @(Get-TargetProcesses -ProcessName $settings.ProcessName)
    if ($settings.AutoFollow -and $targetProcesses.Count -gt 0) {
        Start-WidgetTask | Out-Null
    }
    $status = Get-WidgetStatus
    Write-WidgetStatus -Status $status
}

function Set-WidgetAutoFollow {
    param([bool]$Enabled)

    $settings = Read-LifecycleSettings -Path $LifecycleSettingsPath
    if (-not [string]::IsNullOrWhiteSpace($LifecycleProcessName)) {
        $settings.ProcessName = Normalize-LifecycleProcessName `
            -ProcessName $LifecycleProcessName
    }
    $settings.AutoFollow = $Enabled
    if ($Enabled) {
        $settings.FullShutdown = $false
    }
    Save-LifecycleSettingsState -Settings $settings

    $widgetTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $supervisorTask = Get-ScheduledTask -TaskName $SupervisorTaskName -ErrorAction SilentlyContinue
    if (-not $widgetTask -or -not $supervisorTask) {
        if (-not $Enabled) {
            throw "Widget lifecycle tasks are not installed."
        }
        Register-WidgetTask
        Register-SupervisorTask
    }

    if ($Enabled) {
        Start-SupervisorTask
        $targetProcesses = @(Get-TargetProcesses -ProcessName $settings.ProcessName)
        if ($targetProcesses.Count -gt 0) {
            Start-WidgetTask | Out-Null
        }
    } else {
        Stop-WidgetTask -KeepSupervisor | Out-Null
        Start-SupervisorTask
    }

    $state = if ($Enabled) { "enabled" } else { "disabled" }
    $status = Get-WidgetStatus
    Write-ManagerLog "auto_follow_$state process=$($settings.ProcessName)"
    Write-WidgetStatus -Status $status
}

function Start-WidgetProcessNow {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Task $TaskName is not installed."
    }
    if (@(Get-WidgetProcessList).Count -gt 0) {
        return
    }
    Start-ScheduledTask -TaskName $TaskName
    for ($attempt = 0; $attempt -lt 60; $attempt++) {
        Start-Sleep -Milliseconds 250
        if (@(Get-WidgetProcessList).Count -eq 1) {
            return
        }
        $currentTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $currentTask -or $currentTask.State -ne "Running") {
            break
        }
    }
    throw "The widget process did not start."
}

function Set-WidgetManualHidden {
    param([bool]$Hidden)

    $settings = Read-LifecycleSettings -Path $LifecycleSettingsPath
    $settings.ManualHidden = $Hidden
    $settings.FullShutdown = $false
    Save-LifecycleSettingsState -Settings $settings

    Start-SupervisorTask
    Start-WidgetProcessNow
    $ready = $false
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        Start-Sleep -Milliseconds 100
        $runtime = Get-WidgetRuntimeState
        $window = Get-WidgetWindowInspection -Runtime $runtime
        if (
            $runtime -and
            [bool]$runtime.manualHidden -eq $Hidden -and
            $window -and
            [bool]$window.visible -ne $Hidden
        ) {
            $ready = $true
            break
        }
    }
    $state = if ($Hidden) { "hidden" } else { "shown" }
    Write-ManagerLog "widget_manual_$state process=$($settings.ProcessName)"
    $status = Get-WidgetStatus
    Write-WidgetStatus -Status $status
    if (-not $ready) {
        throw "The widget surface did not reach manual-hidden=$Hidden."
    }
}

function Invoke-HiddenDashboardStop {
    if (-not (Test-Path -LiteralPath $DashboardManagerPath)) {
        throw "Dashboard manager was not found at $DashboardManagerPath"
    }
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
    $startInfo.Arguments = (
        '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action stop' -f `
        $DashboardManagerPath
    )
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) {
        throw "Dashboard stop helper exited with code $($process.ExitCode)."
    }
    $process.Dispose()
}

function Invoke-WidgetFullShutdown {
    $settings = Read-LifecycleSettings -Path $LifecycleSettingsPath
    $settings.AutoFollow = $false
    $settings.ManualHidden = $false
    $settings.FullShutdown = $true
    Save-LifecycleSettingsState -Settings $settings
    Write-ManagerLog "full_shutdown_requested"

    try {
        Invoke-HiddenDashboardStop
    } catch {
        Write-ManagerLog "full_shutdown_dashboard_error error=$($_.Exception.Message)"
    }
    Stop-SupervisorTask
    Stop-WidgetTask -KeepSupervisor | Out-Null
    Write-ManagerLog "full_shutdown_completed"
}

function Write-LifecycleStatus {
    $lifecycle = Get-SupervisorStatus
    if ($Json) {
        $payload = [ordered]@{
            status = [string]$lifecycle.status
            taskName = [string]$lifecycle.taskName
            task = if ($lifecycle.task) {
                [ordered]@{
                    installed = [bool]$lifecycle.task.installed
                    state = [string]$lifecycle.task.state
                    lastRunTime = if ($lifecycle.task.lastRunTime) {
                        $lifecycle.task.lastRunTime.ToString("o")
                    } else {
                        $null
                    }
                    lastTaskResult = $lifecycle.task.lastTaskResult
                    nextRunTime = if ($lifecycle.task.nextRunTime) {
                        $lifecycle.task.nextRunTime.ToString("o")
                    } else {
                        $null
                    }
                    automaticTrigger = [bool]$lifecycle.task.automaticTrigger
                }
            } else {
                $null
            }
            process = if ($lifecycle.process) {
                [ordered]@{
                    processId = [int]$lifecycle.process.processId
                    parentProcessId = [int]$lifecycle.process.parentProcessId
                    name = [string]$lifecycle.process.name
                    commandLine = [string]$lifecycle.process.commandLine
                }
            } else {
                $null
            }
            processLineage = @($lifecycle.processLineage)
            managedByTaskScheduler = [bool]$lifecycle.managedByTaskScheduler
            taskSchedulerAncestor = [bool]$lifecycle.taskSchedulerAncestor
            autoFollow = [bool]$lifecycle.settings.AutoFollow
            manualHidden = [bool]$lifecycle.settings.ManualHidden
            fullShutdown = [bool]$lifecycle.settings.FullShutdown
            processName = [string]$lifecycle.targetProcessName
            targetProcesses = @($lifecycle.targetProcesses)
            widgetProcessCount = [int]$lifecycle.widgetProcessCount
            widgetTaskRunning = [bool]$lifecycle.widgetTaskRunning
            followState = [string]$lifecycle.followState
            recommendedAction = [string]$lifecycle.recommendedAction
            runtime = $lifecycle.runtime
            launcher = [string]$lifecycle.lifecycleChain.launcher
            launchMode = [string]$lifecycle.lifecycleChain.launchMode
            launcherSubsystem = [int]$lifecycle.lifecycleChain.launcherSubsystem
            windowsGuiSubsystem = [bool]$lifecycle.lifecycleChain.windowsGuiSubsystem
            createNoWindow = [bool]$lifecycle.lifecycleChain.createNoWindow
            lifecycleProcessCount = [int]$lifecycle.lifecycleChain.processCount
            consoleHostProcessCount = [int]$lifecycle.lifecycleChain.consoleHostProcessCount
            helperVisibleWindowCount = [int]$lifecycle.lifecycleChain.helperVisibleWindowCount
            visibleConsoleWindowCount = [int]$lifecycle.lifecycleChain.visibleConsoleWindowCount
            visibleWidgetWindowCount = [int]$lifecycle.lifecycleChain.visibleWidgetWindowCount
            visibleConsoleWindows = @($lifecycle.lifecycleChain.visibleConsoleWindows)
            lifecycleProcesses = @($lifecycle.lifecycleChain.processes)
        }
        $payload | ConvertTo-Json -Depth 8
        return
    }
    Write-Host "CC Switch widget lifecycle"
    Write-Host "Supervisor status: $($lifecycle.status)"
    Write-Host "Supervisor task: $($lifecycle.taskName)"
    Write-Host "Auto-follow: $($lifecycle.settings.AutoFollow)"
    Write-Host "Manual hidden: $($lifecycle.settings.ManualHidden)"
    Write-Host "Full shutdown state: $($lifecycle.settings.FullShutdown)"
    Write-Host "Target process: $($lifecycle.targetProcessName)"
    Write-Host "Target processes: $($lifecycle.targetProcesses.Count)"
    Write-Host "Widget processes: $($lifecycle.widgetProcessCount)"
    Write-Host "Widget task running: $($lifecycle.widgetTaskRunning)"
    Write-Host "Follow state: $($lifecycle.followState)"
    Write-Host "Recommended action: $($lifecycle.recommendedAction)"
    Write-Host "Launcher mode: $($lifecycle.lifecycleChain.launchMode)"
    Write-Host "Launcher subsystem: $($lifecycle.lifecycleChain.launcherSubsystem)"
    Write-Host "Visible console windows: $($lifecycle.lifecycleChain.visibleConsoleWindowCount)"
    Write-Host "Visible helper windows: $($lifecycle.lifecycleChain.helperVisibleWindowCount)"
    Write-Host "Visible widget windows: $($lifecycle.lifecycleChain.visibleWidgetWindowCount)"
    Write-Host "Console-host processes: $($lifecycle.lifecycleChain.consoleHostProcessCount)"
}

function Invoke-WidgetValidation {
    Assert-PowerShellSyntax -Path $WidgetSourcePath
    Assert-PowerShellSyntax -Path $CommonSourcePath
    Assert-PowerShellSyntax -Path $LifecycleCommonSourcePath
    Assert-PowerShellSyntax -Path $SupervisorSourcePath
    $task = Get-WidgetTaskSnapshot
    $supervisorTask = Get-SupervisorTaskSnapshot
    $lifecycle = Get-LifecycleSettingsState
    $result = [ordered]@{
        valid = $true
        taskName = $TaskName
        repositoryRoot = $RepositoryRoot
        sourceRoot = $SourceRoot
        packageRoot = $PackageRoot
        widgetSource = $WidgetSourcePath
        supervisorSource = $SupervisorSourcePath
        lifecycleCommonSource = $LifecycleCommonSourcePath
        launcherSource = $LauncherSourcePath
        launcherSourceExists = (Test-Path -LiteralPath $LauncherSourcePath)
        launcherPackage = $LauncherPackagePath
        launchMode = "winexe-create-no-window"
        launcherSubsystem = if (Test-Path -LiteralPath $LauncherPackagePath) {
            Get-PeSubsystem -Path $LauncherPackagePath
        } else {
            $null
        }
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
        supervisorTaskName = $SupervisorTaskName
        supervisorTaskInstalled = [bool]$supervisorTask
        supervisorTaskState = if ($supervisorTask) { $supervisorTask.state } else { $null }
        supervisorLogonTrigger = if ($supervisorTask) { $supervisorTask.automaticTrigger } else { $false }
        autoFollow = [bool]$lifecycle.AutoFollow
        lifecycleProcessName = [string]$lifecycle.ProcessName
        lifecycleCommands = @(
            "enable-autofollow",
            "disable-autofollow",
            "lifecycle-status",
            "hide-widget",
            "show-widget",
            "full-shutdown"
        )
    }
    if ($Json) {
        $result | ConvertTo-Json -Depth 4
    } else {
        $result | Format-List
    }
}

function Set-WidgetTaskAutostart {
    param([bool]$Enabled)

    Set-WidgetAutoFollow -Enabled $Enabled
}

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace CcsWidgetManagerNative {
    public static class Native {
        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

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

        [DllImport("user32.dll")]
        public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetClassName(IntPtr hWnd, StringBuilder text, int count);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    }
}
"@

try {
    switch ($Action) {
        "install" { Install-WidgetLifecycle }
        "start" { Start-WidgetTask }
        "status" {
            $status = Get-WidgetStatus
            Write-WidgetStatus -Status $status
            $lifecycleHealthy = [bool](
                $status.lifecycle -and
                $status.lifecycle.status -eq "running-task-managed" -and
                (
                    $status.lifecycle.followState -eq "following" -or
                    $status.lifecycle.followState -eq "waiting-for-cc-switch" -or
                    $status.lifecycle.followState -eq "manual-hidden" -or
                    $status.lifecycle.followState -eq "disabled"
                )
            )
            if ($status.status -ne "running-task-managed" -and -not $lifecycleHealthy) {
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
                Write-Host "Supervisor: $($published.supervisorEntryPoint)"
                Write-Host "Dashboard manager: $($published.dashboardManagerPath)"
            }
        }
        "validate" { Invoke-WidgetValidation }
        "enable-autostart" { Set-WidgetAutoFollow -Enabled $true }
        "disable-autostart" { Set-WidgetAutoFollow -Enabled $false }
        "enable-autofollow" { Set-WidgetAutoFollow -Enabled $true }
        "disable-autofollow" { Set-WidgetAutoFollow -Enabled $false }
        "hide-widget" { Set-WidgetManualHidden -Hidden $true }
        "show-widget" { Set-WidgetManualHidden -Hidden $false }
        "full-shutdown" { Invoke-WidgetFullShutdown }
        "lifecycle-status" {
            $lifecycle = Get-SupervisorStatus
            Write-LifecycleStatus
            if (
                $lifecycle.status -ne "running-task-managed" -or
                $lifecycle.followState -eq "supervisor-unavailable"
            ) {
                exit 1
            }
            exit 0
        }
    }
} catch {
    Write-ManagerLog "action_failed action=$Action error=$($_.Exception.Message)"
    Write-Error $_
    exit 1
}
