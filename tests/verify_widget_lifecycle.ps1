[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$supervisor = Join-Path $root "widget\widget-supervisor.ps1"
$hiddenLauncher = Join-Path $env:LOCALAPPDATA "CCSwitchUsageWidget\app\hidden-launcher.exe"
$verificationRoot = Join-Path $root "verification"
$resultPath = Join-Path $verificationRoot "widget-lifecycle-result.json"
$testRoot = Join-Path ([IO.Path]::GetTempPath()) (
    "ccs-widget-lifecycle-" + [guid]::NewGuid().ToString("N")
)
$probeName = "ccswprobe"
$probePath = Join-Path $testRoot "$probeName.exe"
$runtimePath = Join-Path $testRoot "supervisor-runtime.json"
$mutexName = "Local\CCSwitchUsageWidgetSupervisorTest-" + [guid]::NewGuid().ToString("N")
$fakeWidgetTaskName = "CCSwitchUsageWidgetTest"
$firstSupervisor = $null
$secondSupervisor = $null
$firstRuntime = $null
$probeProcess = $null
$checks = [ordered]@{
    targetDetected = $false
    supervisorDetached = $false
    noVisibleLauncherWindow = $false
    windowsGuiLauncher = $false
    noNewConsoleWindows = $false
    zeroVisibleConsoleWindows = $false
    schedulerActionsUseWinexe = $false
    secondInstanceRejected = $false
    targetCloseDetected = $false
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class LifecycleWindowProbe {
    public delegate bool EnumProc(IntPtr handle, IntPtr parameter);
    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumProc callback, IntPtr parameter);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr handle);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassName(IntPtr handle, StringBuilder text, int count);
}
'@

