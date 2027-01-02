[CmdletBinding()]
param(
    [ValidateSet("install", "start", "status", "stop", "uninstall", "validate", "run")]
    [string]$Action = "status",

    [int]$Port = 8787,

    [string]$BindHost = "0.0.0.0",

    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$TaskName = "CCSwitchUsageDashboard"
$ScriptRoot = $PSScriptRoot
$ServerScript = Join-Path $ScriptRoot "server.py"
$StateRoot = Join-Path $env:LOCALAPPDATA "CCSwitchDashboard"
$LogRoot = Join-Path $StateRoot "logs"
$RuntimePath = Join-Path $StateRoot "runtime.json"
$LauncherLogPath = Join-Path $LogRoot "launcher.log"
$ServerOutPath = Join-Path $LogRoot "server.out.log"
$ServerErrPath = Join-Path $LogRoot "server.err.log"
$LauncherSourcePath = Join-Path $ScriptRoot "widget\hidden-launcher.cs"
$LauncherRoot = Join-Path $StateRoot "bin"
$HiddenLauncherPath = Join-Path $LauncherRoot "hidden-launcher.exe"

function Initialize-StateDirectories {
    if (-not (Test-Path -LiteralPath $StateRoot)) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $LogRoot)) {
        New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null
    }
}

function Write-LauncherEvent {
    param([string]$Message)

    Initialize-StateDirectories
    $timestamp = (Get-Date).ToUniversalTime().ToString("o")
    Add-Content -LiteralPath $LauncherLogPath -Value "$timestamp $Message" -Encoding UTF8
}

function Rotate-LogFile {
    param(
        [string]$Path,
        [long]$MaximumBytes = 5242880
    )

    if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt $MaximumBytes) {
        $backupPath = "$Path.1"
        if (Test-Path -LiteralPath $backupPath) {
            Remove-Item -LiteralPath $backupPath -Force
        }
        Move-Item -LiteralPath $Path -Destination $backupPath
    }
}

function Write-RuntimeState {
    param(
        [string]$State,
        [string]$StartedAt,
        [Nullable[int]]$ServerProcessId,
        [Nullable[int]]$ExitCode,
        [string]$Message
    )

    Initialize-StateDirectories
    $payload = [ordered]@{
        taskName = $TaskName
        state = $State
        runnerPid = $PID
        serverPid = $ServerProcessId
        startedAt = $StartedAt
        updatedAt = (Get-Date).ToUniversalTime().ToString("o")
        port = $Port
        bindHost = $BindHost
        exitCode = $ExitCode
        message = $Message
    }
    $payload | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $RuntimePath -Encoding UTF8
}

function Read-RuntimeState {
    if (-not (Test-Path -LiteralPath $RuntimePath)) {
        return $null
    }
    try {
        return Get-Content -LiteralPath $RuntimePath -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Get-DashboardHealth {
    try {
        $response = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/health" -TimeoutSec 2
        if (
            $response.status -eq "ok" -and
            $response.database -eq "available" -and
            $response.timezone -eq "Asia/Shanghai"
        ) {
            return $response
        }
    } catch {
        return $null
    }
    return $null
}

function Get-TaskSnapshot {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return $null
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    return [ordered]@{
        installed = $true
        state = $task.State.ToString()
        lastRunTime = if ($info) { $info.LastRunTime } else { $null }
        lastTaskResult = if ($info) { $info.LastTaskResult } else { $null }
        nextRunTime = if ($info) { $info.NextRunTime } else { $null }
    }
}

function Get-ListenerProcess {
    $connection = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $connection) {
        return $null
    }
    return Get-CimInstance Win32_Process -Filter "ProcessId = $($connection.OwningProcess)" -ErrorAction SilentlyContinue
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
        $lineage += [ordered]@{
            processId = [int]$process.ProcessId
            parentProcessId = [int]$process.ParentProcessId
            name = $process.Name
            commandLine = $process.CommandLine
        }
        $currentId = [int]$process.ParentProcessId
    }
    return $lineage
}

