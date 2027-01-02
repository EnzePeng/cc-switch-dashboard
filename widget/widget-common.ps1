Set-StrictMode -Version 2.0

$script:WidgetInvariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
$script:WidgetDefaultWidth = 168.0
$script:WidgetDefaultHeight = 58.0
$script:WidgetRevealPixels = 20.0
$script:WidgetDockThreshold = 8.0
$script:WidgetMinRecentMinutes = 1
$script:WidgetMaxRecentMinutes = 1440
$script:WidgetDefaultRecentMinutes = 5
$script:WidgetActivityWindowSeconds = 60

function New-WidgetRect {
    param(
        [double]$Left,
        [double]$Top,
        [double]$Width,
        [double]$Height
    )

    return [pscustomobject][ordered]@{
        Left = [double]$Left
        Top = [double]$Top
        Width = [double]$Width
        Height = [double]$Height
        Right = [double]($Left + $Width)
        Bottom = [double]($Top + $Height)
    }
}

function New-WidgetScreen {
    param(
        [string]$DeviceName,
        [bool]$Primary,
        [double]$Left,
        [double]$Top,
        [double]$Width,
        [double]$Height,
        [double]$WorkingLeft,
        [double]$WorkingTop,
        [double]$WorkingWidth,
        [double]$WorkingHeight
    )

    return [pscustomobject][ordered]@{
        DeviceName = $DeviceName
        Primary = $Primary
        Bounds = New-WidgetRect -Left $Left -Top $Top -Width $Width -Height $Height
        WorkingArea = New-WidgetRect -Left $WorkingLeft -Top $WorkingTop -Width $WorkingWidth -Height $WorkingHeight
    }
}

function Get-ShanghaiToday {
    param([datetime]$UtcNow = [datetime]::UtcNow)

    if ($UtcNow.Kind -eq [System.DateTimeKind]::Local) {
        $UtcNow = $UtcNow.ToUniversalTime()
    } elseif ($UtcNow.Kind -ne [System.DateTimeKind]::Utc) {
        $UtcNow = [datetime]::SpecifyKind($UtcNow, [System.DateTimeKind]::Utc)
    }
    return $UtcNow.AddHours(8).ToString("yyyy-MM-dd", $script:WidgetInvariantCulture)
}

function ConvertTo-WidgetFiniteDouble {
    param(
        $Value,
        [string]$FieldName
    )

    if ($null -eq $Value) {
        throw "Missing numeric field: $FieldName"
    }
    $text = [Convert]::ToString($Value, $script:WidgetInvariantCulture)
    $parsed = 0.0
    if (
        -not [double]::TryParse(
            $text,
            [System.Globalization.NumberStyles]::Float,
            $script:WidgetInvariantCulture,
            [ref]$parsed
        ) -or
        [double]::IsNaN($parsed) -or
        [double]::IsInfinity($parsed)
    ) {
        throw "Invalid numeric field: $FieldName"
    }
    return [double]$parsed
}

