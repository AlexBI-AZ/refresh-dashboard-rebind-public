param(
    [int]$Port = 8765,
    [switch]$NoBrowser,
    [switch]$AppWindow
)

$ErrorActionPreference = "SilentlyContinue"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$profilesFile = Join-Path $scriptDir "profiles.json"
$htmlFile = Join-Path $scriptDir "index.html"
# The old server's single-run files, read only at startup (Initialize-RefreshRuns).
$legacyStatusFile = Join-Path $scriptDir "refresh-status.json"
$legacyWorkerFile = Join-Path $scriptDir "refresh-worker.json"
# One folder per refresh run, refresh-runs\<id>\, and the parsed runs (Get-RefreshRunStatus).
$refreshRunsDir = Join-Path $scriptDir "refresh-runs"
$refreshRunCache = @{}
$rebindStatusFile = Join-Path $scriptDir "rebind-status.json"
$rebindProfilesFile = Join-Path $scriptDir "rebind-profiles.json"
$partitionRefreshProfilesFile = Join-Path $scriptDir "partition-refresh-profiles.json"
$partitionRefreshStatusFile = Join-Path $scriptDir "partition-refresh-status.json"
$logsDir = Join-Path $scriptDir "logs"
. (Join-Path $scriptDir "partition-refresh.ps1")
$global:partitionSubmissionInProgress = $false