function Resolve-PythonExecutable {
    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($python -and (Test-Path -LiteralPath $python.Source)) {
        return $python.Source
    }

    $launcher = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($launcher) {
        $resolved = & $launcher.Source -3 -c "import sys; print(sys.executable)" 2>$null
        if ($LASTEXITCODE -eq 0 -and $resolved -and (Test-Path -LiteralPath $resolved)) {
            return $resolved
        }
    }
    throw "Python 3 was not found. Install Python 3.9 or newer and ensure python.exe is on PATH."
}

function Get-LanUrls {
    $urls = @()
    $addresses = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -eq "Preferred" }
    foreach ($entry in $addresses) {
        try {
            $address = [System.Net.IPAddress]::Parse($entry.IPAddress)
            $bytes = $address.GetAddressBytes()
            $isPrivate = $false
            if ($bytes[0] -eq 10) {
                $isPrivate = $true
            } elseif ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) {
                $isPrivate = $true
            } elseif ($bytes[0] -eq 192 -and $bytes[1] -eq 168) {
                $isPrivate = $true
            }
            if ($isPrivate) {
                $urls += "http://$($entry.IPAddress):$Port"
            }
        } catch {
            continue
        }
    }
    return @($urls | Select-Object -Unique)
}

function Get-LogTail {
    param([string]$Path, [int]$Tail = 8)
    if (-not (Test-Path -LiteralPath $Path)) {
        return @()
    }
    return @(Get-Content -LiteralPath $Path -Tail $Tail)
}

function Get-DashboardStatus {
    $task = Get-TaskSnapshot
    $health = Get-DashboardHealth
    $listener = Get-ListenerProcess
    $runtime = Read-RuntimeState
    $schedulerService = Get-CimInstance Win32_Service -Filter "Name='Schedule'" -ErrorAction SilentlyContinue
    $schedulerServicePid = $null
    if ($schedulerService) {
        $schedulerServicePid = [int]$schedulerService.ProcessId
    }
    $lineage = @()
    $managedByTask = $false
    $taskSchedulerAncestor = $false

    if ($listener) {
        $lineage = @(Get-ProcessLineage -ProcessId ([int]$listener.ProcessId))
        if ($runtime -and $runtime.state -eq "running") {
            if ([int]$runtime.serverPid -eq [int]$listener.ProcessId) {
                if ($lineage.Count -gt 1) {
                    $managedByTask = [int]$lineage[1].processId -eq [int]$runtime.runnerPid
                }
            }
        }
        $taskSchedulerAncestor = @(
            $lineage | Where-Object {
                ($schedulerServicePid -and $_.processId -eq $schedulerServicePid) -or
                $_.name -match "^taskhostw\.exe$" -or
                ($_.name -match "^svchost\.exe$" -and $_.commandLine -match "Schedule")
            }
        ).Count -gt 0
    }

    $launcherTail = @(Get-LogTail -Path $LauncherLogPath)
    $launcherEvents = @(Get-LogTail -Path $LauncherLogPath -Tail 50)
    $lastRunnerStartIndex = -1
    $lastStopRequestIndex = -1
    for ($index = 0; $index -lt $launcherEvents.Count; $index++) {
        if ($launcherEvents[$index] -match "runner_started") {
            $lastRunnerStartIndex = $index
        }
        if ($launcherEvents[$index] -match "stop_requested") {
            $lastStopRequestIndex = $index
        }
    }
    $stopRequested = $lastStopRequestIndex -gt $lastRunnerStartIndex

    $status = "stopped"
    if (-not $task) {
        $status = "not-installed"
    }
    if ($health -and $managedByTask) {
        $status = "running-task-managed"
    } elseif ($health) {
        $status = "running-unmanaged"
    } elseif ($task -and $task.state -eq "Running") {
        $status = "task-running-unhealthy"
    } elseif ($runtime -and $runtime.state -eq "exited") {
        $status = "server-exited-$($runtime.exitCode)"
    } elseif ($runtime -and $runtime.state -eq "running") {
        if ($stopRequested) {
            $status = "stopped-by-management"
        } else {
            $status = "terminated-externally-or-task-stopped"
        }
    }

    return [ordered]@{
        status = $status
        taskName = $TaskName
        task = $task
        health = $health
        listener = if ($listener) {
            [ordered]@{
                processId = [int]$listener.ProcessId
                parentProcessId = [int]$listener.ParentProcessId
                name = $listener.Name
                commandLine = $listener.CommandLine
            }
        } else {
            $null
        }
        processLineage = $lineage
        managedByTaskScheduler = $managedByTask
        taskSchedulerAncestor = $taskSchedulerAncestor
        taskSchedulerServicePid = $schedulerServicePid
        runtime = $runtime
        hiddenLauncher = $HiddenLauncherPath
        desktopUrl = "http://127.0.0.1:$Port"
        lanUrls = @(Get-LanUrls)
        logs = [ordered]@{
            launcher = $LauncherLogPath
            stdout = $ServerOutPath
            stderr = $ServerErrPath
            runtime = $RuntimePath
        }
        launcherLogTail = $launcherTail
        stderrTail = @(Get-LogTail -Path $ServerErrPath)
    }
}