function ConvertFrom-WidgetUsageJson {
    param([string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw "Usage response was empty."
    }
    try {
        $payload = $Json | ConvertFrom-Json
    } catch {
        throw "Usage response was not valid JSON."
    }
    if (
        -not $payload.PSObject.Properties["totals"] -or
        $null -eq $payload.totals
    ) {
        throw "Usage response is missing totals."
    }

    $cacheHitRate = $null
    if (
        $payload.totals.PSObject.Properties["cache_hit_rate"] -and
        $null -ne $payload.totals.cache_hit_rate
    ) {
        $cacheHitRate = ConvertTo-WidgetFiniteDouble `
            -Value $payload.totals.cache_hit_rate `
            -FieldName "totals.cache_hit_rate"
    }

    $generatedAt = $null
    if (
        $payload.PSObject.Properties["generated_at"] -and
        -not [string]::IsNullOrWhiteSpace([string]$payload.generated_at)
    ) {
        $generatedAt = [string]$payload.generated_at
    }

    $rateCny = $null
    $rateSource = $null
    $rateState = $null
    $rateProvider = $null
    $rateWarning = $null
    if (
        $payload.PSObject.Properties["conversion"] -and
        $null -ne $payload.conversion
    ) {
        $conversion = $payload.conversion
        if ($conversion.PSObject.Properties["usd_to_cny"]) {
            $rateCny = ConvertTo-WidgetFiniteDouble `
                -Value $conversion.usd_to_cny `
                -FieldName "conversion.usd_to_cny"
        }
        foreach ($name in @("rate_source", "source")) {
            if (
                $conversion.PSObject.Properties[$name] -and
                -not [string]::IsNullOrWhiteSpace([string]$conversion.$name)
            ) {
                $rateSource = [string]$conversion.$name
                break
            }
        }
        if (
            $conversion.PSObject.Properties["rate_state"] -and
            -not [string]::IsNullOrWhiteSpace([string]$conversion.rate_state)
        ) {
            $rateState = [string]$conversion.rate_state
        }
        if (
            $conversion.PSObject.Properties["rate_provider"] -and
            -not [string]::IsNullOrWhiteSpace([string]$conversion.rate_provider)
        ) {
            $rateProvider = [string]$conversion.rate_provider
        }
        if (
            $conversion.PSObject.Properties["rate_warning"] -and
            -not [string]::IsNullOrWhiteSpace([string]$conversion.rate_warning)
        ) {
            $rateWarning = [string]$conversion.rate_warning
        }
    }

    if (-not $payload.totals.PSObject.Properties["total_tokens"]) {
        throw "Usage response is missing totals.total_tokens."
    }
    if (-not $payload.totals.PSObject.Properties["cost_cny"]) {
        throw "Usage response is missing totals.cost_cny."
    }

    $optionalTotals = @{}
    foreach ($field in @("request_count", "success_rate", "input_tokens", "output_tokens", "cache_read_tokens")) {
        $optionalTotals[$field] = $null
        if (
            $payload.totals.PSObject.Properties[$field] -and
            $null -ne $payload.totals.$field
        ) {
            $optionalTotals[$field] = ConvertTo-WidgetFiniteDouble `
                -Value $payload.totals.$field `
                -FieldName "totals.$field"
        }
    }

    return [pscustomobject][ordered]@{
        TotalTokens = ConvertTo-WidgetFiniteDouble `
            -Value $payload.totals.total_tokens `
            -FieldName "totals.total_tokens"
        CacheHitRate = $cacheHitRate
        CostCny = ConvertTo-WidgetFiniteDouble `
            -Value $payload.totals.cost_cny `
            -FieldName "totals.cost_cny"
        RequestCount = $optionalTotals["request_count"]
        SuccessRate = $optionalTotals["success_rate"]
        InputTokens = $optionalTotals["input_tokens"]
        OutputTokens = $optionalTotals["output_tokens"]
        CacheReadTokens = $optionalTotals["cache_read_tokens"]
        GeneratedAt = $generatedAt
        RateCny = $rateCny
        RateSource = $rateSource
        RateState = $rateState
        RateProvider = $rateProvider
        RateWarning = $rateWarning
    }
}

function ConvertFrom-WidgetActivityJson {
    param([string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw "Activity response was empty."
    }
    try {
        $payload = $Json | ConvertFrom-Json
    } catch {
        throw "Activity response was not valid JSON."
    }
    if (
        $null -eq $payload -or
        -not $payload.PSObject.Properties["window_seconds"] -or
        -not $payload.PSObject.Properties["models"]
    ) {
        throw "Activity response is missing window_seconds or models."
    }

    $windowSeconds = 0
    if (
        -not [int]::TryParse(
            [string]$payload.window_seconds,
            [ref]$windowSeconds
        ) -or
        $windowSeconds -lt 1
    ) {
        throw "Activity response contained an invalid window_seconds."
    }

    $models = New-Object System.Collections.ArrayList
    foreach ($entry in @($payload.models)) {
        if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string]$entry)) {
            continue
        }
        [void]$models.Add([string]$entry)
    }

    $generatedAt = $null
    if (
        $payload.PSObject.Properties["generated_at"] -and
        -not [string]::IsNullOrWhiteSpace([string]$payload.generated_at)
    ) {
        $generatedAt = [string]$payload.generated_at
    }
    $latestRequestAt = $null
    if (
        $payload.PSObject.Properties["freshness"] -and
        $null -ne $payload.freshness -and
        $payload.freshness.PSObject.Properties["latest_request_at"] -and
        -not [string]::IsNullOrWhiteSpace([string]$payload.freshness.latest_request_at)
    ) {
        $latestRequestAt = [string]$payload.freshness.latest_request_at
    }

    return [pscustomobject][ordered]@{
        WindowSeconds = [int]$windowSeconds
        Models = @($models.ToArray())
        Families = @(Get-WidgetRecentFamilies -Models @($models.ToArray()))
        GeneratedAt = $generatedAt
        LatestRequestAt = $latestRequestAt
    }
}