# Ensure logs directory exists
if (-not (Test-Path $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }

# ============================================================
# Optional authentication (Refresh only)
# ============================================================
$global:msalAvailable = $false
# Started from a PowerShell 7 shell (for example through Start-Process or a .bat file),
# Windows PowerShell inherits PowerShell 7's PSModulePath. That path misses the Windows
# PowerShell user module folder, where MSAL.PS is usually installed, and lists PowerShell 7's
# own copies of built-in modules, which break MSAL.PS's import. Rebuild it with the Windows
# PowerShell folders first and the PowerShell 7 folders removed; worker processes inherit it.
if ($PSVersionTable.PSEdition -ne 'Core') {
    $windowsPowerShellModuleDirs = @(
        (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Modules'),
        (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'),
        (Join-Path $PSHOME 'Modules')
    )
    $otherModuleDirs = @($env:PSModulePath -split ';' | Where-Object {
        $_ -and
        ($windowsPowerShellModuleDirs -notcontains $_.TrimEnd('\')) -and
        $_ -notmatch '\\PowerShell\\(Modules|7)' -and
        $_ -notmatch '\\Microsoft\.PowerShell_[^\\]+\\Modules'
    })
    $env:PSModulePath = (@($windowsPowerShellModuleDirs) + $otherModuleDirs) -join ';'
}
try {
    Import-Module MSAL.PS -Force -ErrorAction Stop
    $global:msalAvailable = $true
} catch {
    Write-Host "MSAL.PS is not installed. Rebind is ready; Refresh authentication is unavailable." -ForegroundColor Yellow
    Write-Host "For Refresh, install with: Install-Module -Name MSAL.PS -Scope CurrentUser -Force" -ForegroundColor Gray
}
# All Power BI sign-in goes through runtime\powerbi-auth.ps1, the same module the refresh
# worker renews its token with. A run uses the panel's sign-in method at launch for
# renewal and email, even if the panel switches methods later.
. (Join-Path $scriptDir "runtime\powerbi-auth.ps1")
# Pure refresh helpers; Get-Token reads a token's own expiry with Test-RefreshTokenNearExpiry.
. (Join-Path $scriptDir "runtime\refresh-core.ps1")
# Read-only lookups behind the Refresh tab's name pickers (workspaces, reports, semantic
# models, dataflows, lineage). Same engine as the runner; see Invoke-CatalogRequest.
. (Join-Path $scriptDir "runtime\refresh-catalog.ps1")
# Rebind: request and profile validation, the operation lock, Scan/Apply workers and
# their status. Each Scan or Apply runs runtime\Invoke-RebindRun.ps1 in its own process.
. (Join-Path $scriptDir "runtime\rebind-core.ps1")
$rebindPaths = @{
    StatusFile = $rebindStatusFile
    LockFile = Join-Path $scriptDir "rebind.lock"
    RunnerPath = Join-Path $scriptDir "runtime\Invoke-RebindRun.ps1"
    ErrorLogPath = Join-Path $logsDir "rebind-worker-errors.log"
}
# Deploy: publishes a local PBIP folder to a workspace with fabric-cicd (Python). Prepare
# runs here (read-only lookups); each Deploy or Check runs runtime\Invoke-DeployRun.ps1 in
# its own process, which copies the items, replaces the reviewed IDs in the copy and calls
# runtime\fabric_deploy.py. The project folder itself is never changed.
. (Join-Path $scriptDir "runtime\deploy-core.ps1")
. (Join-Path $scriptDir "runtime\deploy-promotion.ps1")
$deployProfilesFile = Join-Path $scriptDir "deploy-profiles.json"
$deployPaths = @{
    StatusFile = Join-Path $scriptDir "deploy-status.json"
    PromotionStatusFile = Join-Path $scriptDir "deploy-promotion-status.json"
    LockFile = Join-Path $scriptDir "deploy.lock"
    RunnerPath = Join-Path $scriptDir "runtime\Invoke-DeployRun.ps1"
    ErrorLogPath = Join-Path $logsDir "deploy-worker-errors.log"
    # Copies of the published items that a Deploy overwrites (Save-DeploySnapshot).
    SnapshotRoot = Join-Path $env:LOCALAPPDATA "PowerBIControlPanel\deploy-snapshots"
}
# Download PBIP: saves a published report or semantic model as a PBIP project. Each
# download runs runtime\Invoke-DownloadRun.ps1 in its own process with its own lock, so it
# never waits for a Deploy.
. (Join-Path $scriptDir "runtime\pbip-download.ps1")
$downloadPaths = @{
    StatusFile = Join-Path $scriptDir "download-status.json"
    LockFile = Join-Path $scriptDir "download.lock"
    RunnerPath = Join-Path $scriptDir "runtime\Invoke-DownloadRun.ps1"
    ErrorLogPath = Join-Path $logsDir "download-worker-errors.log"
}
# Compare: compares a report, semantic model or dataflow between two workspaces. Only reads
# from the service. Runs runtime\Invoke-CompareRun.ps1 in its own process with its own lock;
# the downloaded definitions go to a temporary folder that the worker deletes, and only the
# latest result is kept (compare-result.json, replaced by the next comparison).
. (Join-Path $scriptDir "runtime\definition-compare.ps1")
$comparePaths = @{
    StatusFile = Join-Path $scriptDir "compare-status.json"
    ResultFile = Join-Path $scriptDir "compare-result.json"
    LockFile = Join-Path $scriptDir "compare.lock"
    RunnerPath = Join-Path $scriptDir "runtime\Invoke-CompareRun.ps1"
    ErrorLogPath = Join-Path $logsDir "compare-worker-errors.log"
}
$global:deployPlan = $null
$global:deployPythonInfo = $null
$global:deployLookupCache = @{}
$global:catalogWorkspaceCache = $null
$global:cachedToken = $null
$global:cachedTokenAt = $null
$global:authContext = $null
$global:authMode = ""
$tokenRenewalAge = [TimeSpan]::FromMinutes(40)

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "  Power BI Dashboard Control Panel" -ForegroundColor Cyan
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Rebind starts without authentication. Authenticate from the Refresh tab only if needed." -ForegroundColor Green
Write-Host ""

# ============================================================
# Helpers
# ============================================================
function New-PanelAuthContext {
    param([string]$Mode)

    # The shared module resolves its mode from the environment when building the client.
    $previousMode = [Environment]::GetEnvironmentVariable("POWERBI_REFRESH_AUTH_MODE", "Process")
    try {
        [Environment]::SetEnvironmentVariable("POWERBI_REFRESH_AUTH_MODE", $Mode, "Process")
        New-PowerBiAuthContext
    } finally {
        [Environment]::SetEnvironmentVariable("POWERBI_REFRESH_AUTH_MODE", $previousMode, "Process")
    }
}

function Get-Token {
    param([switch]$Interactive, [switch]$DeviceCode)

    if (-not $global:msalAvailable) { throw "MSAL.PS not installed" }
    if ($DeviceCode) {
        $mode = "delegated"
    } else {
        if (-not $global:authMode) { $global:authMode = Get-PowerBiAuthMode }
        $mode = $global:authMode
    }
    $changingMode = $mode -ne $global:authMode
    if (-not $changingMode) {
        # The time the panel received a token says nothing about its age: a silent
        # sign-in may return one cached long ago. A token close to its own expiry is
        # neither reused nor handed to a refresh worker.
        if ($global:cachedToken -and $global:cachedTokenAt -and ((Get-Date) - $global:cachedTokenAt) -lt $tokenRenewalAge -and -not (Test-RefreshTokenNearExpiry $global:cachedToken)) {
            return $global:cachedToken
        }
        $global:cachedToken = $null
    }
    $authContext = $global:authContext
    if ($changingMode -or -not $authContext) {
        $authContext = New-PanelAuthContext -Mode $mode
        if (-not $changingMode) { $global:authContext = $authContext }
    }

    try {
        $token = Get-PowerBiAccessToken -Context $authContext
        if (Test-RefreshTokenNearExpiry $token) {
            # A silent request returns a cached token until shortly before it expires.
            # Ask for a fresh one; keep the current one if that fails.
            try { $token = Get-PowerBiAccessToken -Context $authContext -ForceRefresh } catch { }
        }
    } catch {
        if ($mode -ne "delegated") { throw }
        if (-not $Interactive) { throw "Not authenticated" }
        Write-Host ""
        Write-Host "Device-code sign-in for the Control Panel." -ForegroundColor Yellow
        Write-Host "Use the device URL and code shown below. Rebind itself never requires this step." -ForegroundColor Yellow
        if ($AppWindow) { Show-ServerConsole }
        $result = Get-MsalToken -PublicClientApplication $authContext.Client -Scopes $authContext.Scopes -DeviceCode -Timeout (New-TimeSpan -Minutes 10) -ErrorAction Stop
        $token = [string]$result.AccessToken
    }

    if ([string]::IsNullOrWhiteSpace($token)) { throw "Not authenticated" }
    if ($changingMode) {
        # A successful switch invalidates lookups and plans prepared under the earlier identity.
        $global:catalogWorkspaceCache = $null
        $global:deployPlan = $null
        $global:deployLookupCache.Clear()
        $script:promotionFabricAccess = $null
        $script:promotionPlan = $null
    }
    if ($Interactive) {
        Write-Host "Authenticated. Refresh is ready." -ForegroundColor Green
    }

    $global:authContext = $authContext
    $global:authMode = $mode
    $global:cachedToken = $token
    $global:cachedTokenAt = Get-Date
    return $token
}

function Serve-StaticFile($response, $filePath, $contentType) {
    if (Test-Path $filePath) {
        $content = [System.IO.File]::ReadAllText($filePath)
        $buf = [System.Text.Encoding]::UTF8.GetBytes($content)
        $response.ContentType = $contentType
        $response.ContentLength64 = $buf.Length
        $response.OutputStream.Write($buf, 0, $buf.Length)
    } else {
        $response.StatusCode = 404
    }
}

function Send-Json($response, $data) {
    $json = $data | ConvertTo-Json -Depth 10 -Compress
    $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
    $response.ContentType = "application/json; charset=utf-8"
    $response.ContentLength64 = $buf.Length
    $response.OutputStream.Write($buf, 0, $buf.Length)
}

function Get-RefreshProfileItems {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return }
    if ($Value -is [System.Array]) {
        foreach ($item in $Value) { Get-RefreshProfileItems $item }
        return
    }

    $propertyNames = @($Value.PSObject.Properties.Name)
    if ($propertyNames -contains "name") {
        Write-Output $Value
        return
    }
    if ($propertyNames -contains "value") {
        Get-RefreshProfileItems $Value.value
    }
}

function Get-UniqueRefreshProfiles {
    param([AllowNull()][object]$Value)

    $profilesByName = [ordered]@{}
    foreach ($profile in @(Get-RefreshProfileItems $Value)) {
        $profileName = ([string]$profile.name).Trim()
        if (-not $profileName) { continue }
        $profilesByName[$profileName.ToLowerInvariant()] = $profile
    }
    return @($profilesByName.Values)
}

function ConvertTo-JsonArray {
    param([AllowNull()][object[]]$Items)

    $serializedItems = @()
    foreach ($item in @($Items)) {
        if ($null -ne $item) { $serializedItems += ($item | ConvertTo-Json -Depth 10 -Compress) }
    }
    return "[" + ($serializedItems -join ",") + "]"
}

function Get-NormalizedRecipients {
    param([AllowNull()][object]$Value)

    $candidates = @()
    foreach ($part in @($Value)) {
        if ($null -ne $part) { $candidates += @([string]$part -split '[,;]') }
    }

    $seen = @{}
    $recipients = @()
    foreach ($candidate in $candidates) {
        $addressText = ([string]$candidate).Trim()
        if (-not $addressText) { continue }
        try {
            $address = New-Object System.Net.Mail.MailAddress($addressText)
            if ($address.Address -ine $addressText) { throw "Display names are not supported" }
        } catch {
            return [pscustomobject]@{ Ok = $false; Error = "Invalid email address: $addressText"; Recipients = @() }
        }
        $key = $address.Address.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $recipients += $address.Address
        }
    }

    return [pscustomobject]@{ Ok = $true; Error = ""; Recipients = @($recipients) }
}

function Invoke-CatalogRequest {
    # The read-only catalog endpoints. Returns @{ Status; Body } so the route only sends
    # it. Every lookup is a GET against Power BI; nothing is started or changed.
    #   GET  /api/catalog/workspaces[?refresh=1]          workspaces (cached 5 minutes)
    #   GET  /api/catalog/items?workspaceId=<guid>        reports, semantic models, dataflows
    #   GET  /api/catalog/upstream?workspaceId=&datasetId= a model and its upstream dataflows
    #   POST /api/catalog/names {workspaceIds, dataflows, semanticModels}  names for saved IDs
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Method,
        [AllowNull()][object]$Query,
        [AllowNull()][object]$Body,
        [Parameter(Mandatory = $true)][string]$Token
    )

    $reply = { param([int]$Status, [hashtable]$Content) @{ Status = $Status; Body = $Content } }
    $routes = @{
        "/api/catalog/workspaces" = "GET"
        "/api/catalog/items" = "GET"
        "/api/catalog/upstream" = "GET"
        "/api/catalog/names" = "POST"
    }
    if (-not $routes.ContainsKey($Path)) { return & $reply 404 @{ ok = $false; error = "Unknown catalog request" } }
    if ($Method -ne $routes[$Path]) { return & $reply 405 @{ ok = $false; error = "Method not allowed" } }
    $workspaceId = if ($null -ne $Query) { ([string]$Query["workspaceId"]).Trim() } else { "" }
    $datasetId = if ($null -ne $Query) { ([string]$Query["datasetId"]).Trim() } else { "" }
    if ($Path -in @("/api/catalog/items", "/api/catalog/upstream") -and -not (Test-RefreshCatalogGuid $workspaceId)) {
        return & $reply 400 @{ ok = $false; error = "workspaceId must be a valid GUID" }
    }
    if ($Path -eq "/api/catalog/upstream" -and -not (Test-RefreshCatalogGuid $datasetId)) {
        return & $reply 400 @{ ok = $false; error = "datasetId must be a valid GUID" }
    }

    try {
        Initialize-RefreshCatalog -Token $Token
        switch ($Path) {
            "/api/catalog/workspaces" {
                $refresh = $null -ne $Query -and [string]$Query["refresh"] -eq "1"
                $cache = $global:catalogWorkspaceCache
                if ($refresh -or $null -eq $cache -or ((Get-Date) - $cache.At) -gt [TimeSpan]::FromMinutes(5)) {
                    $cache = @{ At = Get-Date; Items = @(Get-RefreshCatalogWorkspaces) }
                    $global:catalogWorkspaceCache = $cache
                }
                return & $reply 200 @{ ok = $true; workspaces = @($cache.Items); loadedAt = $cache.At.ToString("o") }
            }
            "/api/catalog/items" {
                $items = Get-RefreshCatalogWorkspaceItems -WorkspaceId $workspaceId
                return & $reply 200 @{ ok = $true; reports = @($items.reports); semanticModels = @($items.semanticModels); dataflows = @($items.dataflows); warnings = @($items.warnings) }
            }
            "/api/catalog/upstream" {
                $upstream = Get-RefreshCatalogUpstream -WorkspaceId $workspaceId -DatasetId $datasetId
                return & $reply 200 @{ ok = $true; model = $upstream.model; dataflows = @($upstream.dataflows); warnings = @($upstream.warnings) }
            }
            "/api/catalog/names" {
                $names = Resolve-RefreshCatalogNames -WorkspaceIds @($Body.workspaceIds) -Dataflows @($Body.dataflows) -SemanticModels @($Body.semanticModels)
                return & $reply 200 @{ ok = $true; workspaces = @($names.workspaces); dataflows = @($names.dataflows); semanticModels = @($names.semanticModels) }
            }
        }
    } catch {
        if (Test-RefreshAuthorizationError $_) { return & $reply 401 @{ ok = $false; error = "Power BI rejected the sign-in. Sign in again." } }
        return & $reply 502 @{ ok = $false; error = "Power BI lookup failed: $(Get-RefreshShortError $_)" }
    }
}

function Get-RefreshRequest {
    param($Body)

    # The dataflow workspace is needed only when dataflows are listed: a model-only run
    # (the Refresh tab's "Model only" box) sends none, and each semantic model carries
    # its own workspace. A workspace that is given must still be a valid GUID.
    $workspaceId = ([string]$Body.WorkspaceId).Trim()
    $workspaceGuid = [Guid]::Empty
    $workspaceValid = [Guid]::TryParse($workspaceId, [ref]$workspaceGuid)
    if (-not $workspaceValid -and $workspaceId) {
        return [pscustomobject]@{ Ok = $false; Error = "Workspace ID must be a valid GUID" }
    }
    if ($workspaceValid) { $workspaceId = $workspaceGuid.ToString() }

    $rawDataflows = if ($Body.DataflowIds) { @($Body.DataflowIds) } elseif ($Body.DataflowId) { @($Body.DataflowId) } else { @() }
    $dataflows = @()
    $seenDataflows = @{}
    foreach ($rawDataflow in $rawDataflows) {
        $dataflowId = ([string]$rawDataflow).Trim()
        $dataflowGuid = [Guid]::Empty
        if (-not [Guid]::TryParse($dataflowId, [ref]$dataflowGuid)) {
            return [pscustomobject]@{ Ok = $false; Error = "Every dataflow ID must be a valid GUID" }
        }
        $key = $dataflowGuid.ToString().ToLowerInvariant()
        if (-not $seenDataflows.ContainsKey($key)) {
            $seenDataflows[$key] = $true
            $dataflows += $dataflowGuid.ToString()
        }
    }
    if ($dataflows.Count -gt 0 -and -not $workspaceValid) {
        return [pscustomobject]@{ Ok = $false; Error = "Workspace ID must be a valid GUID when dataflows are listed" }
    }

    # Dataflows chosen by name can live in different workspaces, so they may also come as
    # Dataflows = [{WorkspaceId, DataflowId}]; an entry without a workspace uses the
    # request's. They travel to the runner as they are (Resolve-RefreshPlanByIds).
    $dataflowEntries = @()
    foreach ($rawEntry in @(@($Body.Dataflows) | Where-Object { $null -ne $_ })) {
        $entryWorkspaceId = if ($rawEntry.WorkspaceId) { ([string]$rawEntry.WorkspaceId).Trim() } else { $workspaceId }
        $entryWorkspaceGuid = [Guid]::Empty
        $entryDataflowGuid = [Guid]::Empty
        if (-not [Guid]::TryParse($entryWorkspaceId, [ref]$entryWorkspaceGuid) -or -not [Guid]::TryParse(([string]$rawEntry.DataflowId).Trim(), [ref]$entryDataflowGuid)) {
            return [pscustomobject]@{ Ok = $false; Error = "Every dataflow must have valid workspace and dataflow GUIDs" }
        }
        $key = ($entryWorkspaceGuid.ToString() + "|" + $entryDataflowGuid.ToString()).ToLowerInvariant()
        $legacyKey = $entryDataflowGuid.ToString().ToLowerInvariant()
        if ($seenDataflows.ContainsKey($key) -or ($entryWorkspaceGuid.ToString() -eq $workspaceId -and $seenDataflows.ContainsKey($legacyKey))) { continue }
        $seenDataflows[$key] = $true
        $dataflowEntries += [pscustomobject][ordered]@{ WorkspaceId = $entryWorkspaceGuid.ToString(); DataflowId = $entryDataflowGuid.ToString() }
    }

    $rawModels = if ($Body.SemanticModels) {
        @($Body.SemanticModels)
    } elseif ($Body.DatasetIds) {
        @($Body.DatasetIds | ForEach-Object { [pscustomobject]@{ WorkspaceId = $workspaceId; DatasetId = $_ } })
    } elseif ($Body.DatasetId) {
        @([pscustomobject]@{ WorkspaceId = $workspaceId; DatasetId = $Body.DatasetId })
    } else { @() }

    $models = @()
    $seenModels = @{}
    foreach ($rawModel in $rawModels) {
        $modelWorkspaceId = if ($rawModel.WorkspaceId) { ([string]$rawModel.WorkspaceId).Trim() } else { $workspaceId }
        $datasetId = if ($rawModel.DatasetId) { ([string]$rawModel.DatasetId).Trim() } else { ([string]$rawModel).Trim() }
        $modelWorkspaceGuid = [Guid]::Empty
        $datasetGuid = [Guid]::Empty
        if (-not [Guid]::TryParse($modelWorkspaceId, [ref]$modelWorkspaceGuid) -or -not [Guid]::TryParse($datasetId, [ref]$datasetGuid)) {
            return [pscustomobject]@{ Ok = $false; Error = "Every semantic model must have valid workspace and dataset GUIDs" }
        }
        $key = ($modelWorkspaceGuid.ToString() + "|" + $datasetGuid.ToString()).ToLowerInvariant()
        if (-not $seenModels.ContainsKey($key)) {
            $seenModels[$key] = $true
            $models += [pscustomobject][ordered]@{ WorkspaceId = $modelWorkspaceGuid.ToString(); DatasetId = $datasetGuid.ToString() }
        }
    }
    if ($models.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Error = "At least one semantic model is required" }
    }

    $recipientValue = if ($null -ne $Body.NotificationRecipients) { $Body.NotificationRecipients } else { $Body.NotifyEmails }
    $normalizedRecipients = Get-NormalizedRecipients $recipientValue
    if (-not $normalizedRecipients.Ok) {
        return [pscustomobject]@{ Ok = $false; Error = $normalizedRecipients.Error }
    }
    $baselineRunsBack = Get-RefreshBaselineRunsBack $Body.BaselineRunsBack
    if ($null -eq $baselineRunsBack) {
        return [pscustomobject]@{ Ok = $false; Error = "BaselineRunsBack must be 0, 1 or 2" }
    }

    return [pscustomobject]@{
        Ok = $true
        Error = ""
        WorkspaceId = $workspaceId
        DataflowIds = @($dataflows)
        Dataflows = @($dataflowEntries)
        SemanticModels = @($models)
        NotificationRecipients = @($normalizedRecipients.Recipients)
        EmailDryRun = ($Body.EmailDryRun -eq $true)
        BaselineRunsBack = $baselineRunsBack
    }
}

function Get-RefreshBaselineRunsBack {
    # What validation compares with: 0 (missing or empty too) = this run's pre-refresh
    # snapshot, 1 = the previous run, 2 = the run before it. $null for anything else.
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return 0 }
    $number = 0
    if (-not [int]::TryParse(([string]$Value).Trim(), [ref]$number)) { return $null }
    if ($number -lt 0 -or $number -gt 2) { return $null }
    return $number
}