function Write-Status {
    param($Status)

    if ($Json) {
        $taskPayload = $null
        if ($Status.task) {
            $taskPayload = [ordered]@{
                installed = [bool]$Status.task.installed
                state = [string]$Status.task.state
                lastRunTime = if ($Status.task.lastRunTime) { $Status.task.lastRunTime.ToString("o") } else { $null }
                lastTaskResult = $Status.task.lastTaskResult
                nextRunTime = if ($Status.task.nextRunTime) { $Status.task.nextRunTime.ToString("o") } else { $null }
            }
        }
        $healthPayload = $null
        if ($Status.health) {
            $healthPayload = [ordered]@{
                status = [string]$Status.health.status
                database = [string]$Status.health.database
                read_only = [bool]$Status.health.read_only
                timezone = [string]$Status.health.timezone
                server_time = [string]$Status.health.server_time
                database_modified_at = [string]$Status.health.database_modified_at
                version = [string]$Status.health.version
            }
        }
        $listenerPayload = $null
        if ($Status.listener) {
            $listenerPayload = [ordered]@{
                processId = [int]$Status.listener.processId
                parentProcessId = [int]$Status.listener.parentProcessId
                name = [string]$Status.listener.name
                commandLine = [string]$Status.listener.commandLine
            }
        }
        $lineagePayload = @(
            foreach ($entry in $Status.processLineage) {
                [ordered]@{
                    processId = [int]$entry.processId
                    parentProcessId = [int]$entry.parentProcessId
                    name = [string]$entry.name
                    commandLine = [string]$entry.commandLine
                }
            }
        )
        $runtimePayload = $null
        if ($Status.runtime) {
            $runtimePayload = [ordered]@{
                taskName = [string]$Status.runtime.taskName
                state = [string]$Status.runtime.state
                runnerPid = if ($null -ne $Status.runtime.runnerPid) { [int]$Status.runtime.runnerPid } else { $null }
                serverPid = if ($null -ne $Status.runtime.serverPid) { [int]$Status.runtime.serverPid } else { $null }
                startedAt = [string]$Status.runtime.startedAt
                updatedAt = [string]$Status.runtime.updatedAt
                port = if ($null -ne $Status.runtime.port) { [int]$Status.runtime.port } else { $null }
                bindHost = [string]$Status.runtime.bindHost
                exitCode = if ($null -ne $Status.runtime.exitCode) { [int]$Status.runtime.exitCode } else { $null }
                message = [string]$Status.runtime.message
            }
        }
        $payload = [ordered]@{
            status = [string]$Status.status
            taskName = [string]$Status.taskName
            task = $taskPayload
            health = $healthPayload
            listener = $listenerPayload
            processLineage = $lineagePayload
            managedByTaskScheduler = [bool]$Status.managedByTaskScheduler
            taskSchedulerAncestor = [bool]$Status.taskSchedulerAncestor
            taskSchedulerServicePid = if ($null -ne $Status.taskSchedulerServicePid) { [int]$Status.taskSchedulerServicePid } else { $null }
            runtime = $runtimePayload
            hiddenLauncher = [string]$Status.hiddenLauncher
            desktopUrl = [string]$Status.desktopUrl
            lanUrls = @($Status.lanUrls | ForEach-Object { [string]$_ })
            logs = [ordered]@{
                launcher = [string]$Status.logs.launcher
                stdout = [string]$Status.logs.stdout
                stderr = [string]$Status.logs.stderr
                runtime = [string]$Status.logs.runtime
            }
            launcherLogTail = @($Status.launcherLogTail | ForEach-Object { [string]$_ })
            stderrTail = @($Status.stderrTail | ForEach-Object { [string]$_ })
        }
        $payload | ConvertTo-Json -Depth 6
        return
    }

    Write-Host "CC Switch dashboard task"
    Write-Host "Status: $($Status.status)"
    Write-Host "Task: $($Status.taskName)"
    if ($Status.task) {
        Write-Host "Task state: $($Status.task.state)"
        Write-Host "Last task result: $($Status.task.lastTaskResult)"
    } else {
        Write-Host "Task state: not installed"
    }
    if ($Status.health) {
        Write-Host "Health: ok (read_only=$($Status.health.read_only))"
    } else {
        Write-Host "Health: unavailable"
    }
    if ($Status.listener) {
        Write-Host "Listener: PID $($Status.listener.processId) $($Status.listener.name)"
        Write-Host "Managed by Task Scheduler: $($Status.managedByTaskScheduler)"
        Write-Host "Task Scheduler ancestor present: $($Status.taskSchedulerAncestor)"
        Write-Host "Task Scheduler service PID: $($Status.taskSchedulerServicePid)"
        Write-Host "Process lineage:"
        foreach ($entry in $Status.processLineage) {
            Write-Host ("  {0} (PID {1}, parent {2}) {3}" -f $entry.name, $entry.processId, $entry.parentProcessId, $entry.commandLine)
        }
    } else {
        Write-Host "Listener: none"
    }
    Write-Host "Desktop URL: $($Status.desktopUrl)"
    Write-Host "Hidden launcher: $($Status.hiddenLauncher)"
    foreach ($url in $Status.lanUrls) {
        Write-Host "LAN URL: $url"
    }
    Write-Host "Logs:"
    Write-Host "  launcher: $($Status.logs.launcher)"
    Write-Host "  stdout:   $($Status.logs.stdout)"
    Write-Host "  stderr:   $($Status.logs.stderr)"
    Write-Host "  runtime:  $($Status.logs.runtime)"
    if ($Status.launcherLogTail.Count -gt 0) {
        Write-Host "Recent launcher events:"
        $Status.launcherLogTail | ForEach-Object { Write-Host "  $_" }
    }
    if ($Status.stderrTail.Count -gt 0) {
        Write-Host "Recent server stderr:"
        $Status.stderrTail | ForEach-Object { Write-Host "  $_" }
    }
}