function Format-WidgetFixed {
    param(
        [double]$Value,
        [int]$Digits
    )

    if ($Digits -eq 0) {
        return $Value.ToString("0", $script:WidgetInvariantCulture)
    }
    $format = "0." + ("0" * $Digits)
    $text = $Value.ToString($format, $script:WidgetInvariantCulture)
    if ($text.Contains(".")) {
        $text = $text.TrimEnd("0").TrimEnd(".")
    }
    return $text
}

function Format-WidgetTokenAmount {
    param($Value)

    $numeric = ConvertTo-WidgetFiniteDouble -Value $Value -FieldName "tokens"
    $absolute = [math]::Abs($numeric)
    if ($absolute -ge 100000000) {
        return "$(Format-WidgetFixed -Value ($numeric / 100000000) -Digits 2) 亿"
    }
    if ($absolute -ge 10000) {
        return "$(Format-WidgetFixed -Value ($numeric / 10000) -Digits 1) 万"
    }
    return [math]::Round($numeric).ToString("N0", [System.Globalization.CultureInfo]::GetCultureInfo("en-US"))
}

function Format-WidgetPercent {
    param($Value)

    if ($null -eq $Value) {
        return "—"
    }
    $numeric = ConvertTo-WidgetFiniteDouble -Value $Value -FieldName "cache_hit_rate"
    $percent = $numeric * 100
    if ($percent -gt 0 -and $percent -lt 0.1) {
        return "<0.1%"
    }
    return "$(Format-WidgetFixed -Value $percent -Digits 1)%"
}

function Format-WidgetMoney {
    param($Value)

    $numeric = ConvertTo-WidgetFiniteDouble -Value $Value -FieldName "cost_cny"
    $absolute = [math]::Abs($numeric)
    if ($absolute -eq 0) {
        return "0.00"
    }
    if ($absolute -lt 0.000001) {
        return "<0.000001"
    }

    if ($absolute -lt 0.0001) {
        $digits = 8
    } elseif ($absolute -lt 0.001) {
        $digits = 7
    } elseif ($absolute -lt 0.01) {
        $digits = 6
    } elseif ($absolute -lt 0.1) {
        $digits = 5
    } elseif ($absolute -lt 1) {
        $digits = 4
    } else {
        $digits = 2
    }
    return Format-WidgetFixed -Value $numeric -Digits $digits
}

function Get-WidgetRateToolTip {
    param($Usage)

    if ($null -eq $Usage -or $null -eq $Usage.RateCny) {
        return $null
    }
    $sourceText = switch ([string]$Usage.RateSource) {
        "cc-switch" {
            if ($Usage.RateState -eq "manual") {
                "CC Switch 手动汇率"
            } else {
                "CC Switch 自动汇率"
            }
            break
        }
        "fallback" {
            if ($Usage.RateState -eq "last-known") {
                "备用汇率（上次有效）"
            } else {
                "备用汇率（默认）"
            }
            break
        }
        "request" { "手动覆盖汇率"; break }
        default { "汇率来源未知" }
    }
    $parts = @(
        "1 USD ≈ $(Format-WidgetFixed -Value $Usage.RateCny -Digits 6) CNY",
        $sourceText
    )
    if (-not [string]::IsNullOrWhiteSpace([string]$Usage.RateProvider)) {
        $parts += [string]$Usage.RateProvider
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Usage.RateWarning)) {
        $parts += [string]$Usage.RateWarning
    }
    return $parts -join " · "
}

function Get-WidgetModelFamily {
    param([string]$Model)

    $name = ([string]$Model).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($name)) {
        return $null
    }
    if ($name.Contains("claude")) {
        return "claude"
    }
    if ($name.Contains("deepseek") -or $name -eq "ds" -or $name.StartsWith("ds-") -or $name.StartsWith("ds_")) {
        return "ds"
    }
    if (
        $name.Contains("gpt") -or
        $name.Contains("codex") -or
        $name.Contains("chatgpt") -or
        $name.Contains("openai")
    ) {
        return "gpt"
    }
    if ($name.Contains("grok")) {
        return "grok"
    }
    if ($name.Contains("gemini")) {
        return "gemini"
    }
    return $null
}

function Get-WidgetRecentFamilies {
    param($Models)

    $families = New-Object System.Collections.ArrayList
    foreach ($model in @($Models)) {
        if ($null -eq $model) {
            continue
        }
        $name = [string]$model
        if ($model.PSObject.Properties["model"]) {
            $name = [string]$model.model
        }
        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }
        $family = Get-WidgetModelFamily -Model $name
        if ($family -and -not $families.Contains($family)) {
            [void]$families.Add($family)
        }
    }
    return $families.ToArray()
}

