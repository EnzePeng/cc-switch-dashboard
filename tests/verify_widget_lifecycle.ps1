[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$supervisor = Join-Path $root "widget\widget-supervisor.ps1"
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
$probeProcess = $null
$checks = [ordered]@{
    targetDetected = $false
    supervisorDetached = $false
    secondInstanceRejected = $false
    targetCloseDetected = $false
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
        "-NoProfile",
        "-NonInteractive",
        "-WindowStyle",
        "Hidden",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        $supervisor,
        "-TaskHost",
        "-ProcessNameOverride",
        $probeName,
        "-PollMilliseconds",
        "200",
        "-MaxIterations",
        "70",
        "-StateRootOverride",
        $testRoot,
        "-MutexNameOverride",
        $mutexName,
        "-WidgetTaskNameOverride",
        $fakeWidgetTaskName,
        "-SkipTaskControl"
    )
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    if (-not (Test-Path -LiteralPath $verificationRoot)) {
        New-Item -ItemType Directory -Path $verificationRoot -Force | Out-Null
    }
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
    $firstSupervisor = Start-Process `
        -FilePath "powershell.exe" `
        -ArgumentList $arguments `
        -WindowStyle Hidden `
        -PassThru
    Wait-Until `
        -Condition {
            if (-not (Test-Path -LiteralPath $runtimePath)) {
                return $false
            }
            $runtime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
                ConvertFrom-Json
            return (
                $runtime.targetRunning -eq $true -and
                $runtime.state -eq "following" -and
                $runtime.action -eq "start-widget"
            )
        } `
        -TimeoutMilliseconds 6000 `
        -FailureMessage "Supervisor did not detect the injected target process." | Out-Null
    $checks.targetDetected = $true

    $firstRuntime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
        ConvertFrom-Json
    $checks.supervisorDetached = $firstRuntime.pid -eq $firstSupervisor.Id

    $secondSupervisor = Start-Process `
        -FilePath "powershell.exe" `
        -ArgumentList $arguments `
        -WindowStyle Hidden `
        -PassThru
    if (-not $secondSupervisor.WaitForExit(5000)) {
        throw "Second supervisor did not exit."
    }
    $checks.secondInstanceRejected = $secondSupervisor.ExitCode -eq 0

    Stop-Process -Id $probeProcess.Id -Force
    Wait-Until `
        -Condition {
            $runtime = Get-Content -LiteralPath $runtimePath -Raw -Encoding UTF8 |
                ConvertFrom-Json
            return (
                $runtime.targetRunning -eq $false -and
                $runtime.state -eq "waiting"
            )
        } `
        -TimeoutMilliseconds 6000 `
        -FailureMessage "Supervisor did not observe the injected target close." | Out-Null
    $checks.targetCloseDetected = $true
} finally {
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
    realCcSwitchTouched = $false
    isolatedStateRoot = $testRoot
    mutexName = $mutexName
    firstSupervisorPid = if ($firstSupervisor) { $firstSupervisor.Id } else { $null }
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
