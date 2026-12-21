# Safely registers Claude Code's official statusLine bridge in ~/.claude/settings.json
# Creates a timestamped backup before modifying anything.
$ErrorActionPreference = 'Stop'

$settingsPath = Join-Path $env:USERPROFILE '.claude\settings.json'
$bridgePath = Join-Path $PSScriptRoot 'claude_statusline_bridge.py'
$pythonCmd = (Get-Command python -ErrorAction Stop).Source

if (-not (Test-Path $settingsPath)) {
    Write-Host "Creating new $settingsPath"
    $settings = @{}
} else {
    $backupPath = "$settingsPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -Path $settingsPath -Destination $backupPath -Force
    Write-Host "Backup saved: $backupPath"
    $settings = Get-Content -Path $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

$cmdStr = "`"$pythonCmd`" `"$bridgePath`""
$statusLineObj = [PSCustomObject]@{
    type    = 'command'
    command = $cmdStr
}

if ($settings -is [hashtable]) {
    $settings['statusLine'] = $statusLineObj
} else {
    $settings | Add-Member -NotePropertyName 'statusLine' -NotePropertyValue $statusLineObj -Force
}

$jsonOut = $settings | ConvertTo-Json -Depth 16
[System.IO.File]::WriteAllText($settingsPath, $jsonOut, [System.Text.UTF8Encoding]::new($false))
Write-Host "Registered Claude Code statusLine bridge successfully!"
Write-Host "Command: $cmdStr"