function Get-WidgetPeriodName {
    param($Settings)

    if (
        $null -ne $Settings -and
        $Settings.PSObject.Properties["Mode"] -and
        [string]$Settings.Mode -eq "recent"
    ) {
        $minutes = $script:WidgetDefaultRecentMinutes
        if ($Settings.PSObject.Properties["RecentMinutes"] -and $null -ne $Settings.RecentMinutes) {
            $minutes = [int]$Settings.RecentMinutes
        }
        return "最近 $minutes 分钟"
    }
    return "今日"
}

function Get-WidgetModeLabel {
    param($Settings)

    if (
        $null -ne $Settings -and
        $Settings.PSObject.Properties["Mode"] -and
        [string]$Settings.Mode -eq "recent"
    ) {
        $minutes = $script:WidgetDefaultRecentMinutes
        if ($Settings.PSObject.Properties["RecentMinutes"] -and $null -ne $Settings.RecentMinutes) {
            $minutes = [int]$Settings.RecentMinutes
        }
        if ($minutes -ge 60 -and ($minutes % 60) -eq 0) {
            return "近$($minutes / 60)时"
        }
        return "近${minutes}分"
    }
    return "今日"
}

$script:WidgetModelFamilies = @("ds", "claude", "gpt", "grok", "gemini")
$script:WidgetModelFamilyNames = @{
    "ds" = "DeepSeek"
    "claude" = "Claude"
    "gpt" = "GPT"
    "grok" = "Grok"
    "gemini" = "Gemini"
}

function ConvertTo-WidgetModelFilterList {
    param($Filter)

    $selected = @()
    foreach ($raw in @($Filter)) {
        if ($null -eq $raw) {
            continue
        }
        foreach ($part in ([string]$raw).Split(",")) {
            $text = $part.Trim().ToLowerInvariant()
            if ($text -eq "all" -or $text -eq "any") {
                continue
            }
            if ($script:WidgetModelFamilies -contains $text -and ($selected -notcontains $text)) {
                $selected += $text
            }
        }
    }
    $ordered = @()
    foreach ($family in $script:WidgetModelFamilies) {
        if ($selected -contains $family) {
            $ordered += $family
        }
    }
    return ($ordered -join ",")
}

function Get-WidgetModelFilterFamilies {
    param($Filter)

    $normalized = ConvertTo-WidgetModelFilterList -Filter $Filter
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return @()
    }
    return @($normalized.Split(","))
}

function Get-WidgetModelFilterName {
    param([string]$Family)

    $key = ([string]$Family).Trim().ToLowerInvariant()
    if ($script:WidgetModelFamilyNames.ContainsKey($key)) {
        return $script:WidgetModelFamilyNames[$key]
    }
    return ""
}

function Get-WidgetModelFilterLabel {
    param($Filter)

    $names = @()
    foreach ($family in @(Get-WidgetModelFilterFamilies -Filter $Filter)) {
        $name = Get-WidgetModelFilterName -Family $family
        if ($name) {
            $names += $name
        }
    }
    return ($names -join " + ")
}

function Get-WidgetDetailToolTip {
    param(
        $Usage,
        [string]$Prefix = "今日用量"
    )

    if ($null -eq $Usage) {
        return $null
    }
    $parts = @()
    if ($null -ne $Usage.PSObject.Properties["RequestCount"] -and $null -ne $Usage.RequestCount) {
        $requests = [math]::Round([double]$Usage.RequestCount).ToString(
            "N0",
            [System.Globalization.CultureInfo]::GetCultureInfo("en-US")
        )
        $parts += "$requests 次请求"
    }
    if ($null -ne $Usage.PSObject.Properties["SuccessRate"] -and $null -ne $Usage.SuccessRate) {
        $parts += "成功率 $(Format-WidgetPercent -Value $Usage.SuccessRate)"
    }
    if ($null -ne $Usage.PSObject.Properties["InputTokens"] -and $null -ne $Usage.InputTokens) {
        $parts += "输入 $(Format-WidgetTokenAmount -Value $Usage.InputTokens)"
    }
    if ($null -ne $Usage.PSObject.Properties["OutputTokens"] -and $null -ne $Usage.OutputTokens) {
        $parts += "输出 $(Format-WidgetTokenAmount -Value $Usage.OutputTokens)"
    }
    if ($null -ne $Usage.PSObject.Properties["CacheReadTokens"] -and $null -ne $Usage.CacheReadTokens) {
        $parts += "缓存读取 $(Format-WidgetTokenAmount -Value $Usage.CacheReadTokens)"
    }
    if ($parts.Count -eq 0) {
        return $null
    }
    return "$Prefix：$($parts -join ' · ')"
}