function Get-VisibleConsoleWindowCount {
    $counter = New-Object 'System.Collections.Generic.List[int]'
    [LifecycleWindowProbe]::EnumWindows(
        {
            param($handle, $parameter)
            if ([LifecycleWindowProbe]::IsWindowVisible($handle)) {
                $classBuffer = New-Object System.Text.StringBuilder 256
                [LifecycleWindowProbe]::GetClassName(
                    $handle,
                    $classBuffer,
                    $classBuffer.Capacity
                ) | Out-Null
                if (
                    $classBuffer.ToString() -match
                    "^(CASCADIA_HOSTING_WINDOW_CLASS|ConsoleWindowClass)$"
                ) {
                    $counter.Add(1)
                }
            }
            return $true
        },
        [IntPtr]::Zero
    ) | Out-Null
    return $counter.Count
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

function Wait-Until {
    param(
        [scriptblock]$Condition,
        [int]$TimeoutMilliseconds = 6000,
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

function Get-SupervisorArguments {
    return @(
        "supervisor-test",
        $probeName,
        $testRoot,
        $mutexName,
        "70",
        $fakeWidgetTaskName
    )
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    if (-not (Test-Path -LiteralPath $verificationRoot)) {
        New-Item -ItemType Directory -Path $verificationRoot -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $hiddenLauncher)) {
        throw "Hidden launcher was not built at $hiddenLauncher"
    }
    $launcherSubsystem = Get-PeSubsystem -Path $hiddenLauncher
    $checks.windowsGuiLauncher = $launcherSubsystem -eq 2
    Copy-Item -LiteralPath "$env:SystemRoot\System32\ping.exe" -Destination $probePath -Force

    $probeProcess = Start-Process `
        -FilePath $probePath `
        -ArgumentList "-n", "40", "127.0.0.1" `
        -WindowStyle Hidden `
        -PassThru
    Wait-Until `
        -Condition { -not $probeProcess.HasExited } `
        -TimeoutMilliseconds 2000 `
        -FailureMessage "Lifecycle probe process did not start." | Out-Null

    $arguments = Get-SupervisorArguments
    $baselineConsoleWindowCount = Get-VisibleConsoleWindowCount
    $maxConsoleWindowCount = $baselineConsoleWindowCount
    $firstSupervisor = Start-Process `
        -FilePath $hiddenLauncher `
        -ArgumentList $arguments `
        -PassThru
    $targetDeadline = [DateTime]::UtcNow.AddSeconds(6)
    $targetDetected = $false
    do {
        $sampleCount = Get-VisibleConsoleWindowCount
        $maxConsoleWindowCount = [math]::Max($maxConsoleWindowCount, $sampleCount)
        if (Test-Path -LiteralPath $runtimePath) {
            $runtime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
                ConvertFrom-Json
            if (
                $runtime.targetRunning -eq $true -and
                $runtime.state -eq "following" -and
                $runtime.action -eq "start-widget"
            ) {
                $targetDetected = $true
                break
            }
        }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $targetDeadline)
    if (-not $targetDetected) {
        throw "Supervisor did not detect the injected target process."
    }
    $checks.targetDetected = $true

    $firstRuntime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
        ConvertFrom-Json
    $supervisorProcess = Get-CimInstance Win32_Process `
        -Filter "ProcessId = $([int]$firstRuntime.pid)" `
        -ErrorAction SilentlyContinue
    $launcherProcess = Get-Process -Id $firstSupervisor.Id -ErrorAction SilentlyContinue
    $supervisorProcessInfo = Get-Process -Id $firstRuntime.pid -ErrorAction SilentlyContinue
    $checks.supervisorDetached = [bool](
        $supervisorProcess -and
        [int]$supervisorProcess.ParentProcessId -eq $firstSupervisor.Id
    )
    $checks.noVisibleLauncherWindow = [bool](
        $launcherProcess -and
        $launcherProcess.MainWindowHandle -eq [IntPtr]::Zero -and
        $supervisorProcessInfo -and
        $supervisorProcessInfo.MainWindowHandle -eq [IntPtr]::Zero
    )
    $activeConsoleWindowCount = Get-VisibleConsoleWindowCount
    $maxConsoleWindowCount = [math]::Max($maxConsoleWindowCount, $activeConsoleWindowCount)
    $checks.noNewConsoleWindows = $maxConsoleWindowCount -le $baselineConsoleWindowCount
    $checks.zeroVisibleConsoleWindows = $activeConsoleWindowCount -eq 0

    $taskSnapshots = @(
        foreach ($taskName in @(
            "CCSwitchUsageWidget",
            "CCSwitchUsageWidgetSupervisor",
            "CCSwitchUsageDashboard"
        )) {
            $scheduledTask = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
            [pscustomobject]@{
                taskName = $taskName
                execute = $scheduledTask.Actions.Execute
                arguments = $scheduledTask.Actions.Arguments
            }
        }
    )
    $checks.schedulerActionsUseWinexe = @(
        $taskSnapshots | Where-Object {
            $_.execute -notmatch "\\hidden-launcher\.exe$"
        }
    ).Count -eq 0

    $secondSupervisor = Start-Process `
        -FilePath $hiddenLauncher `
        -ArgumentList $arguments `
        -PassThru
    $secondDeadline = [DateTime]::UtcNow.AddSeconds(5)
    do {
        $sampleCount = Get-VisibleConsoleWindowCount
        $maxConsoleWindowCount = [math]::Max($maxConsoleWindowCount, $sampleCount)
        if ($secondSupervisor.WaitForExit(50)) {
            break
        }
    } while ([DateTime]::UtcNow -lt $secondDeadline)
    if (-not $secondSupervisor.HasExited) {
        throw "Second supervisor did not exit."
    }
    $checks.secondInstanceRejected = $secondSupervisor.ExitCode -eq 0

    Stop-Process -Id $probeProcess.Id -Force
    $targetCloseDeadline = [DateTime]::UtcNow.AddSeconds(6)
    $targetCloseDetected = $false
    do {
        $sampleCount = Get-VisibleConsoleWindowCount
        $maxConsoleWindowCount = [math]::Max($maxConsoleWindowCount, $sampleCount)
        $runtime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
            ConvertFrom-Json
        if ($runtime.targetRunning -eq $false -and $runtime.state -eq "waiting") {
            $targetCloseDetected = $true
            break
        }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $targetCloseDeadline)
    if (-not $targetCloseDetected) {
        throw "Supervisor did not observe the injected target close."
    }
    $checks.targetCloseDetected = $true
} finally {
    if ($firstRuntime) {
        Stop-Process `
            -Id ([int]$firstRuntime.pid) `
            -Force `
            -ErrorAction SilentlyContinue
    }
    if ($firstSupervisor -and -not $firstSupervisor.HasExited) {
        Stop-Process -Id $firstSupervisor.Id -Force -ErrorAction SilentlyContinue
    }
    if ($secondSupervisor -and -not $secondSupervisor.HasExited) {
        Stop-Process -Id $secondSupervisor.Id -Force -ErrorAction SilentlyContinue
    }
    if ($probeProcess -and -not $probeProcess.HasExited) {
        Stop-Process -Id $probeProcess.Id -Force -ErrorAction SilentlyContinue
    }
}

$passed = -not ($checks.Values -contains $false)
$payload = [ordered]@{
    passed = $passed
    timestamp = (Get-Date).ToUniversalTime().ToString("o")
    injectedProcessName = $probeName
    launcherSubsystem = $launcherSubsystem
    scheduledTasks = $taskSnapshots
    realCcSwitchTouched = $false
    isolatedStateRoot = $testRoot
    mutexName = $mutexName
    firstSupervisorPid = if ($firstSupervisor) { $firstSupervisor.Id } else { $null }
    childSupervisorPid = if ($firstRuntime) { $firstRuntime.pid } else { $null }
    baselineConsoleWindowCount = $baselineConsoleWindowCount
    activeConsoleWindowCount = $activeConsoleWindowCount
    maxConsoleWindowCount = $maxConsoleWindowCount
    secondSupervisorExitCode = if ($secondSupervisor) { $secondSupervisor.ExitCode } else { $null }
    checks = $checks
}
$payload | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $resultPath -Encoding UTF8
$payload | ConvertTo-Json -Depth 5

$resolvedTestRoot = [IO.Path]::GetFullPath($testRoot)
$resolvedTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
if (-not $resolvedTestRoot.StartsWith($resolvedTemp, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to remove unexpected test path: $resolvedTestRoot"
}
if (Test-Path -LiteralPath $resolvedTestRoot) {
    Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force
}
if (-not $passed) {
    exit 1
}
