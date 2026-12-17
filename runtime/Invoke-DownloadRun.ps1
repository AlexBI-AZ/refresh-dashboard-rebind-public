# Runs one Download PBIP in its own process. server.ps1 starts it hidden through
# powershell.exe; the logic lives in pbip-download.ps1. The Fabric token arrives only in
# this process's environment and is removed from it at once. Exit codes: 0 finished (the
# status file says whether it succeeded), 1 unexpected error, 3 another download holds
# the lock.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.
param(
    [Parameter(Mandatory = $true)][string]$OperationId,
    [Parameter(Mandatory = $true)][string]$PayloadPath,
    [Parameter(Mandatory = $true)][string]$StatusFile,
    [Parameter(Mandatory = $true)][string]$LockFile,
    [string]$ErrorLogPath = ""
)

$ErrorActionPreference = "Stop"
$token = [Environment]::GetEnvironmentVariable("POWERBI_DOWNLOAD_FABRIC_TOKEN", "Process")
[Environment]::SetEnvironmentVariable("POWERBI_DOWNLOAD_FABRIC_TOKEN", $null, "Process")

. ([System.IO.Path]::Combine($PSScriptRoot, "pbip-download.ps1"))
exit (Invoke-PbipDownloadWorker -OperationId $OperationId -PayloadPath $PayloadPath -StatusFile $StatusFile -LockFile $LockFile -ErrorLogPath $ErrorLogPath -Token $token)