function Compile-DashboardHiddenLauncher {
    Initialize-StateDirectories
    if (-not (Test-Path -LiteralPath $LauncherRoot)) {
        New-Item -ItemType Directory -Path $LauncherRoot -Force | Out-Null
    }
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
        (Test-Path -LiteralPath $HiddenLauncherPath) -and
        (Get-Item -LiteralPath $HiddenLauncherPath).LastWriteTimeUtc -ge
            (Get-Item -LiteralPath $LauncherSourcePath).LastWriteTimeUtc
    ) {
        return $HiddenLauncherPath
    }
    $temporaryOutput = "$HiddenLauncherPath.tmp.exe"
    $arguments = @(
        "/nologo",
        "/target:winexe",
        "/optimize+",
        "/out:$temporaryOutput",
        $LauncherSourcePath
    )
    $output = & $compiler @arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Dashboard hidden launcher compilation failed: $($output -join ' ')"
    }
    Move-Item -LiteralPath $temporaryOutput -Destination $HiddenLauncherPath -Force
    return $HiddenLauncherPath
}

function Install-DashboardTask {
    Initialize-StateDirectories
    $pythonPath = Resolve-PythonExecutable
    $launcherPath = Compile-DashboardHiddenLauncher
    $argument = 'dashboard-run "{0}" {1} "{2}"' -f `
        $PSCommandPath, $Port, $BindHost
    $taskAction = New-ScheduledTaskAction -Execute $launcherPath -Argument $argument
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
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
        -Description "On-demand user dashboard for local CC Switch usage. No logon trigger." `
        -Force | Out-Null

    Write-LauncherEvent `
        "task_installed user=$identity python=$pythonPath port=$Port launcher=$launcherPath"
    $task = Get-ScheduledTask -TaskName $TaskName
    Write-Host "Installed on-demand task: $TaskName"
    Write-Host "User: $identity"
    Write-Host "State: $($task.State)"
    Write-Host "No logon trigger was created."
}

function Start-DashboardTask {
    $health = Get-DashboardHealth
    if ($health) {
        $status = Get-DashboardStatus
        Write-Status -Status $status
        if ($status.status -eq "running-unmanaged") {
            Write-Warning "The dashboard is already running, but it is not managed by the durable task. It was not duplicated."
        }
        return 0
    }

    $listener = Get-ListenerProcess
    if ($listener) {
        throw "Port $Port is occupied by PID $($listener.ProcessId) ($($listener.Name)), but /api/health is not the dashboard. Refusing to start."
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Task $TaskName is not installed. Run: dashboard-task.bat install"
    }

    if ($task.State -ne "Running") {
        Write-LauncherEvent "start_requested user=$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) port=$Port"
        Start-ScheduledTask -TaskName $TaskName
    }

    $healthy = $false
    for ($attempt = 0; $attempt -lt 60; $attempt++) {
        Start-Sleep -Milliseconds 500
        if (Get-DashboardHealth) {
            $healthy = $true
            break
        }
        $currentTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if (-not $currentTask -or $currentTask.State -ne "Running") {
            break
        }
    }

    if (-not $healthy) {
        $stderrTail = Get-LogTail -Path $ServerErrPath -Tail 20
        if ($stderrTail.Count -gt 0) {
            Write-Host "Recent server errors:"
            $stderrTail | ForEach-Object { Write-Host "  $_" }
        }
        throw "The scheduled dashboard did not become healthy on port $Port."
    }

    $status = Get-DashboardStatus
    Write-Status -Status $status
    return 0
}

function Stop-DashboardTask {
    $status = Get-DashboardStatus
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task -and -not $status.health) {
        Write-Host "Dashboard task is not installed and no dashboard is listening on port $Port."
        return 0
    }
    if ($status.status -eq "running-unmanaged") {
        $runtimeMatchesListener = (
            $status.runtime -and
            $status.runtime.state -eq "running" -and
            $status.listener -and
            [int]$status.runtime.serverPid -eq [int]$status.listener.processId
        )
        if (-not $runtimeMatchesListener) {
            throw "The listener on port $Port is a foreground or unmanaged dashboard. Stop it from its own terminal instead."
        }
        Write-Warning "Stopping an orphaned server recorded by the durable task runtime."
    }

    $serverPid = $null
    if ($status.runtime -and $status.runtime.serverPid) {
        $serverPid = [int]$status.runtime.serverPid
    }
    Write-LauncherEvent "stop_requested user=$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) port=$Port"
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $TaskName
    }

    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-DashboardHealth)) {
            Write-LauncherEvent "stop_completed port=$Port"
            Write-Host "Dashboard stopped."
            return 0
        }
    }

    if ($serverPid) {
        $listener = Get-ListenerProcess
        if ($listener -and [int]$listener.ProcessId -eq $serverPid) {
            Write-LauncherEvent "stop_cleanup_terminate serverPid=$serverPid"
            Stop-Process -Id $serverPid -Force
            Start-Sleep -Milliseconds 500
        }
    }

    if (Get-DashboardHealth) {
        throw "The dashboard is still responding after stopping task-managed processes."
    }
    Write-LauncherEvent "stop_completed port=$Port"
    Write-Host "Dashboard stopped."
    return 0
}

function Uninstall-DashboardTask {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        try {
            Stop-DashboardTask | Out-Null
        } catch {
            if ($task.State -eq "Running") {
                Stop-ScheduledTask -TaskName $TaskName
            }
        }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
    if (Test-Path -LiteralPath $RuntimePath) {
        Remove-Item -LiteralPath $RuntimePath -Force
    }
    Write-LauncherEvent "task_uninstalled user=$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)"
    Write-Host "Uninstalled task: $TaskName"
    Write-Host "Logs were kept at: $LogRoot"
    return 0
}

function Invoke-DashboardRunner {
    Initialize-StateDirectories
    Rotate-LogFile -Path $ServerOutPath
    Rotate-LogFile -Path $ServerErrPath
    Rotate-LogFile -Path $LauncherLogPath

    $startedAt = (Get-Date).ToUniversalTime().ToString("o")
    $serverProcess = $null
    try {
        if (-not (Test-Path -LiteralPath $ServerScript)) {
            throw "server.py was not found at $ServerScript"
        }
        $pythonPath = Resolve-PythonExecutable
        Write-RuntimeState -State "launching" -StartedAt $startedAt -ServerProcessId $null -ExitCode $null -Message "Starting server"
        Write-LauncherEvent "runner_started runnerPid=$PID python=$pythonPath server=$ServerScript"
        $arguments = @("-u", "server.py", "--host", $BindHost, "--port", "$Port")
        $serverProcess = Start-Process `
            -FilePath $pythonPath `
            -ArgumentList $arguments `
            -WorkingDirectory $ScriptRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $ServerOutPath `
            -RedirectStandardError $ServerErrPath `
            -PassThru
        Write-RuntimeState -State "running" -StartedAt $startedAt -ServerProcessId ([int]$serverProcess.Id) -ExitCode $null -Message "Server process is running"
        Write-LauncherEvent "server_process_started runnerPid=$PID serverPid=$($serverProcess.Id) port=$Port"
        $serverProcess.WaitForExit()
        $exitCode = [int]$serverProcess.ExitCode
        Write-RuntimeState -State "exited" -StartedAt $startedAt -ServerProcessId ([int]$serverProcess.Id) -ExitCode $exitCode -Message "Server process exited"
        Write-LauncherEvent "server_process_exited serverPid=$($serverProcess.Id) exitCode=$exitCode"
        exit $exitCode
    } catch {
        $message = $_.Exception.Message
        Write-LauncherEvent "runner_failure error=$message"
        Write-RuntimeState -State "error" -StartedAt $startedAt -ServerProcessId $null -ExitCode 1 -Message $message
        throw
    }
}

