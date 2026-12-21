# T3 Quota HUD - Compact Design A (Codex-style Split Ring) Floating Overlay for Windows
# Zero modification to T3 Code. Native WPF, always-on-top, draggable, async live auto-refresh.

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Single-instance guard + wake-existing-instance signal
$createdNew = $false
$script:Mutex = New-Object System.Threading.Mutex($true, "Global\T3QuotaHudSingletonMutex", [ref]$createdNew)
$script:WakeEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, "Global\T3QuotaHudWakeEvent")
if (-not $createdNew) {
    try { $script:WakeEvent.Set() | Out-Null } catch {}
    exit 0
}

$script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:FetcherScript = Join-Path $script:ScriptDir "fetch_quotas.py"
$script:DataDir = Join-Path $env:USERPROFILE ".t3-quota-hud"
$script:ConfigPath = Join-Path $script:DataDir "hud-config.json"
$script:SnapshotPath = Join-Path $script:DataDir "last-snapshot.json"

if (-not (Test-Path $script:DataDir)) {
    New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
}

$script:PythonExe = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $script:PythonExe) {
    [System.Windows.Forms.MessageBox]::Show("python が見つかりません。", "T3 Quota HUD") | Out-Null
    exit 1
}

# Load or initialize config
$script:Config = [ordered]@{
    left            = $null
    top             = $null
    size            = "compact"   # mini | compact | normal
    colorMode       = "brand"     # brand | status
    opacity         = 0.94
    topmost         = $true
    demoMode        = $false
    refreshSeconds  = 120         # 60 | 120 | 300 | 0 (manual)
}

if (Test-Path $script:ConfigPath) {
    try {
        $loaded = Get-Content -Path $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $loaded.left)           { $script:Config.left           = [double]$loaded.left }
        if ($null -ne $loaded.top)            { $script:Config.top            = [double]$loaded.top }
        if ($loaded.size)                     { $script:Config.size           = [string]$loaded.size }
        if ($loaded.colorMode)                { $script:Config.colorMode      = [string]$loaded.colorMode }
        if ($null -ne $loaded.opacity)        { $script:Config.opacity        = [double]$loaded.opacity }
        if ($null -ne $loaded.topmost)        { $script:Config.topmost        = [bool]$loaded.topmost }
        if ($null -ne $loaded.demoMode)       { $script:Config.demoMode       = [bool]$loaded.demoMode }
        if ($null -ne $loaded.refreshSeconds) { $script:Config.refreshSeconds = [int]$loaded.refreshSeconds }
    } catch {}
}

