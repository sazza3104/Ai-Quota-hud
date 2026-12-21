# Creates a Desktop shortcut ("T3 Quota HUD.lnk") pointing to Launch-HUD.vbs in this folder.
$ErrorActionPreference = 'Stop'

$dir = $PSScriptRoot
$vbsPath = Join-Path $dir 'Launch-HUD.vbs'
$icoPath = Join-Path $dir 't3-quota-hud.ico'

if (-not (Test-Path $icoPath)) {
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::FromArgb(255, 20, 20, 24))
    $p1 = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 79, 143, 247), 3.6)
    $p2 = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 16, 163, 127), 3.6)
    $p1.StartCap = 'Round'; $p1.EndCap = 'Round'
    $p2.StartCap = 'Round'; $p2.EndCap = 'Round'
    $g.DrawArc($p1, 5, 5, 22, 22, 200, 140)
    $g.DrawArc($p2, 5, 5, 22, 22, 20, 140)
    $br = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 217, 119, 87))
    $g.FillEllipse($br, 13, 13, 6, 6)
    $g.Dispose(); $p1.Dispose(); $p2.Dispose(); $br.Dispose()
    $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    $fs = New-Object System.IO.FileStream($icoPath, [System.IO.FileMode]::Create)
    $icon.Save($fs)
    $fs.Close(); $icon.Dispose(); $bmp.Dispose()
}

$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'T3 Quota HUD.lnk'
$wsh = New-Object -ComObject WScript.Shell
$sc = $wsh.CreateShortcut($lnkPath)
$sc.TargetPath = "$env:SystemRoot\System32\wscript.exe"
$sc.Arguments = "`"$vbsPath`""
$sc.WorkingDirectory = $dir
$sc.IconLocation = "$icoPath,0"
$sc.Description = "T3 Quota HUD (Claude / ChatGPT / Gemini)"
$sc.Save()

Write-Host "Desktop shortcut created: $lnkPath"
