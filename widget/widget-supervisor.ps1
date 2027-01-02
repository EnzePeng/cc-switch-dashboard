[CmdletBinding()]
param(
    [switch]$TaskHost,
    [string]$ProcessNameOverride = "",
    [int]$PollMilliseconds = 1500,
    [int]$MaxIterations = 0,
    [string]$StateRootOverride = "",
    [string]$MutexNameOverride = "",
    [string]$WidgetTaskNameOverride = "",
    [switch]$SkipTaskControl
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$script:SupervisorRoot = $PSScriptRoot
. (Join-Path $script:SupervisorRoot "lifecycle-common.ps1")

$script:AppName = "CCSwitchUsageWidget"
$script:WidgetTaskName = if ($WidgetTaskNameOverride) {
    $WidgetTaskNameOverride
} else {
    "CCSwitchUsageWidget"
}
$script:SupervisorTaskName = "CCSwitchUsageWidgetSupervisor"
$script:StateRoot = if ($StateRootOverride) {
    [IO.Path]::GetFullPath($StateRootOverride)
} else {
    Join-Path $env:LOCALAPPDATA $script:AppName
}
$script:LogRoot = Join-Path $script:StateRoot "logs"
$script:LifecycleSettingsPath = Join-Path $script:StateRoot "lifecycle.json"
$script:RuntimePath = Join-Path $script:StateRoot "supervisor-runtime.json"
$script:WidgetRuntimePath = Join-Path $script:StateRoot "runtime.json"
$script:LogPath = Join-Path $script:LogRoot "supervisor.log"
$script:WidgetScriptPath = Join-Path $script:SupervisorRoot "widget.ps1"
$script:MutexName = if ($MutexNameOverride) {
    $MutexNameOverride
} else {
    "Local\CCSwitchUsageWidgetSupervisor"
}
$script:Mutex = $null
$script:MutexCreatedNew = $false
$script:Exiting = $false

function Initialize-SupervisorDirectories {
    foreach ($path in @($script:StateRoot, $script:LogRoot)) {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
        }
    }
}

function Write-SupervisorLog {
    param(
        [string]$Level,
        [string]$Message
    )

    try {
        Initialize-SupervisorDirectories
        if (
            (Test-Path -LiteralPath $script:LogPath) -and
            (Get-Item -LiteralPath $script:LogPath).Length -gt 2097152
        ) {
            $backup = "$script:LogPath.1"
            if (Test-Path -LiteralPath $backup) {
                Remove-Item -LiteralPath $backup -Force
            }
            Move-Item -LiteralPath $script:LogPath -Destination $backup
        }
        $line = "$((Get-Date).ToUniversalTime().ToString('o')) level=$Level $Message"
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch {
    }
}

function Read-WidgetRuntime {
    if (-not (Test-Path -LiteralPath $script:WidgetRuntimePath)) {
        return $null
    }
    try {
        return Get-Content -LiteralPath $script:WidgetRuntimePath -Raw -Encoding UTF8 |
            ConvertFrom-Json
    } catch {
        return $null
    }
}

function Get-WidgetProcesses {
    return @(
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -eq "powershell.exe" -and
                $_.CommandLine -and
                $_.CommandLine.IndexOf(
                    $script:WidgetScriptPath,
                    [StringComparison]::OrdinalIgnoreCase
                ) -ge 0 -and
                $_.CommandLine -match "-TaskHost"
            }
    )
}

function Get-WidgetTaskState {
    $task = Get-ScheduledTask -TaskName $script:WidgetTaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return "not-installed"
    }
    return $task.State.ToString()
}

function Start-ManagedWidget {
    Write-SupervisorLog -Level "info" -Message "starting_widget"
    try {
        Start-ScheduledTask -TaskName $script:WidgetTaskName
    } catch {
        Write-SupervisorLog `
            -Level "error" `
            -Message "start_widget_failed error=$($_.Exception.Message)"
    }
}

function Stop-ManagedWidget {
    Write-SupervisorLog -Level "info" -Message "stopping_widget"
    $task = Get-ScheduledTask -TaskName $script:WidgetTaskName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $script:WidgetTaskName -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
    foreach ($process in @(Get-WidgetProcesses)) {
        try {
            Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction Stop
        } catch {
            Write-SupervisorLog `
                -Level "warn" `
                -Message "stop_widget_process_failed pid=$($process.ProcessId) error=$($_.Exception.Message)"
        }
    }
}

function Collapse-DuplicateWidgets {
    Write-SupervisorLog -Level "warn" -Message "collapsing_duplicate_widgets"
    $processes = @(Get-WidgetProcesses)
    foreach ($process in @($processes | Select-Object -Skip 1)) {
        try {
            Stop-Process -Id ([int]$process.ProcessId) -Force -ErrorAction Stop
        } catch {
            Write-SupervisorLog `
                -Level "warn" `
                -Message "collapse_widget_failed pid=$($process.ProcessId) error=$($_.Exception.Message)"
        }
    }
}

