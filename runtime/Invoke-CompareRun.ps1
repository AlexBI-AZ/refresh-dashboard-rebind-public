# Runs one Compare in its own process. server.ps1 starts it hidden through powershell.exe;
# the logic lives in definition-compare.ps1. The Fabric and Power BI tokens arrive only in
# this process's environment and are removed from it at once. Exit codes: 0 finished (the
# status file says whether it succeeded), 1 unexpected error, 3 another comparison holds
# the lock.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.
param(
    [Parameter(Mandatory = $true)][string]$OperationId,
    [Parameter(Mandatory = $true)][string]$PayloadPath,
    [Parameter(Mandatory = $true)][string]$StatusFile,
    [Parameter(Mandatory = $true)][string]$ResultFile,
    [Parameter(Mandatory = $true)][string]$LockFile,
    [string]$ErrorLogPath = "",
    [string]$WorkRoot = ""
)

$ErrorActionPreference = "Stop"
$fabricToken = [Environment]::GetEnvironmentVariable("POWERBI_COMPARE_FABRIC_TOKEN", "Process")
$powerBiToken = [Environment]::GetEnvironmentVariable("POWERBI_COMPARE_POWERBI_TOKEN", "Process")
[Environment]::SetEnvironmentVariable("POWERBI_COMPARE_FABRIC_TOKEN", $null, "Process")
[Environment]::SetEnvironmentVariable("POWERBI_COMPARE_POWERBI_TOKEN", $null, "Process")

. ([System.IO.Path]::Combine($PSScriptRoot, "definition-compare.ps1"))
exit (Invoke-CompareWorker -OperationId $OperationId -PayloadPath $PayloadPath -StatusFile $StatusFile -ResultFile $ResultFile -LockFile $LockFile -ErrorLogPath $ErrorLogPath -WorkRoot $WorkRoot -FabricToken $fabricToken -PowerBiToken $powerBiToken)