function ConvertTo-RefreshProcessArgument {
    param([string]$Value)
    return '"' + $Value.Replace('"', '\"') + '"'
}

function New-RefreshRunnerStartInfo {
    # Process start settings for runtime\Invoke-RefreshRun.ps1, the refresh runner the
    # Claude skill uses too. The plan travels as base64 JSON; the token and its sign-in
    # mode travel only in the child's environment, never in its arguments or a file.
    # The child inherits this server's PSModulePath, so it finds MSAL.PS the same way.
    param(
        [Parameter(Mandatory = $true)][object]$RefreshRequest,
        [Parameter(Mandatory = $true)][string]$RunnerPath,
        [Parameter(Mandatory = $true)][string]$StatusFile,
        [Parameter(Mandatory = $true)][string]$ErrorLogPath,
        [AllowNull()][string]$Token,
        [AllowNull()][string]$AuthMode
    )

    $planObject = [ordered]@{
        WorkspaceId = [string]$RefreshRequest.WorkspaceId
        DataflowIds = @($RefreshRequest.DataflowIds)
        SemanticModels = @($RefreshRequest.SemanticModels)
    }
    # Dataflows with their own workspace go only when there are any, so a plan in the
    # original form stays byte-for-byte what it was.
    if (@($RefreshRequest.Dataflows).Count -gt 0) { $planObject.Dataflows = @($RefreshRequest.Dataflows) }
    $plan = $planObject | ConvertTo-Json -Depth 10 -Compress
    $planBase64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($plan))

    $arguments = @(
        "-NoProfile"
        "-ExecutionPolicy Bypass"
        "-WindowStyle Hidden"
        "-File $(ConvertTo-RefreshProcessArgument $RunnerPath)"
        "-PlanBase64 $planBase64"
        "-StatusFile $(ConvertTo-RefreshProcessArgument $StatusFile)"
        "-ErrorLogPath $(ConvertTo-RefreshProcessArgument $ErrorLogPath)"
        "-Confirmed"
    )
    # powershell.exe -File binds a list parameter only once, so recipients go as one value.
    $recipientList = @($RefreshRequest.NotificationRecipients | Where-Object { $_ }) -join ","
    if ($recipientList) { $arguments += "-Recipients $(ConvertTo-RefreshProcessArgument $recipientList)" }
    if ($RefreshRequest.EmailDryRun -eq $true) { $arguments += "-PreviewEmail" }
    if ([int]$RefreshRequest.BaselineRunsBack -gt 0) { $arguments += "-BaselineRunsBack $([int]$RefreshRequest.BaselineRunsBack)" }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = $arguments -join " "
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $psi.EnvironmentVariables["POWERBI_REFRESH_INITIAL_TOKEN"] = $Token
        $psi.EnvironmentVariables["POWERBI_REFRESH_INITIAL_TOKEN_MODE"] = [string]$AuthMode
        if ($AuthMode) { $psi.EnvironmentVariables["POWERBI_REFRESH_AUTH_MODE"] = $AuthMode }
    }
    return $psi
}

function Test-RefreshWorkerAlive {
    # True while the runner process recorded in the worker file still runs. A missing
    # or unreadable record counts as alive, so a refresh started before the record
    # existed is never declared dead; a recorded process that is gone (or whose start
    # time differs, because Windows reused its ID) means the worker died.
    param([string]$WorkerFile)

    if (-not (Test-Path -LiteralPath $WorkerFile)) { return $true }
    try { $worker = Get-Content -LiteralPath $WorkerFile -Raw | ConvertFrom-Json } catch { return $true }
    if ($null -eq $worker -or -not $worker.pid) { return $true }
    $process = Get-Process -Id ([int]$worker.pid) -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    try { return $process.StartTime.ToString("o") -eq [string]$worker.startTime } catch { return $true }
}

# ============================================================
# Refresh runs (several at once)
# ============================================================
# Each start gets a run folder refresh-runs\<id>\ holding status.json (the start object
# from the server, then only the runner writes it), worker.json (the run record, written
# only by the server) and errors.log (the runner's stop reason). These functions use only
# their parameters, so _refresh-runs-tests.ps1 can run them on their own.

function New-RefreshRunId {
    # yyyyMMdd-HHmmss plus 8 hex characters: sorts by creation time and differs from the
    # runner's own 32-character run folder names.
    return (Get-Date).ToString("yyyyMMdd-HHmmss") + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
}

function Test-RefreshRunId {
    # Every route checks a run ID with this before it builds a path from it, so "..\" and
    # similar input never reach the file system.
    param([AllowNull()][AllowEmptyString()][string]$Id)
    if ([string]::IsNullOrEmpty($Id)) { return $false }
    return [regex]::IsMatch($Id, '\A[0-9]{8}-[0-9]{6}-[0-9a-f]{8}\z')
}

function Get-RefreshRunName {
    # The card name from the start request: trimmed, without control characters, at most
    # 80 characters. It is shown in the panel only and never passed to the runner.
    param([AllowNull()]$Value)
    $name = if ($null -eq $Value) { "" } else { [string]$Value }
    $name = [regex]::Replace($name, '\p{Cc}', "").Trim()
    if ($name.Length -gt 80) {
        $cut = 80
        if ([char]::IsHighSurrogate($name[79])) { $cut = 79 }
        $name = $name.Substring(0, $cut).Trim()
    }
    if (-not $name) { $name = "Refresh run" }
    return $name
}

function Get-RefreshRequestKeys {
    # Conflict keys of a checked request (Get-RefreshRequest), lower case:
    # <workspaceId>|<dataflowId> for every dataflow and <workspaceId>|<datasetId> for
    # every semantic model.
    param([Parameter(Mandatory = $true)][object]$RefreshRequest)
    $dataflows = @()
    foreach ($dataflowId in @($RefreshRequest.DataflowIds | Where-Object { $_ })) {
        $dataflows += ([string]$RefreshRequest.WorkspaceId + "|" + [string]$dataflowId).ToLowerInvariant()
    }
    foreach ($entry in @($RefreshRequest.Dataflows | Where-Object { $_ })) {
        $dataflows += ([string]$entry.WorkspaceId + "|" + [string]$entry.DataflowId).ToLowerInvariant()
    }
    $models = @()
    foreach ($model in @($RefreshRequest.SemanticModels | Where-Object { $_ })) {
        $models += ([string]$model.WorkspaceId + "|" + [string]$model.DatasetId).ToLowerInvariant()
    }
    return [pscustomobject]@{ Dataflows = @($dataflows | Select-Object -Unique); Models = @($models | Select-Object -Unique) }
}

function Read-RefreshRunJson {
    # A run file as an object, or $null when it is missing, empty or not valid JSON (the
    # runner rewrites its status file in place, so a read can catch half a file).
    # ReadAllText honours the runner's byte order mark and reads UTF-8 otherwise;
    # Get-Content would read a file without a BOM as ANSI.
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        if (-not [System.IO.File]::Exists($Path)) { return $null }
        $text = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return ($text | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        return $null
    }
}

function Write-RefreshRunJson {
    # UTF-8 without a BOM through a temp file and a rename, so a reader never sees half a
    # file. Non-ASCII characters are written as \u escapes: Test-RefreshWorkerAlive reads
    # the run record with Get-Content, which decodes a file without a BOM as ANSI.
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][object]$Value)
    $json = $Value | ConvertTo-Json -Depth 10
    $json = [regex]::Replace($json, '[^\x00-\x7F]', { param($match) '\u{0:x4}' -f [int][char]$match.Value })
    $temp = $Path + ".tmp"
    [System.IO.File]::WriteAllText($temp, $json, (New-Object System.Text.UTF8Encoding $false))
    if ([System.IO.File]::Exists($Path)) {
        [System.IO.File]::Replace($temp, $Path, $null)
    } else {
        [System.IO.File]::Move($temp, $Path)
    }
}

function Test-RefreshRunLive {
    # A run is live while the worker process in its record exists with the recorded start
    # time. A missing, unreadable or pid-less record means not live: the server writes the
    # record in the same request that starts the process, so only a crash or a damaged
    # folder leaves none.
    param([Parameter(Mandatory = $true)][string]$RunFolder)
    $recordPath = Join-Path $RunFolder "worker.json"
    $record = Read-RefreshRunJson $recordPath
    if ($null -eq $record -or -not $record.pid) { return $false }
    return [bool](Test-RefreshWorkerAlive $recordPath)
}

function Get-RefreshRunFileStamp {
    # Last write time and length, so an unchanged run file is not read again.
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $info = New-Object System.IO.FileInfo $Path
        if (-not $info.Exists) { return "" }
        return [string]$info.LastWriteTimeUtc.Ticks + "|" + [string]$info.Length
    } catch {
        return ""
    }
}

function Get-RefreshRunStatus {
    # The effective status of one run, computed on read and never written: a status that
    # says running while the worker is gone is reported as failed, so the outcome survives
    # a page reload. $Cache keeps one entry per run ID: an unchanged status file is not read
    # again, an unreadable one keeps the last good copy, and a run once seen not live is
    # final, so its worker is not checked again (a process identity cannot come back).
    # Returns $null only when the status file is unreadable and nothing is cached.
    param([Parameter(Mandatory = $true)][string]$RunFolder, [hashtable]$Cache = @{})

    $runId = Split-Path -Leaf $RunFolder
    $entry = $Cache[$runId]
    if ($null -eq $entry) {
        $entry = @{ StatusStamp = ""; Status = $null; RecordStamp = ""; Record = $null; Live = $false; Final = $false }
        $Cache[$runId] = $entry
    }

    $recordPath = Join-Path $RunFolder "worker.json"
    $recordStamp = Get-RefreshRunFileStamp $recordPath
    if ($recordStamp -ne $entry.RecordStamp) {
        $entry.Record = Read-RefreshRunJson $recordPath
        $entry.RecordStamp = $recordStamp
    }

    $statusPath = Join-Path $RunFolder "status.json"
    $statusStamp = Get-RefreshRunFileStamp $statusPath
    $statusMissing = -not $statusStamp
    if ($statusMissing) {
        $entry.Status = $null
        $entry.StatusStamp = ""
    } elseif ($statusStamp -ne $entry.StatusStamp) {
        $parsed = Read-RefreshRunJson $statusPath
        # Half a file (the runner is writing it) keeps the last good copy and is read
        # again next time, because its stamp is not stored.
        if ($null -ne $parsed) {
            $entry.Status = $parsed
            $entry.StatusStamp = $statusStamp
        }
    }

    if (-not $entry.Final) {
        $entry.Live = Test-RefreshRunLive -RunFolder $RunFolder
        if (-not $entry.Live) { $entry.Final = $true }
    }

    if ($statusMissing) {
        $reason = if ($null -eq $entry.Record) { "Run record missing" } else { "Run status missing" }
        return [pscustomobject][ordered]@{
            running = $false; result = "Failed"; startTime = ""; endTime = ""; durationSeconds = 0
            logs = @(); dataflowStatus = ""; datasetStatus = ""; dataflowDetails = @(); semanticModelDetails = @()
            emailStatus = ""; emailWarning = ""; error = $reason
        }
    }
    if ($null -eq $entry.Status) { return $null }

    $effective = [ordered]@{}
    foreach ($property in $entry.Status.PSObject.Properties) { $effective[$property.Name] = $property.Value }
    if ($effective["running"] -eq $true -and -not $entry.Live) {
        $effective["running"] = $false
        if (@("Succeeded", "Failed", "Unverified") -notcontains [string]$effective["result"]) { $effective["result"] = "Failed" }
        if ([string]::IsNullOrEmpty([string]$effective["error"])) {
            $effective["error"] = "The refresh worker stopped before the run finished. See refresh-runs\$runId\errors.log."
        }
    }
    return [pscustomobject]$effective
}