function Get-WidgetDisplayRows {
    param(
        [ValidateSet("loading", "offline", "error", "data")]
        [string]$State,
        $Usage,
        [string]$Detail
    )

    $row1 = "Token 获取中 · 缓存 —"
    $row2 = "≈ ¥— · 正在连接本地看板"
    if ($State -eq "offline") {
        $row1 = "Token 暂不可用 · 缓存 —"
        $row2 = "≈ ¥— · 本地看板离线"
    } elseif ($State -eq "error") {
        $row1 = "Token 暂不可用 · 缓存 —"
        $row2 = "≈ ¥— · 数据读取失败"
    } elseif ($State -eq "data" -and $null -ne $Usage) {
        $tokenText = Format-WidgetTokenAmount -Value $Usage.TotalTokens
        $cacheText = Format-WidgetPercent -Value $Usage.CacheHitRate
        $moneyText = Format-WidgetMoney -Value $Usage.CostCny
        $row1 = "Token $tokenText · 缓存 $cacheText"
        $row2 = "≈ ¥$moneyText"
    }

    if (-not [string]::IsNullOrWhiteSpace($Detail)) {
        $row2 = "$row2 · $Detail"
    }
    $row1 = $row1.Replace("`r", " ").Replace("`n", " ")
    $row2 = $row2.Replace("`r", " ").Replace("`n", " ")
    return [pscustomobject][ordered]@{
        Row1 = $row1
        Row2 = $row2
        State = $State
    }
}

function Get-DefaultWidgetSettings {
    return [pscustomobject][ordered]@{
        Version = 1
        Pinned = $false
        Edge = "none"
        Left = $null
        Top = $null
        ScreenDeviceName = $null
        ScreenBounds = $null
        Mode = "today"
        RecentMinutes = $script:WidgetDefaultRecentMinutes
        ModelFilter = ""
    }
}

function Normalize-WidgetSettings {
    param($Settings)

    $normalized = Get-DefaultWidgetSettings
    if ($null -eq $Settings) {
        return $normalized
    }

    if ($Settings.PSObject.Properties["Pinned"]) {
        $normalized.Pinned = [bool]$Settings.Pinned
    }
    if ($Settings.PSObject.Properties["Edge"]) {
        $edge = [string]$Settings.Edge
        if ($edge -in @("left", "right", "top", "bottom", "none")) {
            $normalized.Edge = $edge
        }
    }
    foreach ($name in @("Left", "Top")) {
        if ($Settings.PSObject.Properties[$name] -and $null -ne $Settings.$name) {
            try {
                $normalized.$name = ConvertTo-WidgetFiniteDouble `
                    -Value $Settings.$name `
                    -FieldName "settings.$name"
            } catch {
                $normalized.$name = $null
            }
        }
    }
    if ($Settings.PSObject.Properties["ScreenDeviceName"] -and $Settings.ScreenDeviceName) {
        $normalized.ScreenDeviceName = [string]$Settings.ScreenDeviceName
    }
    if ($Settings.PSObject.Properties["ScreenBounds"] -and $Settings.ScreenBounds) {
        $normalized.ScreenBounds = [string]$Settings.ScreenBounds
    }
    if ($Settings.PSObject.Properties["Mode"] -and [string]$Settings.Mode -in @("today", "recent")) {
        $normalized.Mode = [string]$Settings.Mode
    }
    if ($Settings.PSObject.Properties["ModelFilter"] -and $null -ne $Settings.ModelFilter) {
        $normalized.ModelFilter = ConvertTo-WidgetModelFilterList -Filter $Settings.ModelFilter
    }
    if ($Settings.PSObject.Properties["RecentMinutes"] -and $null -ne $Settings.RecentMinutes) {
        $minutes = 0
        if ([int]::TryParse([string]$Settings.RecentMinutes, [ref]$minutes)) {
            $normalized.RecentMinutes = [int][math]::Min(
                $script:WidgetMaxRecentMinutes,
                [math]::Max($script:WidgetMinRecentMinutes, $minutes)
            )
        }
    }
    return $normalized
}

function ConvertFrom-WidgetSettingsJson {
    param([string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) {
        return Get-DefaultWidgetSettings
    }
    try {
        return Normalize-WidgetSettings -Settings ($Json | ConvertFrom-Json)
    } catch {
        return Get-DefaultWidgetSettings
    }
}

function Read-WidgetSettings {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return Get-DefaultWidgetSettings
    }
    try {
        return ConvertFrom-WidgetSettingsJson -Json (Get-Content -LiteralPath $Path -Raw)
    } catch {
        return Get-DefaultWidgetSettings
    }
}

