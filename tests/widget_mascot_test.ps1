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
        $scene[$definition.Family] = [ordered]@{
            opacity = [double]$element.Opacity
            thickness = [double]$element.BorderThickness.Left
            ring = ([System.Windows.Media.SolidColorBrush]($element.BorderBrush)).Color.ToString()
            plate = ([System.Windows.Media.SolidColorBrush]($element.Background)).Color.ToString()
            glow = [double]$glow.Opacity
        }
    }
    return $scene
}

$script:Settings = [pscustomobject]@{ ModelFilter = "" }

try {
    Start-MascotTest "highlights families with requests and fades the rest"
    Set-WidgetMascotState -Families @("ds", "gpt")
    $scene = Get-MascotScene
    Assert-MascotEqual $scene.ds.opacity 1.0 "active DeepSeek opacity"
    Assert-MascotEqual $scene.ds.ring "#FF1B39C8" "active DeepSeek ring"
    Assert-MascotEqual $scene.ds.plate "#FF2A4BE6" "active DeepSeek plate"
    Assert-MascotEqual $scene.ds.thickness 2.0 "active DeepSeek ring width"
    Assert-MascotEqual $scene.ds.glow 1.0 "active DeepSeek glow"
    Assert-MascotEqual $scene.gpt.opacity 1.0 "active GPT opacity"
    Assert-MascotEqual $scene.gpt.ring "#FF5B2BD6" "active GPT ring"
    Assert-MascotEqual $scene.gpt.plate "#FF6B46E0" "active GPT plate"
    Assert-MascotEqual $scene.gpt.thickness 2.0 "active GPT ring width"
    Assert-MascotEqual $scene.gpt.glow 1.0 "active GPT glow"
    Assert-MascotEqual $scene.claude.opacity 0.32 "idle Claude opacity"
    Assert-MascotEqual $scene.claude.ring "#FFFFFFFF" "idle Claude ring"
    Assert-MascotEqual $scene.claude.thickness 1.5 "idle Claude ring width"
    Assert-MascotEqual $scene.claude.plate "#FFFFE8D9" "idle Claude plate"
    Assert-MascotEqual $scene.grok.plate "#FFDADAE3" "idle Grok plate"
    Assert-MascotEqual $scene.gemini.opacity 0.32 "idle Gemini opacity"
    Assert-MascotEqual $scene.gemini.glow 0.0 "idle Gemini glow"
    $gptBody = $script:Window.FindName("MascotGptBody")
    Assert-MascotEqual ([System.Windows.Media.SolidColorBrush]($gptBody.Stroke)).Color.ToString() "#FF5B2BD6" "active GPT artwork outline"
    Assert-MascotEqual ([double]$gptBody.StrokeThickness) 2.0 "active GPT artwork outline width"
    Complete-MascotTest

    Start-MascotTest "keeps the selected filter outline and dims unselected families"
    $script:Settings.ModelFilter = "ds,claude"
    Set-WidgetMascotState -Families @("ds", "gpt")
    $scene = Get-MascotScene
    Assert-MascotEqual $scene.ds.ring "#FF6C7DF0" "selected DeepSeek outline"
    Assert-MascotEqual $scene.ds.thickness 2.0 "selected DeepSeek outline width"
    Assert-MascotEqual $scene.ds.plate "#FF2A4BE6" "selected active DeepSeek plate"
    Assert-MascotEqual $scene.ds.glow 1.0 "selected active DeepSeek glow"
    Assert-MascotEqual $scene.claude.opacity 1.0 "selected Claude opacity"
    Assert-MascotEqual $scene.claude.ring "#FF6C7DF0" "selected Claude outline"
    Assert-MascotEqual $scene.claude.plate "#FFFFE8D9" "selected unused Claude plate"
    Assert-MascotEqual $scene.claude.glow 0.0 "selected unused Claude glow"
    Assert-MascotEqual $scene.gpt.opacity 0.4 "unselected GPT opacity"
    Assert-MascotEqual $scene.gpt.ring "#FFFFFFFF" "unselected GPT ring"
    Assert-MascotEqual $scene.gpt.thickness 1.5 "unselected GPT ring width"
    Assert-MascotEqual $scene.gpt.plate "#FFE4D9FF" "unselected GPT plate"
    Assert-MascotEqual $scene.gpt.glow 0.0 "unselected GPT glow"
    Assert-MascotEqual ([System.Windows.Media.SolidColorBrush]($gptBody.Stroke)).Color.ToString() "#FFC9B6F5" "unselected GPT artwork outline"
    Assert-MascotEqual ([double]$gptBody.StrokeThickness) 1.2 "unselected GPT artwork outline width"
    Complete-MascotTest

    Start-MascotTest "returns to the idle palette when no family is active"
    $script:Settings.ModelFilter = ""
    Set-WidgetMascotState -Families @()
    $scene = Get-MascotScene
    foreach ($family in @("ds", "claude", "gpt", "grok", "gemini")) {
        Assert-MascotEqual $scene[$family].opacity 0.32 "idle $family opacity"
        Assert-MascotEqual $scene[$family].ring "#FFFFFFFF" "idle $family ring"
        Assert-MascotEqual $scene[$family].thickness 1.5 "idle $family ring width"
        Assert-MascotEqual $scene[$family].glow 0.0 "idle $family glow"
    }
    Assert-MascotEqual $scene.gpt.plate "#FFE4D9FF" "idle GPT plate"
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