function Invoke-Validation {
    $pythonPath = Resolve-PythonExecutable
    $launcherPath = $HiddenLauncherPath
    $result = [ordered]@{
        valid = $true
        taskName = $TaskName
        scriptRoot = $ScriptRoot
        serverScript = $ServerScript
        pythonExecutable = $pythonPath
        port = $Port
        bindHost = $BindHost
        hiddenLauncher = $launcherPath
        hiddenLauncherSource = $LauncherSourcePath
        hiddenLauncherSourceExists = (Test-Path -LiteralPath $LauncherSourcePath)
        hiddenLauncherExists = (Test-Path -LiteralPath $launcherPath)
        noWindowTaskAction = $true
        automaticTrigger = $false
        launchType = "on-demand-current-user-interactive"
        scheduledTaskCmdlets = [bool](
            (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue) -and
            (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue) -and
            (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue)
        )
    }
    if ($Json) {
        $result | ConvertTo-Json -Depth 4
    } else {
        $result | Format-List
    }
}

try {
    switch ($Action) {
        "install" { Install-DashboardTask }
        "start" { Start-DashboardTask | Out-Null }
        "status" {
            $status = Get-DashboardStatus
            Write-Status -Status $status
            if ($status.status -ne "running-task-managed") {
                exit 1
            }
            exit 0
        }
        "stop" { Stop-DashboardTask | Out-Null }
        "uninstall" { Uninstall-DashboardTask | Out-Null }
        "validate" { Invoke-Validation }
        "run" { Invoke-DashboardRunner }
    }
} catch {
    Write-Error $_
    exit 1
}
