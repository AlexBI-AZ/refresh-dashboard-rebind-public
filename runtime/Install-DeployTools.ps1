# Sets up what the Deploy tab needs, for the current Windows user only: a Python 3.9 to 3.14
# when none is installed (winget, then the python.org installer) and the environment
# %LOCALAPPDATA%\PowerBIControlPanel\deploy-venv with the fabric-cicd version from
# runtime\deploy-requirements.txt. No admin rights. Safe to run again. setup.bat runs the same
# steps; this script is for setting up Deploy alone.
#
#   powershell -ExecutionPolicy Bypass -File runtime\Install-DeployTools.ps1
#   ... -CheckOnly   reports what is there and changes nothing
#
# Refresh, Partition Refresh and Rebind do not need Python.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.
param([switch]$CheckOnly)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "deploy-tools.ps1")

if ($CheckOnly) {
    $info = Get-DeployPythonInfo
    if ($info.available) {
        Write-Host "Ready: Python $($info.pythonVersion) ($($info.source)) has fabric-cicd $($info.fabricCicdVersion)." -ForegroundColor Green
        if ($info.warning) { Write-Host $info.warning -ForegroundColor Yellow }
        exit 0
    }
    Write-Host "Not ready: $($info.error)" -ForegroundColor Yellow
    Write-Host "Run this script without -CheckOnly to set it up." -ForegroundColor Gray
    exit 2
}

$change = {
    param([string]$Description, [scriptblock]$Action)
    Write-Host ($Description.Substring(0, 1).ToUpperInvariant() + $Description.Substring(1) + "...") -ForegroundColor Cyan
    & $Action
}
$note = { param([string]$Text) Write-Host $Text -ForegroundColor Yellow }

$result = Invoke-DeployToolsInstall -Change $change -Note $note
switch ($result.Status) {
    "OK" { Write-Host "Ready: $($result.Message). If the Control Panel is open, click Check again on the Deploy tab." -ForegroundColor Green; exit 0 }
    "WARN" { Write-Host "Ready with a note: $($result.Message)" -ForegroundColor Yellow; exit 0 }
    default { Write-Host $result.Message -ForegroundColor Red; exit 1 }
}