function ConvertTo-RefreshRunListEntry {
    # One entry of GET /api/refresh/runs (a run card). id and name stay outside the nested
    # status, which holds only status contract fields. The counts come from the status
    # details when the runner has written them, else from the record's keys.
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [AllowNull()]$Record,
        [Parameter(Mandatory = $true)]$Status,
        [bool]$Live
    )
    $dataflowDetails = @($Status.dataflowDetails | Where-Object { $null -ne $_ })
    $modelDetails = @($Status.semanticModelDetails | Where-Object { $null -ne $_ })
    # @() around the if: an if that outputs a one-key array would unroll it to a string.
    $recordDataflows = @(if ($null -ne $Record) { $Record.dataflowKeys | Where-Object { $_ } })
    $recordModels = @(if ($null -ne $Record) { $Record.modelKeys | Where-Object { $_ } })
    $dataflowCount = if ($dataflowDetails.Count -gt 0) { $dataflowDetails.Count } else { $recordDataflows.Count }
    $modelCount = if ($modelDetails.Count -gt 0) { $modelDetails.Count } else { $recordModels.Count }

    $modelLabel = ""
    if ($modelDetails.Count -gt 0) {
        $first = $modelDetails[0]
        $modelLabel = if ($first.name) { [string]$first.name } else { [string]$first.id }
        if ($first.workspaceName) { $modelLabel += " - " + [string]$first.workspaceName }
    } elseif ($recordModels.Count -gt 0) {
        $modelLabel = ([string]$recordModels[0] -split "\|")[-1]
    }
    if ($modelLabel -and $modelCount -gt 1) { $modelLabel += " +" + ($modelCount - 1) }

    $name = if ($null -ne $Record -and $Record.name) { [string]$Record.name } else { "Unknown run" }
    return [ordered]@{
        id = $RunId
        name = $name
        live = $Live
        dataflowCount = $dataflowCount
        modelCount = $modelCount
        modelLabel = $modelLabel
        status = [ordered]@{
            running = ($Status.running -eq $true)
            result = [string]$Status.result
            startTime = [string]$Status.startTime
            endTime = [string]$Status.endTime
            dataflowStatus = [string]$Status.dataflowStatus
            datasetStatus = [string]$Status.datasetStatus
            emailStatus = [string]$Status.emailStatus
            emailWarning = [string]$Status.emailWarning
            error = [string]$Status.error
        }
    }
}

function Get-RefreshRuns {
    # Every run folder with a valid ID as a list entry, newest first (the ID starts with
    # the creation time). Folders with other names are ignored. Through $Cache (see
    # Get-RefreshRunStatus) a poll re-reads only the status files that changed.
    param([Parameter(Mandatory = $true)][string]$RunsDir, [Parameter(Mandatory = $true)][hashtable]$Cache)

    $ids = @()
    try {
        if ([System.IO.Directory]::Exists($RunsDir)) {
            $ids = @([System.IO.Directory]::GetDirectories($RunsDir) | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { Test-RefreshRunId $_ } | Sort-Object -Descending)
        }
    } catch { $ids = @() }
    foreach ($staleId in @($Cache.Keys | Where-Object { $ids -notcontains $_ })) { $Cache.Remove($staleId) }

    $runs = @()
    foreach ($id in $ids) {
        $status = Get-RefreshRunStatus -RunFolder (Join-Path $RunsDir $id) -Cache $Cache
        # Unreadable on its first read: listed from the next poll on.
        if ($null -eq $status) { continue }
        $entry = $Cache[$id]
        $runs += ,(ConvertTo-RefreshRunListEntry -RunId $id -Record $entry.Record -Status $status -Live $entry.Live)
    }
    return $runs
}

function Find-RefreshRunConflicts {
    # Live runs of this panel that share a semantic model or a dataflow with the request.
    # A shared dataflow blocks for as long as the other run is live, also after it has
    # finished there, because that run's models still load its output. Finished runs never
    # conflict. Each conflict names the items by the run's status details, or by ID before
    # the runner has resolved the names.
    param(
        [Parameter(Mandatory = $true)][object]$RequestKeys,
        [Parameter(Mandatory = $true)][string]$RunsDir,
        [Parameter(Mandatory = $true)][hashtable]$Cache
    )

    # Every run folder counts, also one whose status file cannot be read yet: the keys come
    # from the run record, the status only names the items.
    $conflicts = @()
    $ids = @()
    try {
        if ([System.IO.Directory]::Exists($RunsDir)) {
            $ids = @([System.IO.Directory]::GetDirectories($RunsDir) | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { Test-RefreshRunId $_ } | Sort-Object -Descending)
        }
    } catch { $ids = @() }
    foreach ($id in $ids) {
        [void](Get-RefreshRunStatus -RunFolder (Join-Path $RunsDir $id) -Cache $Cache)
        $entry = $Cache[$id]
        if ($null -eq $entry -or -not $entry.Live -or $null -eq $entry.Record) { continue }
        $record = $entry.Record
        $status = $entry.Status
        $items = @()
        foreach ($key in @($RequestKeys.Dataflows)) {
            if (@($record.dataflowKeys) -notcontains $key) { continue }
            $workspaceId, $itemId = $key -split "\|"
            $detail = @($status.dataflowDetails | Where-Object { $_ -and ([string]$_.id).ToLowerInvariant() -eq $itemId -and ([string]$_.workspaceId).ToLowerInvariant() -eq $workspaceId })[0]
            $label = if ($detail -and $detail.name) { [string]$detail.name } else { $itemId }
            $items += [pscustomobject]@{ Kind = "dataflow"; Label = $label }
        }
        foreach ($key in @($RequestKeys.Models)) {
            if (@($record.modelKeys) -notcontains $key) { continue }
            $workspaceId, $itemId = $key -split "\|"
            $detail = @($status.semanticModelDetails | Where-Object { $_ -and ([string]$_.id).ToLowerInvariant() -eq $itemId -and ([string]$_.workspaceId).ToLowerInvariant() -eq $workspaceId })[0]
            $label = if ($detail -and $detail.name) { [string]$detail.name } else { $itemId }
            $items += [pscustomobject]@{ Kind = "semantic model"; Label = $label }
        }
        if ($items.Count -eq 0) { continue }
        $startText = [string]$status.startTime
        if (-not $startText) { $startText = [string]$record.createdAt }
        $conflicts += [pscustomobject]@{ RunId = $id; Name = [string]$record.name; StartTime = $startText; Items = $items }
    }
    return $conflicts
}

function Get-RefreshConflictMessage {
    # "Not started. <Items> <is|are> already in the active run '<name>' (started HH:mm:ss)."
    # for each conflicting run, then one sentence on what to do.
    param([Parameter(Mandatory = $true)][object[]]$Conflicts)
    $sentences = @("Not started.")
    foreach ($conflict in $Conflicts) {
        $parts = @()
        foreach ($item in @($conflict.Items)) { $parts += "$($item.Kind) '$($item.Label)'" }
        $parts[0] = $parts[0].Substring(0, 1).ToUpperInvariant() + $parts[0].Substring(1)
        $itemsText = if ($parts.Count -eq 1) { $parts[0] } else { ($parts[0..($parts.Count - 2)] -join ", ") + " and " + $parts[-1] }
        $verb = if ($parts.Count -eq 1) { "is" } else { "are" }
        $started = $conflict.StartTime
        $parsed = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse([string]$conflict.StartTime, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $started = $parsed.LocalDateTime.ToString("HH:mm:ss")
        }
        $sentences += "$itemsText $verb already in the active run '$($conflict.Name)' (started $started)."
    }
    $closing = if (@($Conflicts).Count -gt 1) { "Wait for those runs to finish, or remove the shared items from this run." } else { "Wait for that run to finish, or remove the shared items from this run." }
    $sentences += $closing
    return $sentences -join " "
}

function Remove-OldRefreshRuns {
    # Keeps the newest $KeepFinished finished runs and deletes older finished ones. Live
    # runs stay whatever their age and do not count; folders whose name is not a run ID
    # are never touched, except this function's own _removing-<id> leftovers; a folder with
    # a file in use is skipped whole and tried again at the next prune. Returns the removed IDs.
    param([Parameter(Mandatory = $true)][string]$RunsDir, [int]$KeepFinished = 20)

    $removed = @()
    $ids = @()
    try {
        if ([System.IO.Directory]::Exists($RunsDir)) {
            $ids = @([System.IO.Directory]::GetDirectories($RunsDir) | ForEach-Object { [System.IO.Path]::GetFileName($_) } | Where-Object { Test-RefreshRunId $_ } | Sort-Object -Descending)
        }
    } catch { $ids = @() }
    $finished = @($ids | Where-Object { -not (Test-RefreshRunLive -RunFolder (Join-Path $RunsDir $_)) })
    foreach ($id in @($finished | Select-Object -Skip $KeepFinished)) {
        # Renamed first: the rename fails while a file in the folder is open, so a run is
        # never left half deleted. A renamed folder is no longer a run; if deleting it fails,
        # the next prune tries again.
        $removing = Join-Path $RunsDir ("_removing-" + $id)
        try { [System.IO.Directory]::Move((Join-Path $RunsDir $id), $removing) } catch { continue }
        $removed += $id
        try { [System.IO.Directory]::Delete($removing, $true) } catch { }
    }
    try {
        if ([System.IO.Directory]::Exists($RunsDir)) {
            foreach ($leftover in @([System.IO.Directory]::GetDirectories($RunsDir) | Where-Object { $name = [System.IO.Path]::GetFileName($_); $name.StartsWith("_removing-") -and (Test-RefreshRunId $name.Substring(10)) })) {
                try { [System.IO.Directory]::Delete($leftover, $true) } catch { }
            }
        }
    } catch { }
    return $removed
}