function Save-HudConfig {
    try {
        $json = ($script:Config | ConvertTo-Json -Depth 4)
        [System.IO.File]::WriteAllText($script:ConfigPath, $json, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function New-SolidBrush([string]$hex) {
    $brush = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex)
    $brush.Freeze()
    return $brush
}

function Get-MetricBrush([object]$pct, [string]$brandHex) {
    if ($null -eq $pct) {
        return (New-SolidBrush "#33A1A1AA")
    }
    $val = [int]$pct
    if ($script:Config.colorMode -eq "status") {
        if ($val -le 20) { return (New-SolidBrush "#EF4444") }
        if ($val -le 45) { return (New-SolidBrush "#F59E0B") }
        return (New-SolidBrush "#22C55E")
    }
    if ($val -le 20) { return (New-SolidBrush "#EF4444") }
    return (New-SolidBrush $brandHex)
}

function New-ArcGeometry([double]$cx, [double]$cy, [double]$r, [double]$startDeg, [double]$endDeg, [bool]$clockwise) {
    $radStart = ($startDeg - 90.0) * [Math]::PI / 180.0
    $radEnd   = ($endDeg   - 90.0) * [Math]::PI / 180.0

    $x1 = $cx + $r * [Math]::Cos($radStart)
    $y1 = $cy + $r * [Math]::Sin($radStart)
    $x2 = $cx + $r * [Math]::Cos($radEnd)
    $y2 = $cy + $r * [Math]::Sin($radEnd)

    $sweep = [Math]::Abs($endDeg - $startDeg)
    $isLarge = ($sweep -gt 180.0)
    $dir = if ($clockwise) { [System.Windows.Media.SweepDirection]::Clockwise } else { [System.Windows.Media.SweepDirection]::Counterclockwise }

    $seg = New-Object System.Windows.Media.ArcSegment(
        (New-Object System.Windows.Point($x2, $y2)),
        (New-Object System.Windows.Size($r, $r)),
        0.0,
        $isLarge,
        $dir,
        $true
    )

    $fig = New-Object System.Windows.Media.PathFigure
    $fig.StartPoint = New-Object System.Windows.Point($x1, $y1)
    $fig.IsClosed = $false
    $fig.Segments.Add($seg) | Out-Null

    $geo = New-Object System.Windows.Media.PathGeometry
    $geo.Figures.Add($fig) | Out-Null
    $geo.Freeze()
    return $geo
}

function Format-ResetLabel([object]$epochSec, [object]$resetText) {
    if ($null -ne $epochSec) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $diff = [long]$epochSec - $now
        if ($diff -le 0) { return "まもなくリセット" }
        $ts = [TimeSpan]::FromSeconds($diff)
        if ($ts.Days -gt 0) { return "$($ts.Days)日 $($ts.Hours)時間後" }
        if ($ts.Hours -gt 0) { return "$($ts.Hours)時間 $($ts.Minutes)分後" }
        return "$($ts.Minutes)分後"
    }
    if ($resetText -and [string]$resetText -ne "") {
        return "リセット: $([string]$resetText)"
    }
    return ""
}

function Format-UpdatedTime([object]$epochSec) {
    if ($null -eq $epochSec) { return "" }
    try {
        $dt = [DateTimeOffset]::FromUnixTimeSeconds([long]$epochSec).ToLocalTime()
        return $dt.ToString("HH:mm:ss")
    } catch { return "" }
}

function Build-TooltipContent([string]$name, [string]$brandHex, [object]$pdata) {
    $border = New-Object System.Windows.Controls.Border
    $border.Background = New-SolidBrush "#F5141418"
    $border.BorderBrush = New-SolidBrush "#38FFFFFF"
    $border.BorderThickness = New-Object System.Windows.Thickness(1)
    $border.CornerRadius = New-Object System.Windows.CornerRadius(8)
    $border.Padding = New-Object System.Windows.Thickness(10, 8, 10, 8)

    $stack = New-Object System.Windows.Controls.StackPanel
    $stack.Orientation = "Vertical"

    $head = New-Object System.Windows.Controls.StackPanel
    $head.Orientation = "Horizontal"
    $head.Margin = New-Object System.Windows.Thickness(0, 0, 0, 5)

    $dot = New-Object System.Windows.Shapes.Ellipse
    $dot.Width = 7
    $dot.Height = 7
    $dot.Fill = New-SolidBrush $brandHex
    $dot.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $dot.VerticalAlignment = "Center"
    $head.Children.Add($dot) | Out-Null

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = $name
    $title.Foreground = New-SolidBrush "#F4F4F5"
    $title.FontWeight = "SemiBold"
    $title.FontSize = 12
    $head.Children.Add($title) | Out-Null

    if ($script:Config.demoMode) {
        $badge = New-Object System.Windows.Controls.TextBlock
        $badge.Text = "  [DEMO]"
        $badge.Foreground = New-SolidBrush "#60A5FA"
        $badge.FontSize = 10.5
        $badge.VerticalAlignment = "Center"
        $head.Children.Add($badge) | Out-Null
    }
    $stack.Children.Add($head) | Out-Null

    $h5Text = if ($null -ne $pdata.h5Remaining) { "$($pdata.h5Remaining)%" } else { "--" }
    $wkText = if ($null -ne $pdata.wkRemaining) { "$($pdata.wkRemaining)%" } else { "--" }
    $h5Rst  = Format-ResetLabel $pdata.h5ResetsAt $pdata.h5ResetText
    $wkRst  = Format-ResetLabel $pdata.wkResetsAt $pdata.wkResetText

    $row1 = New-Object System.Windows.Controls.TextBlock
    $row1.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas, Segoe UI")
    $row1.FontSize = 11.5
    $row1.Foreground = New-SolidBrush "#E4E4E7"
    $row1.Text = if ($h5Rst) { "5h : $h5Text  ($h5Rst)" } else { "5h : $h5Text" }
    $stack.Children.Add($row1) | Out-Null

    $row2 = New-Object System.Windows.Controls.TextBlock
    $row2.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas, Segoe UI")
    $row2.FontSize = 11.5
    $row2.Foreground = New-SolidBrush "#D4D4D8"
    $row2.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
    $row2.Text = if ($wkRst) { "週 : $wkText  ($wkRst)" } else { "週 : $wkText" }
    $stack.Children.Add($row2) | Out-Null

    $updStr = Format-UpdatedTime $script:LatestData.updatedAt
    $metaParts = @()
    if ($pdata.note) { $metaParts += [string]$pdata.note }
    if ($updStr) { $metaParts += "更新 $updStr" }
    if ($metaParts.Count -gt 0) {
        $note = New-Object System.Windows.Controls.TextBlock
        $note.FontSize = 10
        $note.Foreground = New-SolidBrush "#A1A1AA"
        $note.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
        $note.Text = ($metaParts -join "  |  ")
        $stack.Children.Add($note) | Out-Null
    }

    $border.Child = $stack
    return $border
}

function New-ProviderIcon([string]$id, [string]$brandHex, [double]$iconSize, [bool]$dimmed) {
    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 16
    $canvas.Height = 16

    $brush = New-SolidBrush $brandHex

    if ($id -eq "claude") {
        $p = New-Object System.Windows.Shapes.Path
        $p.Data = [System.Windows.Media.Geometry]::Parse("M 8,1.5 L 9.4,6.1 L 14,5.2 L 10.3,8.2 L 13.5,12.2 L 8.9,9.9 L 8,14.5 L 7.1,9.9 L 2.5,12.2 L 5.7,8.2 L 2,5.2 L 6.6,6.1 Z")
        $p.Fill = $brush
        $canvas.Children.Add($p) | Out-Null
    } elseif ($id -eq "chatgpt") {
        $ring = New-Object System.Windows.Shapes.Ellipse
        $ring.Width = 11
        $ring.Height = 11
        $ring.Stroke = $brush
        $ring.StrokeThickness = 1.7
        [System.Windows.Controls.Canvas]::SetLeft($ring, 2.5)
        [System.Windows.Controls.Canvas]::SetTop($ring, 2.5)
        $canvas.Children.Add($ring) | Out-Null

        $spokes = New-Object System.Windows.Shapes.Path
        $spokes.Data = [System.Windows.Media.Geometry]::Parse("M 8,2.8 L 8,13.2 M 3.5,5.4 L 12.5,10.6 M 12.5,5.4 L 3.5,10.6")
        $spokes.Stroke = $brush
        $spokes.StrokeThickness = 1.25
        $spokes.StrokeStartLineCap = "Round"
        $spokes.StrokeEndLineCap = "Round"
        $canvas.Children.Add($spokes) | Out-Null
    } else {
        $p = New-Object System.Windows.Shapes.Path
        $p.Data = [System.Windows.Media.Geometry]::Parse("M 8,1 C 8.6,5.2 10.8,7.4 15,8 C 10.8,8.6 8.6,10.8 8,15 C 7.4,10.8 5.2,8.6 1,8 C 5.2,7.4 7.4,5.2 8,1 Z")
        $p.Fill = $brush
        $canvas.Children.Add($p) | Out-Null
    }

    $vb = New-Object System.Windows.Controls.Viewbox
    $vb.Width = $iconSize
    $vb.Height = $iconSize
    $vb.Child = $canvas
    $vb.Opacity = if ($dimmed) { 0.38 } else { 0.96 }
    return $vb
}

function New-SplitRingControl([string]$id, [string]$name, [string]$brandHex, [object]$pdata) {
    $ringSize = 30.0
    $showLabel = $false
    switch ($script:Config.size) {
        "mini"    { $ringSize = 24.0; $showLabel = $false }
        "compact" { $ringSize = 30.0; $showLabel = $false }
        "normal"  { $ringSize = 34.0; $showLabel = $true }
    }

    $isConnected = ($pdata.status -eq "ok")
    $h5 = $pdata.h5Remaining
    $wk = $pdata.wkRemaining

    $outerStack = New-Object System.Windows.Controls.StackPanel
    $outerStack.Orientation = "Vertical"
    $outerStack.HorizontalAlignment = "Center"
    $outerStack.VerticalAlignment = "Center"
    $outerStack.Background = [System.Windows.Media.Brushes]::Transparent

    $grid = New-Object System.Windows.Controls.Grid
    $grid.Width = $ringSize
    $grid.Height = $ringSize

    $canvas = New-Object System.Windows.Controls.Canvas
    $canvas.Width = 36
    $canvas.Height = 36

    $cx = 18.0; $cy = 18.0; $r = 14.0
    $strokeW = 3.1
    $trackBrush = New-SolidBrush "#38A1A1AA"

    # Top track (5h)
    $topTrack = New-Object System.Windows.Shapes.Path
    $topTrack.Data = New-ArcGeometry $cx $cy $r -76.0 76.0 $true
    $topTrack.Stroke = $trackBrush
    $topTrack.StrokeThickness = $strokeW
    $topTrack.StrokeStartLineCap = "Round"
    $topTrack.StrokeEndLineCap = "Round"
    $canvas.Children.Add($topTrack) | Out-Null

    # Bottom track (Weekly)
    $botTrack = New-Object System.Windows.Shapes.Path
    $botTrack.Data = New-ArcGeometry $cx $cy $r 256.0 104.0 $false
    $botTrack.Stroke = $trackBrush
    $botTrack.StrokeThickness = $strokeW
    $botTrack.StrokeStartLineCap = "Round"
    $botTrack.StrokeEndLineCap = "Round"
    $canvas.Children.Add($botTrack) | Out-Null

    # Top fill (5h remaining)
    if ($null -ne $h5 -and [int]$h5 -gt 0) {
        $span = [Math]::Max(2.0, 152.0 * ([double]$h5 / 100.0))
        $topFill = New-Object System.Windows.Shapes.Path
        $topFill.Data = New-ArcGeometry $cx $cy $r -76.0 (-76.0 + $span) $true
        $topFill.Stroke = Get-MetricBrush $h5 $brandHex
        $topFill.StrokeThickness = $strokeW
        $topFill.StrokeStartLineCap = "Round"
        $topFill.StrokeEndLineCap = "Round"
        $canvas.Children.Add($topFill) | Out-Null
    }

    # Bottom fill (Weekly remaining)
    if ($null -ne $wk -and [int]$wk -gt 0) {
        $span = [Math]::Max(2.0, 152.0 * ([double]$wk / 100.0))
        $botFill = New-Object System.Windows.Shapes.Path
        $botFill.Data = New-ArcGeometry $cx $cy $r 256.0 (256.0 - $span) $false
        $botFill.Stroke = Get-MetricBrush $wk $brandHex
        $botFill.StrokeThickness = $strokeW
        $botFill.StrokeStartLineCap = "Round"
        $botFill.StrokeEndLineCap = "Round"
        $canvas.Children.Add($botFill) | Out-Null
    }

    $vb = New-Object System.Windows.Controls.Viewbox
    $vb.Width = $ringSize
    $vb.Height = $ringSize
    $vb.Child = $canvas
    $grid.Children.Add($vb) | Out-Null

    $icon = New-ProviderIcon $id $brandHex ($ringSize * 0.36) (-not $isConnected)
    $icon.HorizontalAlignment = "Center"
    $icon.VerticalAlignment = "Center"
    $grid.Children.Add($icon) | Out-Null

    $outerStack.Children.Add($grid) | Out-Null

    if ($showLabel) {
        $h5s = if ($null -ne $h5) { "$h5" } else { "--" }
        $wks = if ($null -ne $wk) { "$wk" } else { "--" }
        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = "$h5s/$wks"
        $lbl.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
        $lbl.FontSize = 9.5
        $lbl.Foreground = if ($isConnected) { New-SolidBrush "#A1A1AA" } else { New-SolidBrush "#52525B" }
        $lbl.HorizontalAlignment = "Center"
        $lbl.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
        $outerStack.Children.Add($lbl) | Out-Null
    }

    $tt = New-Object System.Windows.Controls.ToolTip
    $tt.Background = [System.Windows.Media.Brushes]::Transparent
    $tt.BorderThickness = New-Object System.Windows.Thickness(0)
    $tt.Padding = New-Object System.Windows.Thickness(0)
    $tt.HasDropShadow = $true
    $tt.Content = Build-TooltipContent $name $brandHex $pdata
    [System.Windows.Controls.ToolTipService]::SetInitialShowDelay($outerStack, 100)
    [System.Windows.Controls.ToolTipService]::SetShowDuration($outerStack, 15000)
    $outerStack.ToolTip = $tt

    return $outerStack
}

# Build main frameless window
$script:Window = New-Object System.Windows.Window
$script:Window.Title = "T3 Quota HUD"
$script:Window.WindowStyle = "None"
$script:Window.AllowsTransparency = $true
$script:Window.Background = [System.Windows.Media.Brushes]::Transparent
$script:Window.ResizeMode = "NoResize"
$script:Window.SizeToContent = "WidthAndHeight"
$script:Window.ShowInTaskbar = $false
$script:Window.Topmost = $script:Config.topmost
$script:Window.Opacity = $script:Config.opacity

$script:PillBorder = New-Object System.Windows.Controls.Border
$script:PillBorder.Background = New-SolidBrush "#EB141418"
$script:PillBorder.BorderBrush = New-SolidBrush "#30FFFFFF"
$script:PillBorder.BorderThickness = New-Object System.Windows.Thickness(1)
$script:PillBorder.CornerRadius = New-Object System.Windows.CornerRadius(18)
$script:PillBorder.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
$script:PillBorder.Margin = New-Object System.Windows.Thickness(6)
$script:PillBorder.Cursor = [System.Windows.Input.Cursors]::SizeAll

$shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
$shadow.Color = [System.Windows.Media.Colors]::Black
$shadow.BlurRadius = 10
$shadow.ShadowDepth = 2
$shadow.Opacity = 0.45
$script:PillBorder.Effect = $shadow

$script:RowPanel = New-Object System.Windows.Controls.StackPanel
$script:RowPanel.Orientation = "Horizontal"
$script:RowPanel.VerticalAlignment = "Center"

$script:PillBorder.Child = $script:RowPanel
$script:Window.Content = $script:PillBorder

$script:LatestData = $null
$script:ActiveProc = $null
$script:ActiveReadTask = $null
$script:ActiveProcStart = $null

function Render-Hud {
    if ($null -eq $script:LatestData) { return }

    switch ($script:Config.size) {
        "mini" {
            $script:PillBorder.CornerRadius = New-Object System.Windows.CornerRadius(14)
            $script:PillBorder.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
            $gap = 7
        }
        "compact" {
            $script:PillBorder.CornerRadius = New-Object System.Windows.CornerRadius(18)
            $script:PillBorder.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
            $gap = 10
        }
        default {
            $script:PillBorder.CornerRadius = New-Object System.Windows.CornerRadius(16)
            $script:PillBorder.Padding = New-Object System.Windows.Thickness(12, 6, 12, 6)
            $gap = 12
        }
    }

    $script:RowPanel.Children.Clear()
    $providers = @(
        @{ id = "claude";  name = "Claude";           brand = "#D97757"; data = $script:LatestData.providers.claude }
        @{ id = "chatgpt"; name = "ChatGPT (Codex)";  brand = "#10A37F"; data = $script:LatestData.providers.chatgpt }
        @{ id = "gemini";  name = "Gemini (AGY)";     brand = "#4F8FF7"; data = $script:LatestData.providers.gemini }
    )

    for ($i = 0; $i -lt $providers.Count; $i++) {
        $p = $providers[$i]
        $ctrl = New-SplitRingControl $p.id $p.name $p.brand $p.data
        if ($i -gt 0) {
            $ctrl.Margin = New-Object System.Windows.Thickness($gap, 0, 0, 0)
        }
        $script:RowPanel.Children.Add($ctrl) | Out-Null
    }
}

# Non-blocking async fetch so WPF UI stays 100% responsive
function Start-AsyncRefresh {
    if ($null -ne $script:ActiveProc) { return }

    $argsList = @("`"$script:FetcherScript`"")
    if ($script:Config.demoMode) {
        $argsList += "--demo"
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:PythonExe
    $psi.Arguments = ($argsList -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables["PYTHONUTF8"] = "1"

    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $proc.Start() | Out-Null
        $script:ActiveProc = $proc
        $script:ActiveReadTask = $proc.StandardOutput.ReadToEndAsync()
        $script:ActiveProcStart = [DateTime]::UtcNow
        $script:PollTimer.Start()
    } catch {
        $script:ActiveProc = $null
        $script:ActiveReadTask = $null
    }
}

# Poll async process completion every 250ms on UI thread
$script:PollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$script:PollTimer.Add_Tick({
    if ($null -eq $script:ActiveProc) {
        $script:PollTimer.Stop()
        return
    }
    $elapsed = ([DateTime]::UtcNow - $script:ActiveProcStart).TotalSeconds
    if ($elapsed -gt 25) {
        try { $script:ActiveProc.Kill() } catch {}
        $script:ActiveProc = $null
        $script:ActiveReadTask = $null
        $script:PollTimer.Stop()
        return
    }
    if ($script:ActiveProc.HasExited -and $script:ActiveReadTask.IsCompleted) {
        try {
            $raw = $script:ActiveReadTask.Result
            if ($raw) {
                $parsed = $raw | ConvertFrom-Json
                if ($null -ne $parsed -and $null -ne $parsed.providers) {
                    $script:LatestData = $parsed
                    Render-Hud
                }
            }
        } catch {}
        try { $script:ActiveProc.Dispose() } catch {}
        $script:ActiveProc = $null
        $script:ActiveReadTask = $null
        $script:PollTimer.Stop()
    }
})

# Main auto-refresh timer
$script:RefreshTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:RefreshTimer.Add_Tick({ Start-AsyncRefresh })

function Apply-RefreshInterval {
    $script:RefreshTimer.Stop()
    if ($script:Config.refreshSeconds -gt 0) {
        $script:RefreshTimer.Interval = [TimeSpan]::FromSeconds($script:Config.refreshSeconds)
        $script:RefreshTimer.Start()
    }
}

# Load cached snapshot immediately if available so the pill renders on frame 1
if (-not $script:Config.demoMode -and (Test-Path $script:SnapshotPath)) {
    try {
        $script:LatestData = Get-Content -Path $script:SnapshotPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Render-Hud
    } catch {}
}
if ($null -eq $script:LatestData) {
    $placeholder = [PSCustomObject]@{
        status = "unconfigured"; h5Remaining = $null; h5ResetsAt = $null; h5ResetText = $null
        wkRemaining = $null; wkResetsAt = $null; wkResetText = $null; note = "取得中..."
    }
    $script:LatestData = [PSCustomObject]@{
        updatedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        demo = $false
        providers = [PSCustomObject]@{ claude = $placeholder; chatgpt = $placeholder; gemini = $placeholder }
    }
    Render-Hud
}

# Build Context Menu (WPF)
function Build-ContextMenu {
    $cm = New-Object System.Windows.Controls.ContextMenu

    $addItem = {
        param($header, $isChecked, $onClick)
        $mi = New-Object System.Windows.Controls.MenuItem
        $mi.Header = $header
        if ($null -ne $isChecked) {
            $mi.IsCheckable = $true
            $mi.IsChecked = [bool]$isChecked
        }
        $mi.Add_Click($onClick)
        return $mi
    }

    $cm.Items.Add((& $addItem "今すぐ更新 (3社ライブ取得)" $null { Start-AsyncRefresh })) | Out-Null

    # Auto-refresh interval submenu
    $intMenu = New-Object System.Windows.Controls.MenuItem
    $intMenu.Header = "自動更新ループ"
    foreach ($opt in @(
        @{ label = "1分ごと";        sec = 60 }
        @{ label = "2分ごと (標準)"; sec = 120 }
        @{ label = "5分ごと";        sec = 300 }
        @{ label = "手動のみ";       sec = 0 }
    )) {
        $sCopy = $opt.sec
        $intMenu.Items.Add((& $addItem $opt.label ($script:Config.refreshSeconds -eq $sCopy) {
            $script:Config.refreshSeconds = $sCopy
            Save-HudConfig
            Apply-RefreshInterval
        }.GetNewClosure())) | Out-Null
    }
    $cm.Items.Add($intMenu) | Out-Null
    $cm.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null

    # Size submenu
    $sizeMenu = New-Object System.Windows.Controls.MenuItem
    $sizeMenu.Header = "サイズ"
    $sizeMenu.Items.Add((& $addItem "極小 (Mini)" ($script:Config.size -eq "mini") { $script:Config.size = "mini"; Save-HudConfig; Render-Hud })) | Out-Null
    $sizeMenu.Items.Add((& $addItem "標準コンパクト (Compact)" ($script:Config.size -eq "compact") { $script:Config.size = "compact"; Save-HudConfig; Render-Hud })) | Out-Null
    $sizeMenu.Items.Add((& $addItem "数値付き (Normal)" ($script:Config.size -eq "normal") { $script:Config.size = "normal"; Save-HudConfig; Render-Hud })) | Out-Null
    $cm.Items.Add($sizeMenu) | Out-Null

    # Color submenu
    $colorMenu = New-Object System.Windows.Controls.MenuItem
    $colorMenu.Header = "配色"
    $colorMenu.Items.Add((& $addItem "ブランド色 (残20%以下で赤)" ($script:Config.colorMode -eq "brand") { $script:Config.colorMode = "brand"; Save-HudConfig; Render-Hud })) | Out-Null
    $colorMenu.Items.Add((& $addItem "残量アラート色 (緑/黄/赤)" ($script:Config.colorMode -eq "status") { $script:Config.colorMode = "status"; Save-HudConfig; Render-Hud })) | Out-Null
    $cm.Items.Add($colorMenu) | Out-Null

    # Opacity submenu
    $opMenu = New-Object System.Windows.Controls.MenuItem
    $opMenu.Header = "不透明度"
    foreach ($val in @(1.0, 0.94, 0.80, 0.65)) {
        $pctLabel = "$([int]($val * 100))%"
        $vCopy = $val
        $opMenu.Items.Add((& $addItem $pctLabel ([Math]::Abs($script:Config.opacity - $vCopy) -lt 0.03) {
            $script:Config.opacity = $vCopy
            $script:Window.Opacity = $vCopy
            Save-HudConfig
        }.GetNewClosure())) | Out-Null
    }
    $cm.Items.Add($opMenu) | Out-Null

    $cm.Items.Add((& $addItem "デモ表示 (3社サンプル確認)" $script:Config.demoMode {
        $script:Config.demoMode = -not $script:Config.demoMode
        Save-HudConfig
        Start-AsyncRefresh
    })) | Out-Null

    $cm.Items.Add((& $addItem "常に最前面 (Topmost)" $script:Config.topmost {
        $script:Config.topmost = -not $script:Config.topmost
        $script:Window.Topmost = $script:Config.topmost
        Save-HudConfig
    })) | Out-Null

    $cm.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null

    if ($script:LatestData -and $script:LatestData.providers.gemini -and (-not $script:LatestData.providers.gemini.agyInstalled)) {
        $cm.Items.Add((& $addItem "Gemini用 agy CLI 導入コマンドをコピー" $null {
            [System.Windows.Clipboard]::SetText("irm https://antigravity.google/cli/install.ps1 | iex")
            if ($script:TrayIcon) {
                $script:TrayIcon.ShowBalloonTip(3000, "T3 Quota HUD", "PowerShell用インストールコマンドをコピーしました。導入後 agy でログインすると自動取得されます。", [System.Windows.Forms.ToolTipIcon]::Info)
            }
        })) | Out-Null
    }

    $cm.Items.Add((& $addItem "キャッシュフォルダを開く" $null { Start-Process explorer.exe $script:DataDir })) | Out-Null
    $cm.Items.Add((& $addItem "位置を右下にリセット" $null {
        $wa = [System.Windows.SystemParameters]::WorkArea
        $script:Window.Left = $wa.Right - $script:Window.ActualWidth - 12
        $script:Window.Top  = $wa.Bottom - $script:Window.ActualHeight - 10
        $script:Config.left = $script:Window.Left
        $script:Config.top  = $script:Window.Top
        Save-HudConfig
    })) | Out-Null
    $cm.Items.Add((& $addItem "終了" $null { $script:Window.Close() })) | Out-Null

    return $cm
}

function Clamp-WindowOnScreen([bool]$forceBottomRight = $false) {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $w = if ($script:Window.ActualWidth -gt 20) { $script:Window.ActualWidth } else { 145 }
    $h = if ($script:Window.ActualHeight -gt 20) { $script:Window.ActualHeight } else { 52 }

    if ($forceBottomRight -or $null -eq $script:Config.left -or $null -eq $script:Config.top) {
        $script:Window.Left = $wa.Right - $w - 14
        $script:Window.Top  = $wa.Bottom - $h - 10
    } else {
        # Ensure window stays visible within WorkArea (never buried under taskbar)
        $vsLeft   = [System.Windows.SystemParameters]::VirtualScreenLeft
        $vsTop    = [System.Windows.SystemParameters]::VirtualScreenTop
        $vsRight  = $vsLeft + [System.Windows.SystemParameters]::VirtualScreenWidth
        $maxTop   = [Math]::Max($wa.Bottom - $h - 4, $vsTop)

        $l = [Math]::Max($vsLeft + 4, [Math]::Min($script:Config.left, $vsRight - $w - 4))
        $t = [Math]::Max($vsTop + 4,  [Math]::Min($script:Config.top,  $maxTop))
        $script:Window.Left = $l
        $script:Window.Top  = $t
    }
    $script:Config.left = $script:Window.Left
    $script:Config.top  = $script:Window.Top
}

# Mouse drag & right-click menu
$script:PillBorder.Add_MouseLeftButtonDown({
    param($s, $e)
    try {
        $script:Window.DragMove()
        $script:Config.left = $script:Window.Left
        $script:Config.top  = $script:Window.Top
        Clamp-WindowOnScreen $false
        Save-HudConfig
    } catch {}
})

$script:PillBorder.Add_MouseRightButtonUp({
    param($s, $e)
    $cm = Build-ContextMenu
    $cm.PlacementTarget = $script:PillBorder
    $cm.IsOpen = $true
    $e.Handled = $true
})

# System Tray icon
$script:TrayIcon = New-Object System.Windows.Forms.NotifyIcon
$bmp = New-Object System.Drawing.Bitmap(16, 16)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.Clear([System.Drawing.Color]::Transparent)
$pen1 = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 79, 143, 247), 2.4)
$pen2 = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 16, 163, 127), 2.4)
$g.DrawArc($pen1, 2, 2, 12, 12, 200, 140)
$g.DrawArc($pen2, 2, 2, 12, 12, 20, 140)
$g.Dispose(); $pen1.Dispose(); $pen2.Dispose()
$script:TrayIcon.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
$script:TrayIcon.Text = "T3 Quota HUD (Claude / ChatGPT / Gemini)"
$script:TrayIcon.Visible = $true

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$trayMenu.Items.Add("右下に呼び戻す (位置リセット)", $null, {
    $script:Window.Show()
    $script:Window.Topmost = $true
    Clamp-WindowOnScreen $true
    Save-HudConfig
    $script:Window.Activate()
}) | Out-Null
$trayMenu.Items.Add("表示 / 非表示", $null, {
    if ($script:Window.IsVisible) { $script:Window.Hide() } else { $script:Window.Show(); $script:Window.Activate() }
}) | Out-Null
$trayMenu.Items.Add("今すぐ更新", $null, { Start-AsyncRefresh }) | Out-Null
$trayMenu.Items.Add("終了", $null, { $script:Window.Close() }) | Out-Null
$script:TrayIcon.ContextMenuStrip = $trayMenu
$script:TrayIcon.Add_DoubleClick({
    if ($script:Window.IsVisible) {
        $script:Window.Hide()
    } else {
        $script:Window.Show()
        Clamp-WindowOnScreen $false
        $script:Window.Activate()
    }
})

# Wake watcher: if user double-clicks Desktop icon while already running, bring HUD back & snap on-screen!
$script:WakeTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:WakeTimer.Interval = [TimeSpan]::FromMilliseconds(350)
$script:WakeTimer.Add_Tick({
    try {
        if ($script:WakeEvent.WaitOne(0)) {
            $script:Window.Show()
            $script:Window.Topmost = $true
            Clamp-WindowOnScreen $true
            Save-HudConfig
            $script:Window.Activate()
            Start-AsyncRefresh
        }
    } catch {}
})

# Initial positioning after layout
$script:Window.Add_Loaded({
    Clamp-WindowOnScreen $false
    Save-HudConfig
    $script:WakeTimer.Start()
    Start-AsyncRefresh
    Apply-RefreshInterval
})

$script:Window.Add_Closed({
    $script:WakeTimer.Stop()
    $script:RefreshTimer.Stop()
    $script:PollTimer.Stop()
    if ($null -ne $script:ActiveProc) {
        try { if (-not $script:ActiveProc.HasExited) { $script:ActiveProc.Kill() } } catch {}
    }
    if ($script:TrayIcon) {
        $script:TrayIcon.Visible = $false
        $script:TrayIcon.Dispose()
    }
    try { $script:WakeEvent.Dispose() } catch {}
    try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch {}
})

$script:Window.ShowDialog() | Out-Null
