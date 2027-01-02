Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "widget\widget-common.ps1")

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$script:Passed = New-Object System.Collections.Generic.List[string]
$script:Failed = New-Object System.Collections.Generic.List[string]
$script:CurrentTest = ""

function Start-MascotTest {
    param([string]$Name)

    $script:CurrentTest = $Name
}

function Complete-MascotTest {
    if ($script:CurrentTest -and -not ($script:Failed | Where-Object { $_ -like "$script:CurrentTest`: *" })) {
        $script:Passed.Add($script:CurrentTest)
    }
    $script:CurrentTest = ""
}

function Assert-MascotEqual {
    param(
        $Actual,
        $Expected,
        [string]$Message
    )

    if ($Actual -ne $Expected) {
        $script:Failed.Add("$script:CurrentTest`: $Message (expected '$Expected', got '$Actual')")
    }
}

function Assert-MascotTrue {
    param(
        $Condition,
        [string]$Message
    )

    if (-not $Condition) {
        $script:Failed.Add("$script:CurrentTest`: $Message")
    }
}

function Assert-MascotAbove {
    param(
        [double]$Actual,
        [double]$Floor,
        [string]$Message
    )

    if (-not ($Actual -gt $Floor)) {
        $script:Failed.Add("$script:CurrentTest`: $Message (expected more than $Floor, got $Actual)")
    }
}

$widgetSource = Join-Path $root "widget\widget.ps1"
$raw = Get-Content -LiteralPath $widgetSource -Raw -Encoding UTF8

$definitionsMatch = [regex]::Match($raw, '(?ms)^\$script:MascotDefinitions = \[ordered\]@\{.*?^\}')
if (-not $definitionsMatch.Success) {
    throw "Could not find the mascot definition block in widget.ps1"
}
$xamlMatch = [regex]::Match($raw, '(?s)\$xaml = @"(.*?)"@')
if (-not $xamlMatch.Success) {
    throw "Could not find the widget XAML block in widget.ps1"
}
$stateMatch = [regex]::Match($raw, '(?ms)^function Set-WidgetMascotState \{.*?^\}')
if (-not $stateMatch.Success) {
    throw "Could not find Set-WidgetMascotState in widget.ps1"
}

$script:MascotDefinitions = $null
$script:Window = $null
$script:Settings = $null
$script:WidgetBrushConverter = $null
$script:LastActiveFamilies = @()

Invoke-Expression $definitionsMatch.Value
$script:Window = [System.Windows.Markup.XamlReader]::Parse($xamlMatch.Groups[1].Value)
$script:WidgetBrushConverter = New-Object System.Windows.Media.BrushConverter
Invoke-Expression $stateMatch.Value

function Get-MascotScene {
    $scene = [ordered]@{}
    foreach ($name in $script:MascotDefinitions.Keys) {
        $element = $script:Window.FindName($name)
        $definition = $script:MascotDefinitions[$name]
        $glow = $script:Window.FindName([string]$definition.Glow)
        $select = $script:Window.FindName([string]$definition.Select)
        $scene[$definition.Family] = [ordered]@{
            opacity = [double]$element.Opacity
            thickness = [double]$element.BorderThickness.Left
            ring = ([System.Windows.Media.SolidColorBrush]($element.BorderBrush)).Color.ToString()
            plate = ([System.Windows.Media.SolidColorBrush]($element.Background)).Color.ToString()
            glow = [double]$glow.Opacity
            select = [double]$select.Opacity
            tooltip = [string]$element.ToolTip
        }
    }
    return $scene
}

function Get-PlateSaturation {
    param([string]$Hex)

    $red = [Convert]::ToInt32($Hex.Substring(3, 2), 16) / 255.0
    $green = [Convert]::ToInt32($Hex.Substring(5, 2), 16) / 255.0
    $blue = [Convert]::ToInt32($Hex.Substring(7, 2), 16) / 255.0
    $maximum = [math]::Max($red, [math]::Max($green, $blue))
    $minimum = [math]::Min($red, [math]::Min($green, $blue))
    if ($maximum -le 0.0) {
        return 0.0
    }
    return (($maximum - $minimum) / $maximum)
}