function Initialize-RefreshRuns {
    # Startup. Run folders are kept: live runs keep writing, and a worker that died while
    # the server was down shows as failed on read. The old server's single-run files
    # (legacy files) are left untouched while their worker still runs and deleted
    # otherwise; such a run is never listed. Then old finished runs are pruned. Returns the
    # outcome and the console lines to print (warnings and notes).
    param(
        [Parameter(Mandatory = $true)][string]$LegacyStatusFile,
        [Parameter(Mandatory = $true)][string]$LegacyWorkerFile,
        [Parameter(Mandatory = $true)][string]$RunsDir,
        [int]$KeepFinished = 20
    )

    $outcome = "NoLegacyRun"
    $warnings = @()
    $notes = @()
    $legacyStatus = Read-RefreshRunJson $LegacyStatusFile
    $legacyRecord = Read-RefreshRunJson $LegacyWorkerFile
    $legacyLive = $false
    if ($null -ne $legacyStatus -and $legacyStatus.running -eq $true -and $null -ne $legacyRecord -and $legacyRecord.pid) {
        $legacyLive = [bool](Test-RefreshWorkerAlive $LegacyWorkerFile)
    }
    if ($legacyLive) {
        $outcome = "LegacyRunLive"
        $warnings += "A refresh started before the update is still running; it is not shown in the panel. Restart the panel after it ends."
    } else {
        $deleted = @()
        foreach ($file in @($LegacyStatusFile, $LegacyWorkerFile)) {
            if (-not [System.IO.File]::Exists($file)) { continue }
            try {
                [System.IO.File]::Delete($file)
                $deleted += [System.IO.Path]::GetFileName($file)
            } catch {
                $outcome = "LegacyFilesKept"
                $warnings += "Could not delete $([System.IO.Path]::GetFileName($file)) of the previous version: $($_.Exception.Message)"
            }
        }
        if ($deleted.Count -gt 0) {
            if ($outcome -ne "LegacyFilesKept") { $outcome = "LegacyFilesRemoved" }
            $notes += "Removed the previous version's refresh status files ($($deleted -join ', '))."
        }
    }
    $pruned = @(Remove-OldRefreshRuns -RunsDir $RunsDir -KeepFinished $KeepFinished)
    if ($pruned.Count -gt 0) { $notes += "Removed $($pruned.Count) old finished refresh run(s); the newest $KeepFinished are kept." }
    return [pscustomobject]@{ Outcome = $outcome; Warnings = @($warnings); Notes = @($notes); Pruned = $pruned.Count }
}

# ============================================================
# App window (Edge --app mode)
# ============================================================
function Show-ServerConsole {
    # The device-code prompt is printed here, so a minimized console is brought back for sign-in.
    try {
        if (-not ('ControlPanel.ConsoleWindow' -as [type])) {
            Add-Type -Namespace ControlPanel -Name ConsoleWindow -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@
        }
        $handle = [ControlPanel.ConsoleWindow]::GetConsoleWindow()
        if ($handle -ne [IntPtr]::Zero) {
            [ControlPanel.ConsoleWindow]::ShowWindow($handle, 9) | Out-Null
            [ControlPanel.ConsoleWindow]::SetForegroundWindow($handle) | Out-Null
        }
    } catch { }
}

function Find-EdgePath {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} "Microsoft\Edge\Application\msedge.exe"),
        (Join-Path $env:ProgramFiles "Microsoft\Edge\Application\msedge.exe"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\Edge\Application\msedge.exe")
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    try {
        $appPath = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe" -ErrorAction Stop).'(default)'
        if ($appPath -and (Test-Path -LiteralPath $appPath)) { return $appPath }
    } catch { }
    return $null
}