function Write-WidgetSettings {
    param(
        [string]$Path,
        $Settings
    )

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $normalized = Normalize-WidgetSettings -Settings $Settings
    $temporaryPath = "$Path.tmp"
    $normalized | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $temporaryPath -Encoding UTF8
    Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
}

function Test-WidgetRectIntersects {
    param(
        $LeftRect,
        $RightRect
    )

    return (
        $LeftRect.Left -lt $RightRect.Right -and
        $LeftRect.Right -gt $RightRect.Left -and
        $LeftRect.Top -lt $RightRect.Bottom -and
        $LeftRect.Bottom -gt $RightRect.Top
    )
}

function Get-WidgetIntersectionArea {
    param(
        $LeftRect,
        $RightRect
    )

    $width = [math]::Max(
        0,
        [math]::Min($LeftRect.Right, $RightRect.Right) -
            [math]::Max($LeftRect.Left, $RightRect.Left)
    )
    $height = [math]::Max(
        0,
        [math]::Min($LeftRect.Bottom, $RightRect.Bottom) -
            [math]::Max($LeftRect.Top, $RightRect.Top)
    )
    return [double]($width * $height)
}

function Get-WidgetNearestEdge {
    param(
        $Rect,
        $WorkingArea,
        [double]$Threshold = $script:WidgetDockThreshold,
        [switch]$Force
    )

    $distances = [ordered]@{
        left = [math]::Abs($Rect.Left - $WorkingArea.Left)
        right = [math]::Abs($WorkingArea.Right - $Rect.Right)
        top = [math]::Abs($Rect.Top - $WorkingArea.Top)
        bottom = [math]::Abs($WorkingArea.Bottom - $Rect.Bottom)
    }
    $edge = "none"
    $minimum = [double]::PositiveInfinity
    foreach ($candidate in @("left", "right", "top", "bottom")) {
        if ($distances[$candidate] -lt $minimum) {
            $minimum = [double]$distances[$candidate]
            $edge = $candidate
        }
    }
    if (-not $Force -and $minimum -gt $Threshold) {
        return "none"
    }
    return $edge
}

function Get-WidgetDockThresholdPixels {
    param(
        [double]$Dpi = 96.0,
        [double]$ThresholdDips = $script:WidgetDockThreshold
    )

    if ($Dpi -le 0) {
        $Dpi = 96.0
    }
    return [double][math]::Round($ThresholdDips * ($Dpi / 96.0))
}

function Get-WidgetNearestEdgeFromPoint {
    param(
        $Point,
        $WorkingArea,
        [double]$Threshold,
        [switch]$Force
    )

    $distances = [ordered]@{
        left = [math]::Abs($Point.X - $WorkingArea.Left)
        right = [math]::Abs($Point.X - $WorkingArea.Right)
        top = [math]::Abs($Point.Y - $WorkingArea.Top)
        bottom = [math]::Abs($Point.Y - $WorkingArea.Bottom)
    }
    $edge = "none"
    $minimum = [double]::PositiveInfinity
    foreach ($candidate in @("left", "right", "top", "bottom")) {
        if ($distances[$candidate] -lt $minimum) {
            $minimum = [double]$distances[$candidate]
            $edge = $candidate
        }
    }
    if (-not $Force -and $minimum -gt $Threshold) {
        return "none"
    }
    return $edge
}