function Get-MascotContrastScore {
    param($State)

    # A rough "how loud does this avatar look" score: opacity, ring weight,
    # selection ring, halo, and plate saturation.
    return (
        ([double]$State.opacity * 40) +
        ([double]$State.thickness * 8) +
        ([double]$State.select * 12) +
        ([double]$State.glow * 10) +
        ((Get-PlateSaturation -Hex ([string]$State.plate)) * 30)
    )
}

$script:Settings = [pscustomobject]@{ ModelFilter = "" }

try {
    Start-MascotTest "marks recently active families with a clear 2px family ring"
    Set-WidgetMascotState -Families @("ds", "gpt")
    $scene = Get-MascotScene
    Assert-MascotEqual $scene.ds.opacity 1.0 "recent DeepSeek opacity"
    Assert-MascotEqual $scene.ds.ring "#FF1B39C8" "recent DeepSeek ring"
    Assert-MascotEqual $scene.ds.thickness 2.0 "recent DeepSeek ring width"
    Assert-MascotEqual $scene.ds.plate "#FFDCE8FF" "recent DeepSeek plate stays idle"
    Assert-MascotEqual $scene.ds.glow 0.0 "recent DeepSeek has no halo"
    Assert-MascotEqual $scene.ds.select 0.0 "recent DeepSeek has no selection ring"
    Assert-MascotEqual $scene.gpt.ring "#FF5B2BD6" "recent GPT ring"
    Assert-MascotEqual $scene.gpt.thickness 2.0 "recent GPT ring width"
    Assert-MascotEqual $scene.gpt.plate "#FFE4D9FF" "recent GPT plate stays idle"
    Assert-MascotEqual $scene.gpt.glow 0.0 "recent GPT has no halo"
    Assert-MascotEqual $scene.gpt.select 0.0 "recent GPT has no selection ring"
    $gptBody = $script:Window.FindName("MascotGptBody")
    Assert-MascotEqual ([System.Windows.Media.SolidColorBrush]($gptBody.Stroke)).Color.ToString() "#FF5B2BD6" "recent GPT artwork outline"
    Assert-MascotEqual ([double]$gptBody.StrokeThickness) 2.0 "recent GPT artwork outline width"
    Assert-MascotEqual $scene.claude.opacity 0.32 "stale Claude opacity"
    Assert-MascotEqual $scene.claude.ring "#FFFFFFFF" "stale Claude ring"
    Assert-MascotEqual $scene.claude.thickness 1.5 "stale Claude ring width"
    Assert-MascotEqual $scene.claude.plate "#FFFFE8D9" "stale Claude plate"
    Assert-MascotEqual $scene.claude.glow 0.0 "stale Claude has no halo"
    Assert-MascotEqual $scene.grok.opacity 0.32 "stale Grok opacity"
    Assert-MascotEqual $scene.gemini.opacity 0.32 "stale Gemini opacity"
    Assert-MascotTrue ($scene.gpt.tooltip.StartsWith("GPT")) "GPT tooltip keeps the family name"
    Assert-MascotTrue ($scene.gpt.tooltip -ne $scene.claude.tooltip) "tier tooltips differ per state"
    Complete-MascotTest

    Start-MascotTest "gives filter selection the strongest treatment"
    $script:Settings.ModelFilter = "ds,claude"
    Set-WidgetMascotState -Families @("ds", "gpt")
    $scene = Get-MascotScene
    Assert-MascotEqual $scene.ds.opacity 1.0 "selected DeepSeek opacity"
    Assert-MascotEqual $scene.ds.ring "#FF2A4BE6" "selected DeepSeek focus ring"
    Assert-MascotEqual $scene.ds.thickness 2.5 "selected DeepSeek ring width"
    Assert-MascotEqual $scene.ds.plate "#FF2A4BE6" "selected DeepSeek saturated plate"
    Assert-MascotEqual $scene.ds.glow 1.0 "selected DeepSeek halo"
    Assert-MascotEqual $scene.ds.select 1.0 "selected DeepSeek selection ring"
    $dsSelect = $script:Window.FindName("MascotDsSelect")
    Assert-MascotEqual ([System.Windows.Media.SolidColorBrush]($dsSelect.Stroke)).Color.ToString() "#FFFFFFFF" "selection ring colour"
    Assert-MascotEqual ([double]$dsSelect.StrokeThickness) 1.2 "selection ring width"
    Assert-MascotEqual $scene.claude.opacity 1.0 "selected Claude opacity"
    Assert-MascotEqual $scene.claude.ring "#FFF45806" "selected Claude focus ring"
    Assert-MascotEqual $scene.claude.thickness 2.5 "selected Claude ring width"
    Assert-MascotEqual $scene.claude.plate "#FFF45806" "selected Claude saturated plate"
    Assert-MascotEqual $scene.claude.glow 1.0 "selected Claude halo"
    Assert-MascotEqual $scene.claude.select 1.0 "selected Claude selection ring"
    Assert-MascotEqual $scene.gpt.opacity 1.0 "unselected recent GPT stays visible"
    Assert-MascotEqual $scene.gpt.ring "#FF5B2BD6" "unselected recent GPT ring"
    Assert-MascotEqual $scene.gpt.thickness 2.0 "unselected recent GPT ring width"
    Assert-MascotEqual $scene.gpt.plate "#FFE4D9FF" "unselected recent GPT plate stays idle"
    Assert-MascotEqual $scene.gpt.glow 0.0 "unselected recent GPT has no halo"
    Assert-MascotEqual $scene.gpt.select 0.0 "unselected recent GPT has no selection ring"
    Assert-MascotEqual $scene.grok.opacity 0.32 "unselected stale Grok opacity"
    Assert-MascotEqual $scene.grok.select 0.0 "unselected stale Grok has no selection ring"
    Assert-MascotEqual $scene.gemini.opacity 0.32 "unselected stale Gemini opacity"
    Complete-MascotTest

    Start-MascotTest "ranks selection above recency above inactivity for every family"
    foreach ($family in @("ds", "claude", "gpt", "grok", "gemini")) {
        $script:Settings.ModelFilter = $family
        Set-WidgetMascotState -Families @($family)
        $selected = (Get-MascotScene)[$family]

        $script:Settings.ModelFilter = ""
        Set-WidgetMascotState -Families @($family)
        $recent = (Get-MascotScene)[$family]

        Set-WidgetMascotState -Families @()
        $idle = (Get-MascotScene)[$family]

        $selectedScore = Get-MascotContrastScore -State $selected
        $recentScore = Get-MascotContrastScore -State $recent
        $idleScore = Get-MascotContrastScore -State $idle
        Assert-MascotAbove $selectedScore ($recentScore + 5) "$family selection outranks recency"
        Assert-MascotAbove $recentScore ($idleScore + 5) "$family recency outranks inactivity"
        Assert-MascotTrue ($selected.tooltip -ne $recent.tooltip) "$family selected tooltip differs from recent"
        Assert-MascotTrue ($recent.tooltip -ne $idle.tooltip) "$family recent tooltip differs from idle"
        Assert-MascotTrue ($selected.tooltip.Length -gt $recent.tooltip.Length) "$family selected tooltip spells out the selection"
        Assert-MascotEqual $idle.opacity 0.32 "$family idle opacity"
        Assert-MascotEqual $idle.ring "#FFFFFFFF" "$family idle ring"
        Assert-MascotEqual $idle.thickness 1.5 "$family idle ring width"
        Assert-MascotEqual $idle.glow 0.0 "$family idle halo"
        Assert-MascotEqual $idle.select 0.0 "$family idle selection ring"
        Assert-MascotEqual $idle.plate $recent.plate "$family idle plate matches the recency plate"
    }
    $script:Settings.ModelFilter = ""
    Set-WidgetMascotState -Families @()
    Assert-MascotEqual ([double]$gptBody.StrokeThickness) 1.2 "idle GPT artwork outline width"
    Complete-MascotTest
} finally {
    if ($script:Window) {
        $script:Window.Content = $null
    }
}

$result = [ordered]@{
    passed = @($script:Passed)
    failed = @($script:Failed)
}
$result | ConvertTo-Json -Depth 4 -Compress
if ($script:Failed.Count -gt 0) {
    exit 1
}