function Start-AppWindow([string]$Url) {
    # A dedicated Edge profile makes the started process own this window only,
    # so its exit means the user closed the app.
    $edgePath = Find-EdgePath
    if (-not $edgePath) {
        Write-Host "Microsoft Edge was not found. Opening the default browser instead." -ForegroundColor Yellow
        Start-Process $Url
        return $null
    }
    $profileDir = Join-Path $env:LOCALAPPDATA "PowerBIControlPanel\EdgeAppProfile"
    if (-not (Test-Path -LiteralPath $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force | Out-Null }
    $edgeArgs = @(
        "--app=$Url",
        "--user-data-dir=`"$profileDir`"",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-features=msImplicitSignin",
        "--window-size=1400,900"
    )
    return Start-Process -FilePath $edgePath -ArgumentList $edgeArgs -PassThru
}

# ============================================================
# Start HTTP listener
# ============================================================
$appUrl = "http://localhost:$Port/"
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($appUrl)
$listener.Start()

if (-not $listener.IsListening) {
    if ($AppWindow) {
        # Most likely the Control Panel is already running: open a window onto it and leave.
        Write-Host "Port $Port is in use. Opening a window onto the running Control Panel." -ForegroundColor Yellow
        Start-AppWindow $appUrl | Out-Null
        exit 0
    }
    Write-Host "Could not listen on port $Port. Is the Control Panel already running?" -ForegroundColor Red
    exit 1
}

Write-Host "Dashboard running at: http://localhost:$Port" -ForegroundColor Yellow
if ($AppWindow) {
    Write-Host "Closing the app window stops the server." -ForegroundColor Gray
} else {
    Write-Host "Do not close this window - it is the server." -ForegroundColor Gray
}
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

$appProcess = $null
if ($AppWindow) {
    $appProcess = Start-AppWindow $appUrl
} elseif (-not $NoBrowser) {
    Start-Process "http://localhost:$Port"
}

# Refresh runs are reconciled, not reset: live runs keep writing, and a run whose worker
# died while the server was down reads as failed.
try {
    $refreshStartup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatusFile -LegacyWorkerFile $legacyWorkerFile -RunsDir $refreshRunsDir
    foreach ($line in @($refreshStartup.Warnings)) { Write-Host $line -ForegroundColor Yellow }
    foreach ($line in @($refreshStartup.Notes)) { Write-Host $line -ForegroundColor Gray }
} catch {
    Write-Host "Refresh runs could not be checked: $($_.Exception.Message)" -ForegroundColor Yellow
}
# Rebind status is reconciled, not reset: a worker that still runs keeps its lock and status.
try {
    $rebindStartup = Initialize-RebindStatus -Paths $rebindPaths
    if ($rebindStartup -eq "WorkerActive") { Write-Host "A Rebind operation is still running; its status was kept." -ForegroundColor Yellow }
    elseif ($rebindStartup -eq "Interrupted") { Write-Host "The previous Rebind operation stopped before finishing; it is marked as interrupted." -ForegroundColor Yellow }
} catch {
    Write-Host "Rebind status could not be checked: $(Get-RebindSafeText $_.Exception.Message)" -ForegroundColor Yellow
}
try {
    if ((Initialize-DeployStatus -Paths $deployPaths) -eq "Interrupted") { Write-Host "The previous Deploy stopped before finishing; it is marked as interrupted." -ForegroundColor Yellow }
} catch {
    Write-Host "Deploy status could not be checked: $(Get-RebindSafeText $_.Exception.Message)" -ForegroundColor Yellow
}
try {
    if ((Initialize-PbipDownloadStatus -Paths $downloadPaths) -eq "Interrupted") { Write-Host "The previous download stopped before finishing; it is marked as interrupted." -ForegroundColor Yellow }
} catch {
    Write-Host "Download status could not be checked: $(Get-RebindSafeText $_.Exception.Message)" -ForegroundColor Yellow
}
try {
    if ((Initialize-CompareStatus -Paths $comparePaths) -eq "Interrupted") { Write-Host "The previous comparison stopped before finishing; it is marked as interrupted." -ForegroundColor Yellow }
} catch {
    Write-Host "Compare status could not be checked: $(Get-RebindSafeText $_.Exception.Message)" -ForegroundColor Yellow
}
if (-not (Test-Path -LiteralPath $partitionRefreshStatusFile)) {
    @{ running = $false; requestId = ""; status = ""; extendedStatus = ""; logs = @(); partitions = @() } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $partitionRefreshStatusFile
}

while ($listener.IsListening) {
    # Wait in short slices so a closed app window is noticed between requests.
    $contextTask = $listener.GetContextAsync()
    while (-not $contextTask.Wait(500)) {
        if ($appProcess -and $appProcess.HasExited) { break }
    }
    if (-not $contextTask.IsCompleted) {
        Write-Host "App window closed. Stopping the server." -ForegroundColor Yellow
        $listener.Stop()
        break
    }
    $context = $contextTask.Result
    $request = $context.Request
    $response = $context.Response
    $path = $request.Url.AbsolutePath
    $method = $request.HttpMethod

    try {
        $origin = $request.Headers["Origin"]
        $expectedOrigin = "http://localhost:$Port"
        if ($origin -and $origin -ne $expectedOrigin) {
            $response.StatusCode = 403
            Send-Json $response @{ ok = $false; error = "Cross-origin requests are not allowed" }
            continue
        }

        switch -Regex ($path) {
            "^/$" {
                Serve-StaticFile $response $htmlFile "text/html; charset=utf-8"
            }
            "^/manual$" {
                # The user manual, linked from the help. One fixed file; nothing else in docs\ is served.
                Serve-StaticFile $response (Join-Path $scriptDir "docs\manual\PowerBI-Control-Panel-Manual-RU.html") "text/html; charset=utf-8"
            }
            "^/favicon\.(png|ico)$" {
                $fp = Join-Path $scriptDir "favicon.png"
                if (Test-Path $fp) {
                    $bytes = [System.IO.File]::ReadAllBytes($fp)
                    $response.ContentType = "image/png"
                    $response.ContentLength64 = $bytes.Length
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                } else { $response.StatusCode = 404 }
            }
            "^/api/catalog/" {
                # Read-only name lookups for the pickers; see Invoke-CatalogRequest.
                try { $catalogToken = Get-Token } catch {
                    $response.StatusCode = 401
                    Send-Json $response @{ ok = $false; error = "Sign in first to look up names." }
                    continue
                }
                $catalogBody = $null
                if ($method -eq "POST") {
                    $reader = New-Object System.IO.StreamReader($request.InputStream)
                    try { $catalogBody = $reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop } catch { $catalogBody = $null }
                    $reader.Close()
                    if ($null -eq $catalogBody) {
                        $response.StatusCode = 400
                        Send-Json $response @{ ok = $false; error = "Invalid catalog request JSON" }
                        continue
                    }
                }
                $catalogResult = Invoke-CatalogRequest -Path $path -Method $method -Query $request.QueryString -Body $catalogBody -Token $catalogToken
                $catalogToken = $null
                $response.StatusCode = $catalogResult.Status
                Send-Json $response $catalogResult.Body
            }
            "^/api/profiles$" {
                if ($method -eq "GET") {
                    $profiles = if (Test-Path $profilesFile) {
                        Get-Content $profilesFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    } else { @() }
                    $items = @(Get-UniqueRefreshProfiles $profiles)
                    $json = ConvertTo-JsonArray $items
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $buf.Length
                    $response.OutputStream.Write($buf, 0, $buf.Length)
                } elseif ($method -eq "POST") {
                    $reader = New-Object System.IO.StreamReader($request.InputStream)
                    $json = $reader.ReadToEnd(); $reader.Close()
                    try {
                        $parsedProfiles = $json | ConvertFrom-Json -ErrorAction Stop
                        $submittedProfiles = @(Get-UniqueRefreshProfiles $parsedProfiles)
                    } catch {
                        $response.StatusCode = 400
                        Send-Json $response @{ ok = $false; error = "Invalid profile JSON" }
                        continue
                    }
                    $profileError = ""
                    foreach ($profile in $submittedProfiles) {
                        $normalized = Get-NormalizedRecipients $profile.NotifyEmails
                        if (-not $normalized.Ok) {
                            $profileError = "Profile '$([string]$profile.name)': $($normalized.Error)"
                            break
                        }
                        if ($profile.PSObject.Properties.Name -contains "NotifyEmails") {
                            $profile.NotifyEmails = $normalized.Recipients -join ", "
                        } else {
                            $profile | Add-Member -NotePropertyName NotifyEmails -NotePropertyValue ($normalized.Recipients -join ", ")
                        }
                        if ($profile.PSObject.Properties.Name -contains "BaselineRunsBack") {
                            $baselineValue = Get-RefreshBaselineRunsBack $profile.BaselineRunsBack
                            if ($null -eq $baselineValue) {
                                $profileError = "Profile '$([string]$profile.name)': BaselineRunsBack must be 0, 1 or 2"
                                break
                            }
                            $profile.BaselineRunsBack = $baselineValue
                        }
                    }
                    if ($profileError) {
                        $response.StatusCode = 400
                        Send-Json $response @{ ok = $false; error = $profileError }
                        continue
                    }
                    $json = ConvertTo-JsonArray $submittedProfiles
                    [System.IO.File]::WriteAllText($profilesFile, $json, (New-Object System.Text.UTF8Encoding $true))
                    Send-Json $response @{ ok = $true }
                }
            }
            "^/api/auth/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; continue }
                $authError = ""
                try { Get-Token | Out-Null } catch { $authError = $_.Exception.Message }
                Send-Json $response @{
                    authenticated = ($global:cachedToken -ne $null)
                    msalAvailable = $global:msalAvailable
                    authMode = $global:authMode
                    error = $authError
                }
            }
            "^/api/auth/login$" {
                if ($method -ne "POST") { $response.StatusCode = 405; continue }
                $requestedMode = $request.QueryString["mode"]
                if ($requestedMode -and $requestedMode -ne "delegated") {
                    $response.StatusCode = 400
                    Send-Json $response @{ ok = $false; error = "The only supported sign-in override is delegated." }
                    continue
                }
                try {
                    Get-Token -Interactive -DeviceCode:($requestedMode -eq "delegated") | Out-Null
                    Send-Json $response @{ ok = $true; authenticated = $true }
                } catch {
                    $response.StatusCode = 401
                    Send-Json $response @{ ok = $false; authenticated = $false; error = $_.Exception.Message }
                }
            }
            "^/api/refresh/start$" {
                if ($method -ne "POST") { $response.StatusCode = 405; continue }

                $reader = New-Object System.IO.StreamReader($request.InputStream)
                try { $body = $reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop } catch {
                    $reader.Close()
                    $response.StatusCode = 400
                    Send-Json $response @{ ok = $false; error = "Invalid refresh request JSON" }
                    continue
                }
                $reader.Close()

                $refreshRequest = Get-RefreshRequest $body
                if (-not $refreshRequest.Ok) {
                    $response.StatusCode = 400
                    Send-Json $response @{ ok = $false; error = $refreshRequest.Error }
                    continue
                }

                # Several runs may be live at once, but not two that share a semantic model
                # or a dataflow. Runs started outside the panel are guarded only by the
                # runner's own model lock.
                $requestKeys = Get-RefreshRequestKeys $refreshRequest
                $conflicts = @(Find-RefreshRunConflicts -RequestKeys $requestKeys -RunsDir $refreshRunsDir -Cache $refreshRunCache)
                if ($conflicts.Count -gt 0) {
                    $response.StatusCode = 409
                    Send-Json $response @{ ok = $false; error = (Get-RefreshConflictMessage $conflicts) }
                    continue
                }

                try {
                    $tokenForWorker = Get-Token
                } catch {
                    $response.StatusCode = 401
                    Send-Json $response @{ ok = $false; error = "Refresh requires authentication. Use Authenticate for Refresh first." }
                    continue
                }

                # The refresh itself runs in runtime\Invoke-RefreshRun.ps1, the runner the
                # Claude skill uses too. The old _worker.ps1, generated from
                # _refresh-worker-template.ps1 with the token written into it, is no
                # longer used; an old copy is removed because it may still hold a token.
                $runnerPath = Join-Path $scriptDir "runtime\Invoke-RefreshRun.ps1"
                $emailModulePath = Join-Path $scriptDir "refresh-email.ps1"
                if (-not (Test-Path $runnerPath) -or -not (Test-Path $emailModulePath)) {
                    Send-Json $response @{ ok = $false; error = "Refresh runner or email module was not found" }
                    continue
                }
                Remove-Item -LiteralPath (Join-Path $scriptDir "_worker.ps1") -Force -ErrorAction SilentlyContinue

                # A run folder of its own: the runner writes status.json and its stop reason
                # (errors.log) there, and worker.json records which process runs it.
                $runId = New-RefreshRunId
                $runFolder = Join-Path $refreshRunsDir $runId
                New-Item -ItemType Directory -Path $runFolder -Force | Out-Null
                $runStatusFile = Join-Path $runFolder "status.json"
                $runErrorLog = Join-Path $runFolder "errors.log"
                $runRecordFile = Join-Path $runFolder "worker.json"
                $runRecord = [ordered]@{
                    id = $runId; name = (Get-RefreshRunName $body.RunName); createdAt = (Get-Date -Format "o")
                    pid = $null; startTime = ""
                    dataflowKeys = @($requestKeys.Dataflows); modelKeys = @($requestKeys.Models)
                }
                Write-RefreshRunJson -Path $runStatusFile -Value ([ordered]@{
                    running = $true; result = "Starting"; startTime = (Get-Date -Format "o"); endTime = ""; durationSeconds = 0
                    logs = @(); dataflowStatus = "Pending"; datasetStatus = "Pending"; dataflowDetails = @(); semanticModelDetails = @()
                    emailStatus = if ($refreshRequest.NotificationRecipients.Count -gt 0) { "Pending" } else { "Skipped" }
                    emailWarning = ""; error = ""
                })

                $psi = New-RefreshRunnerStartInfo -RefreshRequest $refreshRequest -RunnerPath $runnerPath -StatusFile $runStatusFile -ErrorLogPath $runErrorLog -Token $tokenForWorker -AuthMode $global:authMode
                $proc = $null
                try { $proc = [System.Diagnostics.Process]::Start($psi) } catch { $proc = $null }
                $psi = $null
                if (-not $proc) {
                    # The folder stays as a finished, failed run, so its card shows what happened.
                    Write-RefreshRunJson -Path $runStatusFile -Value @{ running = $false; result = "Failed"; logs = @(); dataflowStatus = ""; datasetStatus = ""; dataflowDetails = @(); semanticModelDetails = @(); emailStatus = ""; emailWarning = ""; error = "Failed to start worker process" }
                    $runRecord.Remove("pid")
                    Write-RefreshRunJson -Path $runRecordFile -Value $runRecord
                    Send-Json $response @{ ok = $false; error = "Failed to start worker process" }
                    continue
                }
                # Which process runs this refresh: the run is live while it exists.
                $workerStart = ""
                try { $workerStart = $proc.StartTime.ToString("o") } catch { }
                $runRecord.pid = $proc.Id
                $runRecord.startTime = $workerStart
                Write-RefreshRunJson -Path $runRecordFile -Value $runRecord
                Remove-OldRefreshRuns -RunsDir $refreshRunsDir -KeepFinished 20 | Out-Null

                Send-Json $response @{ ok = $true; id = $runId }
            }
            "^/api/refresh/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; continue }
                # One run by ?id=, or the newest run without it. The ID is checked before any
                # path is built from it.
                $runId = $request.QueryString["id"]
                if ($null -ne $runId -and -not (Test-RefreshRunId $runId)) {
                    $response.StatusCode = 400
                    Send-Json $response @{ ok = $false; error = "Invalid run ID" }
                    continue
                }
                if ($null -eq $runId) {
                    $newest = @(Get-RefreshRuns -RunsDir $refreshRunsDir -Cache $refreshRunCache) | Select-Object -First 1
                    if ($null -eq $newest) {
                        Send-Json $response @{ running = $false; result = ""; logs = @(); dataflowStatus = ""; datasetStatus = ""; dataflowDetails = @(); semanticModelDetails = @(); emailStatus = ""; emailWarning = ""; error = "" }
                        continue
                    }
                    $runId = $newest.id
                }
                $runFolder = Join-Path $refreshRunsDir $runId
                if (-not [System.IO.Directory]::Exists($runFolder)) {
                    $response.StatusCode = 404
                    Send-Json $response @{ ok = $false; error = "Run not found" }
                    continue
                }
                # A worker that died cannot clear "running" itself: the effective status
                # reports such a run as failed.
                $runStatus = Get-RefreshRunStatus -RunFolder $runFolder -Cache $refreshRunCache
                if ($null -eq $runStatus) {
                    $response.StatusCode = 503
                    Send-Json $response @{ ok = $false; error = "The run status is being written. Try again." }
                    continue
                }
                Send-Json $response $runStatus
            }
            "^/api/refresh/runs$" {
                if ($method -ne "GET") { $response.StatusCode = 405; continue }
                Send-Json $response @{ ok = $true; runs = @(Get-RefreshRuns -RunsDir $refreshRunsDir -Cache $refreshRunCache) }
            }

            # ============================================================
            # PARTITION REFRESH
            # ============================================================
            "^/api/partition-refresh-profiles$" {
                if ($method -eq "GET") {
                    $items = if ((Test-Path -LiteralPath $partitionRefreshProfilesFile) -and (Get-Item -LiteralPath $partitionRefreshProfilesFile).Length -gt 0) {
                        try { @(Get-Content -LiteralPath $partitionRefreshProfilesFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { @() }
                    } else { @() }
                    $profilesJson = ConvertTo-Json -InputObject @($items) -Depth 10 -Compress
                    $profilesBuffer = [System.Text.Encoding]::UTF8.GetBytes($profilesJson)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $profilesBuffer.Length
                    $response.OutputStream.Write($profilesBuffer, 0, $profilesBuffer.Length)
                } elseif ($method -eq "POST") {
                    $reader = New-Object System.IO.StreamReader($request.InputStream)
                    $rawJson = $reader.ReadToEnd(); $reader.Close()
                    try {
                        $parsedProfiles = $rawJson | ConvertFrom-Json
                        $profiles = if ($null -eq $parsedProfiles) { @() } else { @($parsedProfiles) }
                    } catch {
                        $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = "Invalid profile JSON" }; continue
                    }
                    $profileError = ""
                    foreach ($profile in $profiles) {
                        $validated = Get-PartitionRefreshRequest $profile
                        if (-not $validated.Ok) {
                            $profileError = "Invalid profile '$([string]$profile.name)': $($validated.Error)"
                            break
                        }
                    }
                    if ($profileError) { $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = $profileError }; continue }
                    $profilesJson = ConvertTo-Json -InputObject @($profiles) -Depth 10
                    [System.IO.File]::WriteAllText($partitionRefreshProfilesFile, $profilesJson, (New-Object System.Text.UTF8Encoding $true))
                    Send-Json $response @{ ok = $true }
                } else { $response.StatusCode = 405 }
            }
            "^/api/partition-refresh/start$" {
                if ($method -ne "POST") { $response.StatusCode = 405; continue }
                if ($global:partitionSubmissionInProgress) {
                    $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = "A partition refresh submission is already in progress" }; continue
                }
                $reader = New-Object System.IO.StreamReader($request.InputStream)
                try { $body = $reader.ReadToEnd() | ConvertFrom-Json } catch {
                    $reader.Close(); $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = "Invalid request JSON" }; continue
                }
                $reader.Close()
                $validated = Get-PartitionRefreshRequest $body
                if (-not $validated.Ok) {
                    $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = $validated.Error }; continue
                }
                try { $token = Get-Token } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Partition Refresh requires authentication. Use Authenticate for Refresh first." }; continue
                }

                $existing = if (Test-Path -LiteralPath $partitionRefreshStatusFile) { try { Get-Content -LiteralPath $partitionRefreshStatusFile -Raw | ConvertFrom-Json } catch { $null } } else { $null }
                if ($existing -and $existing.running) {
                    try {
                        $historyUri = "https://api.powerbi.com/v1.0/myorg/groups/$($existing.workspaceId)/datasets/$($existing.datasetId)/refreshes?`$top=60"
                        $history = Invoke-RestMethod -Method GET -Uri $historyUri -Headers @{ Authorization = "Bearer $token" } -ErrorAction Stop
                        if (Update-PartitionRefreshStateFromHistory $existing $history) {
                            $existing.running = $false
                            $existing | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $partitionRefreshStatusFile -Encoding UTF8
                        }
                    } catch { }
                    if ($existing.running) {
                        $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = "The current partition refresh is still in progress. Check its status before starting another request." }; continue
                    }
                }

                $global:partitionSubmissionInProgress = $true
                try {
                    $uri = "https://api.powerbi.com/v1.0/myorg/groups/$($validated.WorkspaceId)/datasets/$($validated.DatasetId)/refreshes"
                    $headers = @{ Authorization = "Bearer $token" }
                    $payloadJson = $validated.Payload | ConvertTo-Json -Depth 10 -Compress
                    $webResult = Invoke-WebRequest -UseBasicParsing -Method POST -Uri $uri -Headers $headers -ContentType "application/json" -Body $payloadJson -ErrorAction Stop
                    $requestId = Get-PowerBiRequestId $webResult
                    if (-not $requestId) { throw "Power BI accepted the request but did not return a request ID" }
                    $submitted = [DateTime]::UtcNow.ToString("o")
                    $state = [ordered]@{
                        running = $true; workspaceId = $validated.WorkspaceId; datasetId = $validated.DatasetId
                        requestId = $requestId; tableName = $validated.TableName; partitions = $validated.Partitions
                        submittedAt = $submitted; status = "Unknown"; extendedStatus = "InProgress"
                        startTime = ""; endTime = ""; attempts = @(); objects = @(); messages = @()
                        error = ""; logs = @([ordered]@{ time = (Get-Date -Format "HH:mm:ss"); text = "Request accepted. Processing continues in Power BI Service." })
                    }
                    $state | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $partitionRefreshStatusFile -Encoding UTF8
                    Send-Json $response @{ ok = $true; requestId = $requestId; submittedAt = $submitted }
                } catch {
                    $response.StatusCode = 502
                    Send-Json $response @{ ok = $false; error = "Power BI rejected the partition refresh request: $($_.Exception.Message)" }
                } finally { $global:partitionSubmissionInProgress = $false }
            }
            "^/api/partition-refresh/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; continue }
                $state = if (Test-Path -LiteralPath $partitionRefreshStatusFile) { try { Get-Content -LiteralPath $partitionRefreshStatusFile -Raw | ConvertFrom-Json } catch { $null } } else { $null }
                if (-not $state -or -not $state.requestId) {
                    Send-Json $response @{ running = $false; requestId = ""; status = ""; extendedStatus = ""; logs = @(); partitions = @() }; continue
                }
                try { $token = Get-Token } catch {
                    $response.StatusCode = 401
                    Send-Json $response @{ ok = $false; authenticationRequired = $true; error = "Authenticate again to view status. The accepted refresh continues server-side."; state = $state }; continue
                }
                $headers = @{ Authorization = "Bearer $token" }
                $detailsError = ""
                try {
                    $uri = "https://api.powerbi.com/v1.0/myorg/groups/$($state.workspaceId)/datasets/$($state.datasetId)/refreshes/$($state.requestId)"
                    $remote = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers -ErrorAction Stop
                    foreach ($property in @("status", "extendedStatus", "startTime", "endTime", "attempts", "objects", "messages")) {
                        if ($null -ne $remote.$property) { $state.$property = $remote.$property }
                    }
                } catch {
                    $detailsError = $_.Exception.Message
                }
                if (-not (Test-PartitionRefreshTerminalStatus $state)) {
                    try {
                        $historyUri = "https://api.powerbi.com/v1.0/myorg/groups/$($state.workspaceId)/datasets/$($state.datasetId)/refreshes?`$top=60"
                        $history = Invoke-RestMethod -Method GET -Uri $historyUri -Headers $headers -ErrorAction Stop
                        [void](Update-PartitionRefreshStateFromHistory $state $history)
                    } catch { }
                }
                $state.running = -not (Test-PartitionRefreshTerminalStatus $state)
                $state | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $partitionRefreshStatusFile -Encoding UTF8
                if ($detailsError -and $state.running) {
                    $response.StatusCode = 502; Send-Json $response @{ ok = $false; error = "Could not retrieve partition refresh status: $detailsError"; state = $state }
                } else { Send-Json $response $state }
            }
            "^/api/partition-refresh/history$" {
                if ($method -ne "GET") { $response.StatusCode = 405; continue }
                $state = if (Test-Path -LiteralPath $partitionRefreshStatusFile) { try { Get-Content -LiteralPath $partitionRefreshStatusFile -Raw | ConvertFrom-Json } catch { $null } } else { $null }
                $workspaceText = [string]$request.QueryString["workspaceId"]
                $datasetText = [string]$request.QueryString["datasetId"]
                if (-not $workspaceText -and $state) { $workspaceText = [string]$state.workspaceId }
                if (-not $datasetText -and $state) { $datasetText = [string]$state.datasetId }
                $workspaceGuid = [Guid]::Empty; $datasetGuid = [Guid]::Empty
                if (-not [Guid]::TryParse($workspaceText, [ref]$workspaceGuid) -or -not [Guid]::TryParse($datasetText, [ref]$datasetGuid)) {
                    $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = "Valid workspace and dataset IDs are required" }; continue
                }
                try { $token = Get-Token } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Authenticate again to view refresh history" }; continue
                }
                try {
                    $headers = @{ Authorization = "Bearer $token" }
                    $uri = "https://api.powerbi.com/v1.0/myorg/groups/$workspaceGuid/datasets/$datasetGuid/refreshes?`$top=10"
                    $history = Invoke-RestMethod -Method GET -Uri $uri -Headers $headers -ErrorAction Stop
                    Send-Json $response @{ ok = $true; value = @($history.value) }
                } catch {
                    $response.StatusCode = 502; Send-Json $response @{ ok = $false; error = "Could not retrieve refresh history: $($_.Exception.Message)" }
                }
            }

            # ============================================================
            # REBIND -- Profiles
            # ============================================================
            "^/api/rebind-profiles$" {
                if ($method -eq "GET") {
                    $saved = Read-RebindProfileFile -Path $rebindProfilesFile
                    if (-not $saved.Ok) {
                        $response.StatusCode = 500
                        Send-Json $response @{ ok = $false; error = $saved.Error }
                        continue
                    }
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($saved.Json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $buf.Length
                    $response.OutputStream.Write($buf, 0, $buf.Length)
                } elseif ($method -eq "POST") {
                    # The whole collection is validated before the saved file is replaced.
                    $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                    if (-not $bodyText.Ok) {
                        $response.StatusCode = $bodyText.StatusCode
                        Send-Json $response @{ ok = $false; error = $bodyText.Error }
                        continue
                    }
                    $saveResult = Save-RebindProfileFile -Path $rebindProfilesFile -Json $bodyText.Text
                    $response.StatusCode = $saveResult.StatusCode
                    Send-Json $response $saveResult.Body
                } else {
                    $response.StatusCode = 405
                    Send-Json $response @{ ok = $false; error = "Method not allowed" }
                }
            }

            # ============================================================
            # REBIND -- Folder picker
            # ============================================================
            "^/api/pick-folder$" {
                try {
                    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
                    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
                    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
                    $owner = $null
                    if ([string]$request.QueryString["purpose"] -eq "download") {
                        # Download PBIP creates a project folder inside the one chosen here. The
                        # server console is minimized, so a topmost owner keeps the dialog in
                        # front of the panel window. The server waits while it is open.
                        $dialog.Description = "Choose the folder to save the PBIP project in. A subfolder named after the report is created."
                        $dialog.ShowNewFolderButton = $true
                        $start = ([string]$request.QueryString["start"]).Trim()
                        if ($start -and [System.IO.Path]::IsPathRooted($start) -and [System.IO.Directory]::Exists($start)) { $dialog.SelectedPath = $start }
                        $owner = New-Object System.Windows.Forms.Form
                        $owner.TopMost = $true
                        $owner.ShowInTaskbar = $false
                        $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
                        $owner.Size = New-Object System.Drawing.Size(1, 1)
                        $owner.Opacity = 0
                        $owner.Show()
                        $owner.Activate()
                    } else {
                        $dialog.Description = "Select the PBIP report folder"
                        $dialog.ShowNewFolderButton = $false
                    }
                    if (-not $dialog.SelectedPath) { $dialog.RootFolder = [Environment+SpecialFolder]::MyComputer }
                    $picked = if ($owner) { $dialog.ShowDialog($owner) } else { $dialog.ShowDialog() }
                    if ($owner) { $owner.Close(); $owner.Dispose() }
                    if ($picked -eq [System.Windows.Forms.DialogResult]::OK) {
                        Send-Json $response @{ path = $dialog.SelectedPath }
                    } else {
                        Send-Json $response @{ path = $null }
                    }
                } catch {
                    Send-Json $response @{ path = $null; error = $_.Exception.Message }
                }
            }

            # ============================================================
            # REBIND -- Scan (Phase 1) and Apply (Phase 2 + 3)
            # ============================================================
            # A malformed or refused request returns an error and leaves the status of
            # any running operation alone; only the worker that owns the lock writes it.
            "^/api/rebind/(scan|apply)$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                if (-not $bodyText.Ok) {
                    $response.StatusCode = $bodyText.StatusCode
                    Send-Json $response @{ ok = $false; error = $bodyText.Error }
                    continue
                }
                $parsed = ConvertFrom-RebindRequestJson -Text $bodyText.Text
                if (-not $parsed.Ok) {
                    $response.StatusCode = 400
                    Send-Json $response @{ ok = $false; error = $parsed.Error }
                    continue
                }
                $rebindMode = if ($path -eq "/api/rebind/apply") { "Apply" } else { "Scan" }
                $startResult = Start-RebindOperation -Mode $rebindMode -Body $parsed.Value -Paths $rebindPaths
                $response.StatusCode = $startResult.StatusCode
                Send-Json $response $startResult.Body
            }

            # ============================================================
            # REBIND -- Cancel and status
            # ============================================================
            "^/api/rebind/cancel$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                $parsed = if ($bodyText.Ok) { ConvertFrom-RebindRequestJson -Text $bodyText.Text -AllowEmpty } else { $null }
                if (-not $bodyText.Ok -or -not $parsed.Ok) {
                    $response.StatusCode = $(if (-not $bodyText.Ok) { $bodyText.StatusCode } else { 400 })
                    Send-Json $response @{ ok = $false; invalidated = $false; error = $(if (-not $bodyText.Ok) { $bodyText.Error } else { $parsed.Error }) }
                    continue
                }
                $cancelOperationId = if ($parsed.Value) { [string]$parsed.Value.OperationId } else { "" }
                $cancelResult = Invoke-RebindCancel -Paths $rebindPaths -OperationId $cancelOperationId
                $response.StatusCode = $cancelResult.StatusCode
                Send-Json $response $cancelResult.Body
            }
            "^/api/rebind/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $statusResult = Get-RebindStatusResponse -Paths $rebindPaths
                $response.StatusCode = $statusResult.StatusCode
                Send-Json $response $statusResult.Body
            }

            # ============================================================
            # DEPLOY -- profiles, readiness, Prepare, Deploy/Check, status
            # ============================================================
            "^/api/deploy-profiles$" {
                if ($method -eq "GET") {
                    $saved = Read-DeployProfileFile -Path $deployProfilesFile
                    if (-not $saved.Ok) { $response.StatusCode = 500; Send-Json $response @{ ok = $false; error = $saved.Error }; continue }
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($saved.Json)
                    $response.ContentType = "application/json; charset=utf-8"
                    $response.ContentLength64 = $buf.Length
                    $response.OutputStream.Write($buf, 0, $buf.Length)
                } elseif ($method -eq "POST") {
                    $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                    if (-not $bodyText.Ok) { $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ ok = $false; error = $bodyText.Error }; continue }
                    $saveResult = Save-DeployProfileFile -Path $deployProfilesFile -Json $bodyText.Text
                    $response.StatusCode = $saveResult.StatusCode
                    Send-Json $response $saveResult.Body
                } else {
                    $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }
                }
            }
            "^/api/deploy/environment$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                if ($null -eq $global:deployPythonInfo -or [string]$request.QueryString["refresh"] -eq "1") { $global:deployPythonInfo = Get-DeployPythonInfo }
                Send-Json $response $global:deployPythonInfo
            }
            "^/api/deploy/prepare$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                if (-not $bodyText.Ok) { $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ ok = $false; error = $bodyText.Error }; continue }
                $body = $null
                try { $body = ConvertFrom-Json -InputObject $bodyText.Text -ErrorAction Stop } catch { $body = $null }
                $prepareRequest = Get-DeployPrepareRequest $body
                if (-not $prepareRequest.Ok) { $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = $prepareRequest.Error }; continue }
                try { $deployToken = Get-Token } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Sign in first: Deploy looks up the target workspace in Power BI." }; continue
                }
                Initialize-RefreshCatalog -Token $deployToken
                $deployToken = $null
                # A new Prepare always replaces the plan; a refused one leaves no plan to deploy.
                $global:deployPlan = $null
                $prepared = Invoke-DeployPrepare -Request $prepareRequest -Cache $global:deployLookupCache -Refresh:($body.refresh -eq $true)
                if ($prepared.StatusCode -eq 200) { $global:deployPlan = $prepared.Stored }
                $response.StatusCode = $prepared.StatusCode
                Send-Json $response $prepared.Body
            }
            "^/api/deploy/run$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                if (-not $bodyText.Ok) { $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ ok = $false; error = $bodyText.Error }; continue }
                $body = $null
                try { $body = ConvertFrom-Json -InputObject $bodyText.Text -ErrorAction Stop } catch { $body = $null }
                $runError = Test-DeployRunRequest -Body $body -Stored $global:deployPlan
                if ($runError) { $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = $runError }; continue }
                if ((Get-PromotionRecord $deployPaths.PromotionStatusFile).running) {
                    $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = "A pipeline deployment is still running." }; continue
                }
                if ($null -eq $global:deployPythonInfo -or -not $global:deployPythonInfo.available) { $global:deployPythonInfo = Get-DeployPythonInfo }
                if (-not $global:deployPythonInfo.available) {
                    $response.StatusCode = 412; Send-Json $response @{ ok = $false; error = "$($global:deployPythonInfo.error) $($global:deployPythonInfo.installHint)" }; continue
                }
                try {
                    Get-Token | Out-Null
                    $fabricToken = Get-DeployFabricToken -Context $global:authContext
                } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = (Get-RebindSafeText $_.Exception.Message 500) }; continue
                }
                $runResult = Start-DeployOperation -Stored $global:deployPlan -CheckOnly ($body.checkOnly -eq $true) -Snapshot ($body.snapshot -ne $false) -PythonPath $global:deployPythonInfo.pythonPath -Token $fabricToken.Token -ExpiresOn $fabricToken.ExpiresOn -Paths $deployPaths
                $fabricToken = $null
                # A real deployment uses the plan up; a Check leaves it for the Deploy that follows.
                if ($runResult.StatusCode -eq 200 -and $body.checkOnly -ne $true) { $global:deployPlan = $null }
                $response.StatusCode = $runResult.StatusCode
                Send-Json $response $runResult.Body
            }
            "^/api/deploy/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $statusResult = Get-DeployStatusResponse -Paths $deployPaths
                $response.StatusCode = $statusResult.StatusCode
                Send-Json $response $statusResult.Body
            }
            "^/api/download/start$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                if (-not $bodyText.Ok) { $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ ok = $false; error = $bodyText.Error }; continue }
                $body = $null
                try { $body = ConvertFrom-Json -InputObject $bodyText.Text -ErrorAction Stop } catch { $body = $null }
                $downloadRequest = Get-PbipDownloadRequest $body
                if (-not $downloadRequest.Ok) { $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = $downloadRequest.Error }; continue }
                if (Test-RebindLockHeld -Path $downloadPaths.LockFile) { $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = "A download is already running" }; continue }
                try { $downloadToken = Get-Token } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Sign in first: the download reads the item from Power BI." }; continue
                }
                try {
                    Initialize-RefreshCatalog -Token $downloadToken
                    $resolved = Resolve-PbipDownloadItem -Request $downloadRequest
                } catch {
                    $downloadToken = $null
                    if (Test-RefreshAuthorizationError $_) { $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Power BI rejected the sign-in. Sign in again." }; continue }
                    $response.StatusCode = 502; Send-Json $response @{ ok = $false; error = "Power BI lookup failed: $(Get-RefreshShortError $_)" }; continue
                }
                $downloadToken = $null
                if (-not $resolved.Ok) { $response.StatusCode = $resolved.StatusCode; Send-Json $response @{ ok = $false; error = $resolved.Error }; continue }
                try {
                    $fabricToken = Get-DeployFabricToken -Context $global:authContext
                } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = (Get-RebindSafeText $_.Exception.Message 500) }; continue
                }
                $downloadResult = Start-PbipDownloadOperation -Payload $resolved.Payload -Token $fabricToken.Token -Paths $downloadPaths
                $fabricToken = $null
                $response.StatusCode = $downloadResult.StatusCode
                Send-Json $response $downloadResult.Body
            }
            "^/api/download/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $statusResult = Get-PbipDownloadStatusResponse -Paths $downloadPaths
                $response.StatusCode = $statusResult.StatusCode
                Send-Json $response $statusResult.Body
            }
            "^/api/compare/start$" {
                if ($method -ne "POST") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                if (-not $bodyText.Ok) { $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ ok = $false; error = $bodyText.Error }; continue }
                $body = $null
                try { $body = ConvertFrom-Json -InputObject $bodyText.Text -ErrorAction Stop } catch { $body = $null }
                $compareRequest = Get-CompareRequest $body
                if (-not $compareRequest.Ok) { $response.StatusCode = 400; Send-Json $response @{ ok = $false; error = $compareRequest.Error }; continue }
                if (Test-RebindLockHeld -Path $comparePaths.LockFile) { $response.StatusCode = 409; Send-Json $response @{ ok = $false; error = "A comparison is already running" }; continue }
                try { $compareToken = Get-Token } catch {
                    $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Sign in first: the comparison reads both items from Power BI." }; continue
                }
                try {
                    Initialize-RefreshCatalog -Token $compareToken
                    $resolved = Resolve-CompareItems -Request $compareRequest
                } catch {
                    $compareToken = $null
                    if (Test-RefreshAuthorizationError $_) { $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = "Power BI rejected the sign-in. Sign in again." }; continue }
                    $response.StatusCode = 502; Send-Json $response @{ ok = $false; error = "Power BI lookup failed: $(Get-RefreshShortError $_)" }; continue
                }
                if (-not $resolved.Ok) { $compareToken = $null; $response.StatusCode = $resolved.StatusCode; Send-Json $response @{ ok = $false; error = $resolved.Error }; continue }
                $fabricToken = $null
                if ($compareRequest.ItemType -ne "Dataflow") {
                    try {
                        $fabricToken = Get-DeployFabricToken -Context $global:authContext
                    } catch {
                        $compareToken = $null
                        $response.StatusCode = 401; Send-Json $response @{ ok = $false; error = (Get-RebindSafeText $_.Exception.Message 500) }; continue
                    }
                }
                $fabricText = if ($fabricToken) { [string]$fabricToken.Token } else { "" }
                $compareResult = Start-CompareOperation -Payload $resolved.Payload -FabricToken $fabricText -PowerBiToken $compareToken -Paths $comparePaths
                $fabricToken = $null
                $fabricText = $null
                $compareToken = $null
                $response.StatusCode = $compareResult.StatusCode
                Send-Json $response $compareResult.Body
            }
            "^/api/compare/status$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $statusResult = Get-CompareStatusResponse -Paths $comparePaths
                $response.StatusCode = $statusResult.StatusCode
                Send-Json $response $statusResult.Body
            }
            "^/api/compare/result$" {
                if ($method -ne "GET") { $response.StatusCode = 405; Send-Json $response @{ ok = $false; error = "Method not allowed" }; continue }
                $compareText = Get-CompareResultText -Paths $comparePaths -OperationId ([string]$request.QueryString["operationId"])
                $response.StatusCode = $compareText.StatusCode
                if ($compareText.StatusCode -ne 200) { Send-Json $response @{ ok = $false; error = $compareText.Error }; continue }
                # The worker wrote this file as JSON; it is sent as it is rather than parsed
                # and serialised again (Send-Json would cut it at depth 10).
                $buffer = [System.Text.Encoding]::UTF8.GetBytes($compareText.Text)
                $response.ContentType = "application/json; charset=utf-8"
                $response.ContentLength64 = $buffer.Length
                $response.OutputStream.Write($buffer, 0, $buffer.Length)
            }
            "^/api/deploy/promotion/(options|reports|preview|diff|confirm|status|recover)$" {
                $action = $Matches[1]
                $expectedMethod = if ($action -eq "status") { "GET" } else { "POST" }
                if ($method -ne $expectedMethod) {
                    $response.StatusCode = 405; Send-Json $response @{ error = "Method not allowed" }; continue
                }
                $promotionRequest = $null
                if ($method -eq "POST") {
                    $bodyText = Read-RebindRequestText -Stream $request.InputStream -DeclaredLength $request.ContentLength64
                    if (-not $bodyText.Ok) {
                        $response.StatusCode = $bodyText.StatusCode; Send-Json $response @{ error = $bodyText.Error }; continue
                    }
                    try { $promotionRequest = ConvertFrom-Json -InputObject $bodyText.Text -ErrorAction Stop } catch {}
                    if ($promotionRequest -isnot [System.Management.Automation.PSCustomObject]) {
                        $response.StatusCode = 400; Send-Json $response @{ error = "The request must be a JSON object." }; continue
                    }
                }
                $promotionResult = Invoke-PromotionRequest -Action $action -Request $promotionRequest -Paths $deployPaths
                $response.StatusCode = $promotionResult.Status
                Send-Json $response $promotionResult.Body
            }

            default {
                $response.StatusCode = 404
            }
        }
    } catch {
        # Never touches Rebind status: only the operation that holds rebind.lock writes it.
        $response.StatusCode = 500
        try { Send-Json $response @{ ok = $false; error = $_.Exception.Message } } catch { }
    } finally {
        $response.Close()
    }
}