function Write-SupervisorRuntime {
    param(
        [string]$State,
        [string]$ProcessName,
        [bool]$AutoFollow,
        [bool]$TargetRunning,
        [bool]$ManualHidden,
        [bool]$FullShutdown,
        [array]$TargetProcessIds,
        [array]$WidgetProcessIds,
        [string]$WidgetTaskState,
        [string]$Action
    )

    try {
        Initialize-SupervisorDirectories
        $payload = [ordered]@{
            app = "CCSwitchUsageWidgetSupervisor"
            state = $State
            pid = $PID
            taskHost = [bool]$TaskHost
            updatedAt = (Get-Date).ToUniversalTime().ToString("o")
            processName = $ProcessName
            autoFollow = $AutoFollow
            manualHidden = $ManualHidden
            fullShutdown = $FullShutdown
            targetRunning = $TargetRunning
            targetProcessIds = @($TargetProcessIds)
            widgetRunning = ($WidgetProcessIds.Count -gt 0)
            widgetProcessIds = @($WidgetProcessIds)
            widgetTaskState = $WidgetTaskState
            action = $Action
        }
        $temporaryPath = "$script:RuntimePath.tmp"
        $payload | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $temporaryPath -Encoding UTF8
        Move-Item -LiteralPath $temporaryPath -Destination $script:RuntimePath -Force
    } catch {
        Write-SupervisorLog `
            -Level "warn" `
            -Message "runtime_write_failed error=$($_.Exception.Message)"
    }
}

Initialize-SupervisorDirectories
$script:Mutex = New-Object System.Threading.Mutex(
    $false,
        $script:MutexName,
    [ref]$script:MutexCreatedNew
)
if (-not $script:MutexCreatedNew) {
    Write-SupervisorLog -Level "info" -Message "duplicate_supervisor_exit"
    $script:Mutex.Dispose()
    exit 0
}

$lastSummary = ""
$iteration = 0
try {
    Write-SupervisorLog -Level "info" -Message "supervisor_started pid=$PID task_host=$TaskHost"
    while (-not $script:Exiting) {
        $settings = Read-LifecycleSettings -Path $script:LifecycleSettingsPath
        $processName = if ($ProcessNameOverride) {
            Normalize-LifecycleProcessName -ProcessName $ProcessNameOverride
        } else {
            $settings.ProcessName
        }
        $targetProcesses = @(
            Get-Process -Name $processName -ErrorAction SilentlyContinue
        )
        $widgetProcesses = @(Get-WidgetProcesses)
        $widgetTaskState = Get-WidgetTaskState
        if ($SkipTaskControl) {
            $widgetProcesses = @()
            $widgetTaskState = "test-skipped"
        }
        $action = Get-LifecycleAction `
            -AutoFollow ([bool]$settings.AutoFollow) `
            -SupervisorRunning $true `
            -TargetRunning ($targetProcesses.Count -gt 0) `
            -WidgetProcessCount $widgetProcesses.Count `
            -WidgetTaskRunning ($widgetTaskState -eq "Running") `
            -ManualHidden ([bool]$settings.ManualHidden) `
            -FullShutdown ([bool]$settings.FullShutdown)

        switch ($action) {
            "start-widget" {
                if (-not $SkipTaskControl) {
                    Start-ManagedWidget
                }
            }
            "stop-widget" {
                if (-not $SkipTaskControl) {
                    Stop-ManagedWidget
                }
            }
            "collapse-widgets" {
                if (-not $SkipTaskControl) {
                    Collapse-DuplicateWidgets
                }
            }
        }

        $summary = (
            "auto=$($settings.AutoFollow) process=$processName " +
            "manual_hidden=$($settings.ManualHidden) shutdown=$($settings.FullShutdown) " +
            "target=$($targetProcesses.Count) widget=$($widgetProcesses.Count) " +
            "task=$widgetTaskState action=$action"
        )
        $runtimeState = if ($settings.FullShutdown) {
            "shutdown"
        } elseif (-not $settings.AutoFollow) {
            "disabled"
        } elseif ($settings.ManualHidden) {
            "manual-hidden"
        } elseif ($targetProcesses.Count -gt 0) {
            "following"
        } else {
            "waiting"
        }
        Write-SupervisorRuntime `
            -State $runtimeState `
            -ProcessName $processName `
            -AutoFollow ([bool]$settings.AutoFollow) `
            -ManualHidden ([bool]$settings.ManualHidden) `
            -FullShutdown ([bool]$settings.FullShutdown) `
            -TargetRunning ($targetProcesses.Count -gt 0) `
            -TargetProcessIds @($targetProcesses | ForEach-Object { [int]$_.Id }) `
            -WidgetProcessIds @($widgetProcesses | ForEach-Object { [int]$_.ProcessId }) `
            -WidgetTaskState $widgetTaskState `
            -Action $action

        if ($summary -ne $lastSummary) {
            Write-SupervisorLog -Level "info" -Message $summary
            $lastSummary = $summary
        }

        $iteration += 1
        if ($MaxIterations -gt 0 -and $iteration -ge $MaxIterations) {
            break
        }
        Start-Sleep -Milliseconds ([math]::Max(250, $PollMilliseconds))
    }
} catch {
    Write-SupervisorLog `
        -Level "error" `
        -Message "supervisor_fatal error=$($_.Exception.Message)"
    throw
} finally {
    $script:Exiting = $true
    Write-SupervisorLog -Level "info" -Message "supervisor_exit pid=$PID"
    $script:Mutex.Dispose()
}