function Resolve-WidgetDockEdge {
    param(
        $Rect,
        $WorkingArea,
        $ReleasePoint,
        [double]$Dpi = 96.0,
        [bool]$Pinned = $false
    )

    $threshold = Get-WidgetDockThresholdPixels -Dpi $Dpi
    if ($ReleasePoint) {
        $pointEdge = Get-WidgetNearestEdgeFromPoint `
            -Point $ReleasePoint `
            -WorkingArea $WorkingArea `
            -Threshold $threshold
        if ($pointEdge -ne "none") {
            return $pointEdge
        }
    }

    $rectEdge = Get-WidgetNearestEdge `
        -Rect $Rect `
        -WorkingArea $WorkingArea `
        -Threshold $threshold
    if ($rectEdge -ne "none") {
        return $rectEdge
    }

    # Pinned widgets are no longer force-snapped to the closest edge; a small gap stays floating.
    return "none"
}

function Get-WidgetDockPosition {
    param(
        [ValidateSet("left", "right", "top", "bottom")]
        [string]$Edge,
        $WorkingArea,
        [double]$WindowWidth,
        [double]$WindowHeight,
        [double]$RevealPixels = $script:WidgetRevealPixels,
        [bool]$Hidden = $false
    )

    $left = $WorkingArea.Left
    $top = $WorkingArea.Top
    switch ($Edge) {
        "left" {
            $left = if ($Hidden) {
                $WorkingArea.Left - $WindowWidth + $RevealPixels
            } else {
                $WorkingArea.Left
            }
        }
        "right" {
            $left = if ($Hidden) {
                $WorkingArea.Right - $RevealPixels
            } else {
                $WorkingArea.Right - $WindowWidth
            }
        }
        "top" {
            $top = if ($Hidden) {
                $WorkingArea.Top - $WindowHeight + $RevealPixels
            } else {
                $WorkingArea.Top
            }
        }
        "bottom" {
            $top = if ($Hidden) {
                $WorkingArea.Bottom - $RevealPixels
            } else {
                $WorkingArea.Bottom - $WindowHeight
            }
        }
    }
    return [pscustomobject][ordered]@{
        Left = [double]$left
        Top = [double]$top
    }
}

function Get-WidgetRevealHitArea {
    param(
        [ValidateSet("left", "right", "top", "bottom")]
        [string]$Edge,
        $WorkingArea,
        $WindowRect,
        [double]$RevealPixels = $script:WidgetRevealPixels
    )

    switch ($Edge) {
        "left" {
            return New-WidgetRect `
                -Left $WorkingArea.Left `
                -Top $WindowRect.Top `
                -Width $RevealPixels `
                -Height $WindowRect.Height
        }
        "right" {
            return New-WidgetRect `
                -Left ($WorkingArea.Right - $RevealPixels) `
                -Top $WindowRect.Top `
                -Width $RevealPixels `
                -Height $WindowRect.Height
        }
        "top" {
            return New-WidgetRect `
                -Left $WindowRect.Left `
                -Top $WorkingArea.Top `
                -Width $WindowRect.Width `
                -Height $RevealPixels
        }
        "bottom" {
            return New-WidgetRect `
                -Left $WindowRect.Left `
                -Top ($WorkingArea.Bottom - $RevealPixels) `
                -Width $WindowRect.Width `
                -Height $RevealPixels
        }
    }
}

function Clamp-WidgetRectWithinArea {
    param(
        $Rect,
        $WorkingArea
    )

    $maxLeft = [math]::Max($WorkingArea.Left, $WorkingArea.Right - $Rect.Width)
    $maxTop = [math]::Max($WorkingArea.Top, $WorkingArea.Bottom - $Rect.Height)
    $left = [math]::Min([math]::Max($Rect.Left, $WorkingArea.Left), $maxLeft)
    $top = [math]::Min([math]::Max($Rect.Top, $WorkingArea.Top), $maxTop)
    return [pscustomobject][ordered]@{
        Left = [double]$left
        Top = [double]$top
    }
}

function Select-WidgetScreen {
    param(
        $Screens,
        $Settings,
        $Rect
    )

    $screenList = @($Screens)
    if ($screenList.Count -eq 0) {
        throw "No screens were provided."
    }

    if (
        $Settings -and
        $Settings.ScreenDeviceName
    ) {
        $exact = @($screenList | Where-Object { $_.DeviceName -eq $Settings.ScreenDeviceName })
        if ($exact.Count -eq 1) {
            return $exact[0]
        }
    }

    if ($Rect) {
        $best = $null
        $bestArea = 0.0
        foreach ($screen in $screenList) {
            $area = Get-WidgetIntersectionArea -LeftRect $Rect -RightRect $screen.Bounds
            if ($area -gt $bestArea) {
                $bestArea = $area
                $best = $screen
            }
        }
        if ($best) {
            return $best
        }
    }

    $primary = @($screenList | Where-Object { $_.Primary })
    if ($primary.Count -gt 0) {
        return $primary[0]
    }
    return $screenList[0]
}

function Select-WidgetScreenForPoint {
    param(
        $Screens,
        $Point
    )

    $screenList = @($Screens)
    foreach ($screen in $screenList) {
        if (
            $Point.X -ge $screen.Bounds.Left -and
            $Point.X -lt $screen.Bounds.Right -and
            $Point.Y -ge $screen.Bounds.Top -and
            $Point.Y -lt $screen.Bounds.Bottom
        ) {
            return $screen
        }
    }

    $selected = $null
    $minimum = [double]::PositiveInfinity
    foreach ($screen in $screenList) {
        $closestX = [math]::Min([math]::Max($Point.X, $screen.Bounds.Left), $screen.Bounds.Right)
        $closestY = [math]::Min([math]::Max($Point.Y, $screen.Bounds.Top), $screen.Bounds.Bottom)
        $dx = $Point.X - $closestX
        $dy = $Point.Y - $closestY
        $distance = ($dx * $dx) + ($dy * $dy)
        if ($distance -lt $minimum) {
            $minimum = $distance
            $selected = $screen
        }
    }
    return $selected
}

function Resolve-WidgetPlacement {
    param(
        $Settings,
        $Screens,
        [double]$WindowWidth = $script:WidgetDefaultWidth,
        [double]$WindowHeight = $script:WidgetDefaultHeight,
        [double]$RevealPixels = $script:WidgetRevealPixels,
        [bool]$Hidden = $false
    )

    $normalized = Normalize-WidgetSettings -Settings $Settings
    $savedRect = $null
    if ($null -ne $normalized.Left -and $null -ne $normalized.Top) {
        $savedRect = New-WidgetRect `
            -Left $normalized.Left `
            -Top $normalized.Top `
            -Width $WindowWidth `
            -Height $WindowHeight
    }
    $screen = Select-WidgetScreen -Screens $Screens -Settings $normalized -Rect $savedRect
    $area = $screen.WorkingArea
    $edge = $normalized.Edge

    $fullLeft = $normalized.Left
    $fullTop = $normalized.Top
    if ($null -eq $fullLeft -or $null -eq $fullTop) {
        $fullLeft = $area.Right - $WindowWidth - 24
        $fullTop = $area.Top + (($area.Height - $WindowHeight) / 2)
    }

    if ($edge -ne "none") {
        $docked = Get-WidgetDockPosition `
            -Edge $edge `
            -WorkingArea $area `
            -WindowWidth $WindowWidth `
            -WindowHeight $WindowHeight `
            -RevealPixels $RevealPixels `
            -Hidden $false
        if ($edge -in @("left", "right")) {
            $fullLeft = $docked.Left
            $fullTop = [math]::Min(
                [math]::Max($fullTop, $area.Top),
                [math]::Max($area.Top, $area.Bottom - $WindowHeight)
            )
        } else {
            $fullTop = $docked.Top
            $fullLeft = [math]::Min(
                [math]::Max($fullLeft, $area.Left),
                [math]::Max($area.Left, $area.Right - $WindowWidth)
            )
        }
    } else {
        $clamped = Clamp-WidgetRectWithinArea `
            -Rect (New-WidgetRect -Left $fullLeft -Top $fullTop -Width $WindowWidth -Height $WindowHeight) `
            -WorkingArea $area
        $fullLeft = $clamped.Left
        $fullTop = $clamped.Top
    }

    $position = [pscustomobject][ordered]@{
        Left = [double]$fullLeft
        Top = [double]$fullTop
    }
    if ($Hidden -and $edge -ne "none") {
        $position = Get-WidgetDockPosition `
            -Edge $edge `
            -WorkingArea $area `
            -WindowWidth $WindowWidth `
            -WindowHeight $WindowHeight `
            -RevealPixels $RevealPixels `
            -Hidden $true
        if ($edge -in @("left", "right")) {
            $position.Top = [double]$fullTop
        } else {
            $position.Left = [double]$fullLeft
        }
    }

    $screenBounds = "{0},{1},{2},{3}" -f `
        [int]$screen.Bounds.Left, `
        [int]$screen.Bounds.Top, `
        [int]$screen.Bounds.Width, `
        [int]$screen.Bounds.Height
    $resolvedSettings = [pscustomobject][ordered]@{
        Version = 1
        Pinned = [bool]$normalized.Pinned
        Edge = [string]$edge
        Left = [double]$fullLeft
        Top = [double]$fullTop
        ScreenDeviceName = [string]$screen.DeviceName
        ScreenBounds = $screenBounds
        Mode = [string]$normalized.Mode
        RecentMinutes = [int]$normalized.RecentMinutes
        ModelFilter = [string]$normalized.ModelFilter
    }

    return [pscustomobject][ordered]@{
        Left = [double]$position.Left
        Top = [double]$position.Top
        FullLeft = [double]$fullLeft
        FullTop = [double]$fullTop
        Edge = [string]$edge
        Hidden = [bool]($Hidden -and $edge -ne "none")
        WindowWidth = [double]$WindowWidth
        WindowHeight = [double]$WindowHeight
        Screen = $screen
        Settings = $resolvedSettings
    }
}
