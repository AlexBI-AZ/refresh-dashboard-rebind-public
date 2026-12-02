# Runs one Deploy (or Check) in its own process. server.ps1 starts it hidden through
# powershell.exe; the logic lives in deploy-core.ps1. The Fabric token arrives only in this
# process's environment and is removed from it at once. Exit codes: 0 finished (the status
# file says whether it passed), 1 unexpected error, 3 another deployment holds the lock.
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
$token = [Environment]::GetEnvironmentVariable("POWERBI_DEPLOY_FABRIC_TOKEN", "Process")
$expiresText = [Environment]::GetEnvironmentVariable("POWERBI_DEPLOY_FABRIC_TOKEN_EXPIRES", "Process")
[Environment]::SetEnvironmentVariable("POWERBI_DEPLOY_FABRIC_TOKEN", $null, "Process")
[Environment]::SetEnvironmentVariable("POWERBI_DEPLOY_FABRIC_TOKEN_EXPIRES", $null, "Process")
$expiresOn = [long]0
[void][long]::TryParse([string]$expiresText, [ref]$expiresOn)

. ([System.IO.Path]::Combine($PSScriptRoot, "deploy-core.ps1"))
exit (Invoke-DeployWorker -OperationId $OperationId -PayloadPath $PayloadPath -StatusFile $StatusFile -LockFile $LockFile -ErrorLogPath $ErrorLogPath -Token $token -TokenExpiresOn $expiresOn)
