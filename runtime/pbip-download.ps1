# Downloads published semantic models and reports as PBIP folders through the Fabric
# getDefinition API. Used by Download PBIP (runtime\Invoke-DownloadRun.ps1) and by the
# snapshot that Deploy takes before it overwrites items (runtime\deploy-core.ps1).
# Files are written as the exact bytes the service returned. Nothing here signs in: the
# caller passes a Fabric API token.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.

. (Join-Path $PSScriptRoot "rebind-core.ps1")

$script:PbipFabricRoot = "https://api.fabric.microsoft.com/v1"
$script:PbipItemTimeoutSeconds = 600
$script:PbipDefinitionFormats = @{ SemanticModel = "TMDL"; Report = "PBIR" }
$script:PbipItemSegments = @{ SemanticModel = "semanticModels"; Report = "reports" }
$script:PbipGitIgnore = "**/.pbi/localSettings.json`n**/.pbi/cache.abf`n"

# Tests replace these two with fakes. Send returns @{ Status; Text; Headers; Error }.
# Kept when the file is loaded again (deploy-core.ps1 loads it too), so a sender set by a
# test survives.
if (-not (Test-Path variable:script:PbipSend)) { $script:PbipSend = $null }
if (-not (Test-Path variable:script:PbipSleep)) { $script:PbipSleep = { param([int]$Seconds) Start-Sleep -Seconds $Seconds } }

# ============================================================
# HTTP and JSON
# ============================================================
function ConvertFrom-PbipJson {
    # Windows PowerShell 5.1's ConvertFrom-Json refuses large texts (a report definition
    # can be tens of MB), so use the serializer with no length limit. Returns
    # dictionaries and object arrays.
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    Add-Type -AssemblyName System.Web.Extensions
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $serializer.MaxJsonLength = [int]::MaxValue
    $serializer.RecursionLimit = 256
    return $serializer.DeserializeObject($Text)
}

function Get-PbipValue {
    # Reads a key from a deserialized dictionary; $null when absent.
    param([AllowNull()][object]$Map, [string]$Key)

    if ($null -eq $Map -or $Map -isnot [System.Collections.IDictionary]) { return $null }
    $present = if ($Map.PSObject.Methods["ContainsKey"]) { $Map.ContainsKey($Key) } else { $Map.Contains($Key) }
    if ($present) { return $Map[$Key] }
    return $null
}

function Get-PbipHeader {
    param([AllowNull()][object]$Headers, [string]$Name)

    if ($null -eq $Headers) { return "" }
    try { return [string](@($Headers[$Name])[0]) } catch { return "" }
}

function Get-PbipRetryAfter {
    param([AllowNull()][object]$Headers, [int]$Default = 5)

    $seconds = 0
    if ([int]::TryParse((Get-PbipHeader $Headers "Retry-After"), [ref]$seconds)) {
        return [Math]::Min(60, [Math]::Max(1, $seconds))
    }
    return $Default
}

function Send-PbipRequest {
    # One Fabric request. Never throws for an HTTP error: the caller decides.
    param([string]$Method, [string]$Uri, [string]$Token)

    if ($script:PbipSend) { return & $script:PbipSend $Method $Uri $Token }
    $ProgressPreference = "SilentlyContinue"
    $request = @{
        Uri = $Uri
        Method = $Method
        Headers = @{ Authorization = "Bearer $Token" }
        UseBasicParsing = $true
        MaximumRedirection = 0
        TimeoutSec = 120
        ErrorAction = "Stop"
    }
    if ($Method -eq "POST") { $request.ContentType = "application/json"; $request.Body = "" }
    try {
        $response = Invoke-WebRequest @request
        return @{ Status = [int]$response.StatusCode; Text = [string]$response.Content; Headers = $response.Headers; Error = "" }
    } catch {
        $response = $_.Exception.Response
        $status = if ($response) { [int]$response.StatusCode } else { 0 }
        $headers = if ($response) { $response.Headers } else { $null }
        $message = Get-RebindSafeText $_.Exception.Message 300
        $detail = [string]$_.ErrorDetails.Message
        if ($detail) {
            try {
                $decoded = ConvertFrom-PbipJson $detail
                $serviceMessage = [string](Get-PbipValue $decoded "message")
                $code = [string](Get-PbipValue $decoded "errorCode")
                if ($serviceMessage) { $message = Get-RebindSafeText (($code, $serviceMessage | Where-Object { $_ }) -join ": ") 300 }
            } catch { }
        }
        return @{ Status = $status; Text = ""; Headers = $headers; Error = $message }
    }
}

# ============================================================
# Definitions
# ============================================================
function Test-PbipPartPath {
    # A definition part path must stay inside the item folder: relative, forward or back
    # slashes, no drive, no empty, "." or ".." segment.
    param([AllowNull()][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path.Length -gt 400) { return $false }
    if ($Path.StartsWith("/") -or $Path.StartsWith("\") -or $Path.Contains(":")) { return $false }
    if ($Path.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0) { return $false }
    foreach ($segment in $Path.Split(@('/', '\'))) {
        if (-not $segment -or $segment -eq "." -or $segment -eq "..") { return $false }
        if ($segment.Trim() -ne $segment -or $segment.EndsWith(".")) { return $false }
    }
    return $true
}

function Get-PbipItemLabel {
    param([string]$Type, [string]$Name)
    $kind = if ($Type -eq "SemanticModel") { "Semantic model" } else { "Report" }
    if ($Name) { return "$kind '$Name'" }
    return $kind
}

function Get-PbipFailureText {
    param([string]$Label, [hashtable]$Reply)

    $text = "$Label could not be downloaded"
    if ($Reply.Status) { $text += " (HTTP $($Reply.Status))" }
    if ($Reply.Error) { $text += ": $($Reply.Error)" }
    if ($Reply.Status -in @(401, 403)) {
        $text += ". Downloading needs write permission on the item, which means Contributor or higher in its workspace. An item with an encrypted sensitivity label also needs the rights to remove that label"
    }
    return "$text."
}

function Get-PbipItemDefinition {
    # Returns the definition parts of one item, following the long-running operation.
    # Throws with a readable reason on any failure or after the time limit.
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceId,
        [Parameter(Mandatory = $true)][string]$ItemId,
        [Parameter(Mandatory = $true)][ValidateSet("SemanticModel", "Report")][string]$Type,
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$Name = "",
        [int]$TimeoutSeconds = $script:PbipItemTimeoutSeconds
    )

    $label = Get-PbipItemLabel $Type $Name
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $start = "$script:PbipFabricRoot/workspaces/$WorkspaceId/$($script:PbipItemSegments[$Type])/$ItemId/getDefinition?format=$($script:PbipDefinitionFormats[$Type])"
    $method = "POST"
    $uri = $start
    $operationId = ""
    while ($true) {
        if ([DateTime]::UtcNow -gt $deadline) {
            throw "$label could not be downloaded: the service did not finish within $([int]($TimeoutSeconds / 60)) minutes."
        }
        $reply = Send-PbipRequest -Method $method -Uri $uri -Token $Token
        if ($reply.Status -eq 429) {
            & $script:PbipSleep (Get-PbipRetryAfter $reply.Headers 10)
            continue
        }
        if ($reply.Status -lt 200 -or $reply.Status -ge 300) { throw (Get-PbipFailureText $label $reply) }

        if (-not $operationId -and $reply.Status -eq 202) {
            $operationId = Get-PbipHeader $reply.Headers "x-ms-operation-id"
            if (-not (Test-RebindGuidText $operationId)) {
                $location = Get-PbipHeader $reply.Headers "Location"
                if ($location -match '/operations/([0-9a-fA-F-]{36})') { $operationId = $Matches[1] }
            }
            if (-not (Test-RebindGuidText $operationId)) { throw "$label could not be downloaded: the service accepted the request but returned no operation ID." }
            & $script:PbipSleep (Get-PbipRetryAfter $reply.Headers 5)
            $method = "GET"
            $uri = "$script:PbipFabricRoot/operations/$operationId"
            continue
        }

        $data = ConvertFrom-PbipJson $reply.Text
        if ($operationId -and $uri -notlike "*/result") {
            $state = [string](Get-PbipValue $data "status")
            if ($state -eq "Succeeded") {
                $uri = "$script:PbipFabricRoot/operations/$operationId/result"
                continue
            }
            if ($state -in @("NotStarted", "Running", "Undefined", "")) {
                & $script:PbipSleep (Get-PbipRetryAfter $reply.Headers 5)
                continue
            }
            $reason = [string](Get-PbipValue (Get-PbipValue $data "error") "message")
            if (-not $reason) { $reason = "the operation ended with status '$state'" }
            throw "$label could not be downloaded: $(Get-RebindSafeText $reason 300)."
        }

        $parts = @(Get-PbipValue (Get-PbipValue $data "definition") "parts")
        if ($parts.Count -eq 0 -or $null -eq $parts[0]) { throw "$label could not be downloaded: the service returned no definition parts." }
        return ,$parts
    }
}

function Save-PbipItemDefinition {
    # Downloads one item into Destination (its item folder, for example
    # ...\Sales.Report). Destination must not exist yet. Returns the file list with
    # SHA-256 hashes. A failure leaves no partial folder behind.
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceId,
        [Parameter(Mandatory = $true)][string]$ItemId,
        [Parameter(Mandatory = $true)][ValidateSet("SemanticModel", "Report")][string]$Type,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$Name = "",
        [int]$TimeoutSeconds = $script:PbipItemTimeoutSeconds
    )

    $label = Get-PbipItemLabel $Type $Name
    if ([System.IO.Directory]::Exists($Destination) -or [System.IO.File]::Exists($Destination)) {
        throw "$label could not be saved: $Destination already exists."
    }
    $started = [DateTime]::UtcNow
    $parts = Get-PbipItemDefinition -WorkspaceId $WorkspaceId -ItemId $ItemId -Type $Type -Token $Token -Name $Name -TimeoutSeconds $TimeoutSeconds

    $seen = @{}
    $decoded = New-Object System.Collections.ArrayList
    foreach ($part in $parts) {
        $path = [string](Get-PbipValue $part "path")
        if (-not (Test-PbipPartPath $path)) { throw "$label could not be saved: the service returned an unsafe file path ($(Get-RebindSafeText $path 120))." }
        $key = $path.Replace('\', '/').ToLowerInvariant()
        if ($seen.ContainsKey($key)) { throw "$label could not be saved: the service returned the file $path twice." }
        $seen[$key] = $true
        if ([string](Get-PbipValue $part "payloadType") -ne "InlineBase64") { throw "$label could not be saved: $path has an unsupported payload type." }
        try { $bytes = [Convert]::FromBase64String([string](Get-PbipValue $part "payload")) } catch {
            throw "$label could not be saved: $path is not valid base64."
        }
        [void]$decoded.Add([pscustomobject]@{ Path = $path.Replace('\', '/'); Bytes = $bytes })
    }

    $files = New-Object System.Collections.ArrayList
    try {
        [System.IO.Directory]::CreateDirectory($Destination) | Out-Null
        foreach ($entry in @($decoded | Sort-Object Path)) {
            $full = [System.IO.Path]::Combine($Destination, $entry.Path.Replace('/', '\'))
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($full)) | Out-Null
            [System.IO.File]::WriteAllBytes($full, $entry.Bytes)
            [void]$files.Add([pscustomobject][ordered]@{ path = $entry.Path; sha256 = (Get-RebindHash $entry.Bytes); bytes = $entry.Bytes.Length })
        }
    } catch {
        $reason = Get-RebindSafeText $_.Exception.Message 300
        try { Remove-PbipFolder $Destination } catch { }
        throw "$label could not be saved to disk: $reason"
    }
    return [pscustomobject][ordered]@{
        type = $Type; name = $Name; id = $ItemId; workspaceId = $WorkspaceId
        folder = [System.IO.Path]::GetFileName($Destination)
        fileCount = $files.Count
        bytes = [long](($files | Measure-Object -Property bytes -Sum).Sum)
        seconds = [int]([DateTime]::UtcNow - $started).TotalSeconds
        files = @($files)
    }
}

function Test-RebindGuidText {
    param([AllowNull()][string]$Value)
    $parsed = [Guid]::Empty
    return [Guid]::TryParse(([string]$Value).Trim(), [ref]$parsed)
}

function Remove-PbipFolder {
    # Deletes a folder, read-only files included.
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return }
    foreach ($file in [System.IO.Directory]::GetFiles($Path, "*", [System.IO.SearchOption]::AllDirectories)) {
        [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)
    }
    [System.IO.Directory]::Delete($Path, $true)
}

# ============================================================
# Project layout
# ============================================================
function Get-PbipFolderName {
    # A Windows-safe folder or file name from an item name.
    param([AllowNull()][string]$Name, [string]$Fallback = "Download")

    $text = ([string]$Name).Trim()
    foreach ($char in [System.IO.Path]::GetInvalidFileNameChars()) { $text = $text.Replace([string]$char, "_") }
    $text = $text.Trim().TrimEnd('.').Trim()
    if ($text -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') { $text = "_" + $text }
    if ($text.Length -gt 80) { $text = $text.Substring(0, 80).Trim() }
    if (-not $text) { $text = $Fallback }
    return $text
}

function ConvertTo-PbipProject {
    # Makes a folder of downloaded items open as a PBIP project. When the report and its
    # model are both present, the report's definition.pbir is pointed at the model folder
    # (byPath) and the service version is kept as definition.pbir.service. With ModelId,
    # that happens only when the report's connection names that model. Writes
    # <report>.pbip for a report, and the .gitignore Power BI Desktop would write.
    # Returns the report's binding: byPath, byConnection or "" (no report).
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$ReportFolder = "",
        [string]$ModelFolder = "",
        [string]$ModelId = ""
    )

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $binding = ""
    if ($ReportFolder) {
        $binding = "byConnection"
        $pbirPath = [System.IO.Path]::Combine($Root, $ReportFolder, "definition.pbir")
        if ($ModelFolder -and [System.IO.Directory]::Exists([System.IO.Path]::Combine($Root, $ModelFolder)) -and [System.IO.File]::Exists($pbirPath)) {
            $original = [System.IO.File]::ReadAllBytes($pbirPath)
            $pbir = ConvertFrom-PbipJson ($utf8.GetString($original).TrimStart([char]0xFEFF))
            $connection = [string](Get-PbipValue (Get-PbipValue (Get-PbipValue $pbir "datasetReference") "byConnection") "connectionString")
            $linkedId = if ($connection -match '(?i)semanticmodelid\s*=\s*([0-9a-f-]{36})') { $Matches[1] } else { "" }
            if (Get-PbipValue (Get-PbipValue $pbir "datasetReference") "byPath") {
                $binding = "byPath"
            } elseif (-not ($ModelId -and $linkedId -and $linkedId -ne $ModelId)) {
                $schema = [string](Get-PbipValue $pbir '$schema')
                $version = [string](Get-PbipValue $pbir "version")
                $rewritten = [ordered]@{}
                if ($schema) { $rewritten['$schema'] = $schema }
                $rewritten.version = if ($version) { $version } else { "4.0" }
                $rewritten.datasetReference = [ordered]@{ byPath = [ordered]@{ path = "../$ModelFolder" } }
                [System.IO.File]::WriteAllBytes("$pbirPath.service", $original)
                [System.IO.File]::WriteAllText($pbirPath, (ConvertTo-Json -InputObject $rewritten -Depth 5), $utf8)
                $binding = "byPath"
            }
        }
        $projectName = $ReportFolder -replace '\.Report$', ''
        $pbip = [ordered]@{
            '$schema' = "https://developer.microsoft.com/json-schemas/fabric/pbip/pbipProperties/1.0.0/schema.json"
            version = "1.0"
            artifacts = @([ordered]@{ report = [ordered]@{ path = $ReportFolder } })
            settings = [ordered]@{ enableAutoRecovery = $true }
        }
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Root, "$projectName.pbip"), (ConvertTo-Json -InputObject $pbip -Depth 6), $utf8)
    }
    $ignorePath = [System.IO.Path]::Combine($Root, ".gitignore")
    if (-not [System.IO.File]::Exists($ignorePath)) { [System.IO.File]::WriteAllText($ignorePath, $script:PbipGitIgnore, $utf8) }
    return $binding
}

# ============================================================
# Download PBIP operation
# ============================================================
# server.ps1 checks the request and resolves names (Get-PbipDownloadRequest,
# Resolve-PbipDownloadItem), then Start-PbipDownloadOperation runs
# runtime\Invoke-DownloadRun.ps1 in its own process. The worker owns download.lock and
# download-status.json for its whole run, so a download never waits for a Deploy.

function Get-PbipDownloadRequest {
    # Checks the page's request. Returns Ok, Error and the cleaned values.
    param([AllowNull()][object]$Body)

    $fail = { param([string]$Message) [pscustomobject]@{ Ok = $false; Error = $Message } }
    if ($null -eq $Body -or $Body -isnot [System.Management.Automation.PSCustomObject]) { return & $fail "The request must be a JSON object." }
    $workspaceId = ([string]$Body.workspaceId).Trim()
    $itemId = ([string]$Body.itemId).Trim()
    $itemType = ([string]$Body.itemType).Trim()
    $parent = ([string]$Body.parentFolder).Trim()
    if (-not (Test-RebindGuidText $workspaceId)) { return & $fail "Choose a workspace." }
    if (-not (Test-RebindGuidText $itemId)) { return & $fail "Choose a report or semantic model." }
    if ($itemType -cnotin @("Report", "SemanticModel")) { return & $fail "Choose a report or semantic model." }
    if (-not $parent) { return & $fail "Choose the folder to save the project in." }
    if ($parent.Length -gt 4096) { return & $fail "The folder path is too long." }
    if (-not [System.IO.Path]::IsPathRooted($parent) -or $parent.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0) {
        return & $fail "Use the full folder path, for example C:\Projects."
    }
    try { $parent = [System.IO.Path]::GetFullPath($parent).TrimEnd('\') } catch { return & $fail "The folder path is not valid." }
    if ($parent.Length -eq 2 -and $parent.EndsWith(":")) { $parent += "\" }
    if (-not [System.IO.Directory]::Exists($parent)) { return & $fail "The folder does not exist: $(Get-RebindSafeText $parent)" }
    return [pscustomobject]@{ Ok = $true; Error = ""; WorkspaceId = $workspaceId.ToLowerInvariant(); ItemId = $itemId.ToLowerInvariant(); ItemType = $itemType; ParentFolder = $parent }
}

function Resolve-PbipDownloadItem {
    # Server side, with refresh-catalog.ps1 initialised: the item's name and, for a report,
    # its semantic model (which may live in another workspace). Returns Ok, StatusCode,
    # Error and Payload.
    param([Parameter(Mandatory = $true)][object]$Request)

    $items = Get-RefreshCatalogWorkspaceItems -WorkspaceId $Request.WorkspaceId
    $workspaceName = ""
    try { $workspaceName = [string](Get-RefreshWorkspaceLabel $Request.WorkspaceId) } catch { }
    if ($workspaceName -eq "Workspace name unavailable") { $workspaceName = "" }
    $payload = [ordered]@{
        WorkspaceId = $Request.WorkspaceId; WorkspaceName = $workspaceName
        ItemId = $Request.ItemId; ItemType = $Request.ItemType; ItemName = ""
        ModelId = ""; ModelWorkspaceId = ""; ModelName = ""
        ParentFolder = $Request.ParentFolder
    }
    if ($Request.ItemType -eq "Report") {
        $report = @($items.reports | Where-Object { [string]$_.id -eq $Request.ItemId }) | Select-Object -First 1
        if ($null -eq $report) { return [pscustomobject]@{ Ok = $false; StatusCode = 404; Error = "The report was not found in this workspace. Choose it again."; Payload = $null } }
        $payload.ItemName = [string]$report.name
        if (Test-RebindGuidText $report.datasetId) {
            $payload.ModelId = ([string]$report.datasetId).ToLowerInvariant()
            $payload.ModelWorkspaceId = if (Test-RebindGuidText $report.datasetWorkspaceId) { ([string]$report.datasetWorkspaceId).ToLowerInvariant() } else { $Request.WorkspaceId }
            $modelList = $items.semanticModels
            if ($payload.ModelWorkspaceId -ne $Request.WorkspaceId) {
                try { $modelList = (Get-RefreshCatalogWorkspaceItems -WorkspaceId $payload.ModelWorkspaceId).semanticModels } catch { $modelList = @() }
            }
            $model = @($modelList | Where-Object { [string]$_.id -eq $payload.ModelId }) | Select-Object -First 1
            if ($model) { $payload.ModelName = [string]$model.name }
        }
    } else {
        $model = @($items.semanticModels | Where-Object { [string]$_.id -eq $Request.ItemId }) | Select-Object -First 1
        if ($null -eq $model) { return [pscustomobject]@{ Ok = $false; StatusCode = 404; Error = "The semantic model was not found in this workspace. Choose it again."; Payload = $null } }
        $payload.ItemName = [string]$model.name
    }
    return [pscustomobject]@{ Ok = $true; StatusCode = 200; Error = ""; Payload = $payload }
}

function Start-PbipDownloadOperation {
    # Starts the worker and waits until it owns the status. Returns StatusCode and Body.
    # The token travels only in the child's environment.
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Payload,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][hashtable]$Paths,
        [int]$TimeoutSeconds = 30
    )

    if (Test-RebindLockHeld -Path $Paths.LockFile) {
        return @{ StatusCode = 409; Body = @{ ok = $false; error = "A download is already running" } }
    }
    $operationId = [Guid]::NewGuid().ToString("N")
    $payloadDir = if ($Paths.PayloadDir) { [string]$Paths.PayloadDir } else { [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "PowerBIControlPanel-download") }
    [System.IO.Directory]::CreateDirectory($payloadDir) | Out-Null
    $payloadPath = [System.IO.Path]::Combine($payloadDir, "$operationId.payload.json")
    Write-RebindJsonAtomic -Path $payloadPath -Json (ConvertTo-Json -InputObject $Payload -Depth 6 -Compress)

    $arguments = @(
        "-NoProfile"
        "-ExecutionPolicy Bypass"
        "-WindowStyle Hidden"
        "-File $(ConvertTo-RebindProcessArgument $Paths.RunnerPath)"
        "-OperationId $operationId"
        "-PayloadPath $(ConvertTo-RebindProcessArgument $payloadPath)"
        "-StatusFile $(ConvertTo-RebindProcessArgument $Paths.StatusFile)"
        "-LockFile $(ConvertTo-RebindProcessArgument $Paths.LockFile)"
    )
    if ($Paths.ErrorLogPath) { $arguments += "-ErrorLogPath $(ConvertTo-RebindProcessArgument $Paths.ErrorLogPath)" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = $arguments -join " "
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables["POWERBI_DOWNLOAD_FABRIC_TOKEN"] = $Token
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
    } catch {
        try { [System.IO.File]::Delete($payloadPath) } catch { }
        return @{ StatusCode = 500; Body = @{ ok = $false; error = "The download could not be started: $(Get-RebindSafeText $_.Exception.Message 200)" } }
    } finally {
        $psi.EnvironmentVariables.Remove("POWERBI_DOWNLOAD_FABRIC_TOKEN")
    }
    $wait = Wait-RebindWorkerOwnership -StatusFile $Paths.StatusFile -OperationId $operationId -Process $process -TimeoutSeconds $TimeoutSeconds
    if ($wait.Result -ne "Owned") { try { [System.IO.File]::Delete($payloadPath) } catch { } }
    switch ($wait.Result) {
        "Owned" { return @{ StatusCode = 200; Body = @{ ok = $true; operationId = $operationId } } }
        "Busy" { return @{ StatusCode = 409; Body = @{ ok = $false; error = "A download is already running" } } }
        "Exited" { return @{ StatusCode = 500; Body = @{ ok = $false; error = "The download stopped before it started (exit code $($wait.ExitCode)). See logs\download-worker-errors.log." } } }
        default { return @{ StatusCode = 504; Body = @{ ok = $false; operationId = $operationId; error = "The download did not report within $TimeoutSeconds seconds. Check its status before starting again." } } }
    }
}

function Test-PbipFolderEmpty {
    param([Parameter(Mandatory = $true)][string]$Path)
    foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($Path)) { return $false }
    return $true
}

function Invoke-PbipDownloadWorker {
    # Returns 0 when the run finished (the status says whether it succeeded), 1 on an
    # unexpected error, 3 when another download holds the lock (nothing was done). The
    # project is built in a hidden folder beside the target and moved into place only
    # when complete, so a failed run leaves nothing at the target path.
    param(
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$PayloadPath,
        [Parameter(Mandatory = $true)][string]$StatusFile,
        [Parameter(Mandatory = $true)][string]$LockFile,
        [string]$ErrorLogPath = "",
        [string]$Token = ""
    )

    $ErrorActionPreference = "Stop"
    $lock = Enter-RebindLock -Path $LockFile -OperationId $OperationId -Kind "download" -Attempts 10
    if ($null -eq $lock) {
        Write-RebindErrorLog $ErrorLogPath "Download $OperationId not started: another download holds the lock"
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        return 3
    }

    $state = [ordered]@{
        operationId = $OperationId
        kind = "download"
        ownerPid = $PID
        phase = "starting"
        running = $true
        error = ""
        logs = New-Object System.Collections.ArrayList
        item = $null
        result = $null
        startedAt = (Get-Date).ToUniversalTime().ToString("o")
        finishedAt = ""
    }
    $writer = New-RebindStatusWriter -Path $StatusFile -State $state
    $temp = ""
    try {
        $payloadText = Read-RebindSharedText -Path $PayloadPath
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        $p = ConvertFrom-Json -InputObject $payloadText -ErrorAction Stop
        $type = [string]$p.ItemType
        $state.item = [ordered]@{ type = $type; name = [string]$p.ItemName; workspaceName = [string]$p.WorkspaceName }
        $state.phase = "downloading"
        Save-RebindStatus $writer
        $kind = if ($type -eq "Report") { "report" } else { "semantic model" }
        $from = if ($p.WorkspaceName) { " from workspace '$($p.WorkspaceName)'" } else { "" }
        Add-RebindLog $writer "Download $kind '$($p.ItemName)'$from as a PBIP project."
        if ([string]::IsNullOrWhiteSpace($Token)) { throw "No Fabric token was handed to the download. Sign in and try again." }

        $projectName = Get-PbipFolderName ([string]$p.ItemName)
        $parent = [string]$p.ParentFolder
        $target = [System.IO.Path]::Combine($parent, $projectName)
        if ([System.IO.File]::Exists($target)) { throw "A file named '$projectName' already exists in $parent. Nothing was written." }
        if ([System.IO.Directory]::Exists($target) -and -not (Test-PbipFolderEmpty $target)) {
            throw "The folder $target already exists and is not empty. Nothing was written. Choose another folder, or move or rename the existing one."
        }
        $temp = [System.IO.Path]::Combine($parent, ".$projectName.download-$($OperationId.Substring(0, 8))")
        if ([System.IO.Directory]::Exists($temp)) { Remove-PbipFolder $temp }
        [System.IO.Directory]::CreateDirectory($temp) | Out-Null

        $saved = New-Object System.Collections.ArrayList
        $reportFolder = ""
        $modelFolder = ""
        $warning = ""
        if ($type -eq "Report") {
            $reportFolder = "$projectName.Report"
            Add-RebindLog $writer "Downloading the report. A large report can take a few minutes."
            $item = Save-PbipItemDefinition -WorkspaceId ([string]$p.WorkspaceId) -ItemId ([string]$p.ItemId) -Type Report -Destination ([System.IO.Path]::Combine($temp, $reportFolder)) -Token $Token -Name ([string]$p.ItemName)
            [void]$saved.Add($item)
            Add-RebindLog $writer "  Report: $($item.fileCount) files in $($item.seconds) s."
            if (Test-RebindGuidText $p.ModelId) {
                $modelName = if ($p.ModelName) { [string]$p.ModelName } else { [string]$p.ItemName }
                $candidate = (Get-PbipFolderName $modelName) + ".SemanticModel"
                Add-RebindLog $writer "Downloading its semantic model '$modelName'."
                try {
                    $item = Save-PbipItemDefinition -WorkspaceId ([string]$p.ModelWorkspaceId) -ItemId ([string]$p.ModelId) -Type SemanticModel -Destination ([System.IO.Path]::Combine($temp, $candidate)) -Token $Token -Name $modelName
                    [void]$saved.Add($item)
                    $modelFolder = $candidate
                    Add-RebindLog $writer "  Semantic model: $($item.fileCount) files in $($item.seconds) s."
                } catch {
                    $warning = "The semantic model could not be downloaded, so the report stays connected to the published model (a live connection). $(Get-RebindSafeText $_.Exception.Message 500)"
                    Add-RebindLog $writer "WARNING: $warning"
                }
            } else {
                $warning = "The report's semantic model could not be identified, so only the report was saved. It stays connected to the published model (a live connection)."
                Add-RebindLog $writer "WARNING: $warning"
            }
        } else {
            $modelFolder = "$projectName.SemanticModel"
            Add-RebindLog $writer "Downloading the semantic model."
            $item = Save-PbipItemDefinition -WorkspaceId ([string]$p.WorkspaceId) -ItemId ([string]$p.ItemId) -Type SemanticModel -Destination ([System.IO.Path]::Combine($temp, $modelFolder)) -Token $Token -Name ([string]$p.ItemName)
            [void]$saved.Add($item)
            Add-RebindLog $writer "  Semantic model: $($item.fileCount) files in $($item.seconds) s."
        }

        $binding = ConvertTo-PbipProject -Root $temp -ReportFolder $reportFolder -ModelFolder $modelFolder -ModelId ([string]$p.ModelId)
        if ([System.IO.Directory]::Exists($target)) {
            if (-not (Test-PbipFolderEmpty $target)) { throw "The folder $target was filled by something else during the download. Nothing was moved into it." }
            [System.IO.Directory]::Delete($target)
        }
        [System.IO.Directory]::Move($temp, $target)
        $temp = ""

        $files = [int](($saved | Measure-Object -Property fileCount -Sum).Sum)
        $pbipFile = if ($reportFolder) { [System.IO.Path]::Combine($target, "$projectName.pbip") } else { "" }
        $state.result = [ordered]@{
            path = $target; pbipFile = $pbipFile; files = $files; binding = $binding
            modelSaved = [bool]$modelFolder; reportSaved = [bool]$reportFolder; warning = $warning
        }
        Add-RebindLog $writer "=== DOWNLOADED ==="
        Add-RebindLog $writer "Saved $files files to $target"
        if ($binding -eq "byPath") {
            Add-RebindLog $writer "Open $projectName.pbip in Power BI Desktop. The report is linked to the downloaded model; the original connection is kept in definition.pbir.service."
        } elseif ($reportFolder) {
            Add-RebindLog $writer "Open $projectName.pbip in Power BI Desktop. The report connects live to the published model."
        } else {
            Add-RebindLog $writer "Power BI Desktop opens a project through a report, so open this model with a report that points at it, or publish it with the Deploy tab."
        }
        Add-RebindLog $writer "The download holds the definitions only: no data and no credentials."
        Set-RebindPhase $writer "done"
        return 0
    } catch {
        $message = Get-RebindSafeText $_.Exception.Message 1000
        Write-RebindErrorLog $ErrorLogPath "Download $OperationId failed: $message"
        try {
            $state.error = $message
            Add-RebindLog $writer "=== FAILED ==="
            Add-RebindLog $writer $message
            Set-RebindPhase $writer "failed"
        } catch { }
        return 0
    } finally {
        $state.finishedAt = (Get-Date).ToUniversalTime().ToString("o")
        if ($temp -and [System.IO.Directory]::Exists($temp)) {
            try { Remove-PbipFolder $temp } catch {
                try { Add-RebindLog $writer "WARNING: the temporary folder could not be deleted: $temp" } catch { }
            }
        }
        try { Save-RebindStatus $writer } catch { }
        $lock.Dispose()
    }
}

function Initialize-PbipDownloadStatus {
    # Server startup: a live worker keeps its status; a record still marked running
    # without one becomes "interrupted".
    param([Parameter(Mandatory = $true)][hashtable]$Paths)

    $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId "startup" -Kind "server" -Attempts 3
    if ($null -eq $lock) { return "WorkerActive" }
    try {
        $status = Read-RebindStatus -Path $Paths.StatusFile
        if (-not $status.Exists -or -not $status.Readable) {
            Write-RebindJsonAtomic -Path $Paths.StatusFile -Value ([ordered]@{ operationId = ""; phase = "idle"; running = $false; error = ""; logs = @() })
            return "Idle"
        }
        if ($status.State.running -eq $true) {
            Set-PbipDownloadInterruptedState -StatusFile $Paths.StatusFile -State $status.State
            return "Interrupted"
        }
        return "Kept"
    } finally {
        $lock.Dispose()
    }
}

function Set-PbipDownloadInterruptedState {
    param([Parameter(Mandatory = $true)][string]$StatusFile, [Parameter(Mandatory = $true)][object]$State)

    Set-RebindStateValue $State "running" $false
    Set-RebindStateValue $State "phase" "failed"
    Set-RebindStateValue $State "interrupted" $true
    Set-RebindStateValue $State "error" "The download stopped before it finished. Nothing was moved into the target folder; a hidden folder named '.<name>.download-...' beside it may hold a partial copy and can be deleted."
    Write-RebindJsonAtomic -Path $StatusFile -Value $State
}

function Get-PbipDownloadStatusResponse {
    # Status for the page. A record marked running whose worker is gone is converted to
    # "interrupted" once, under the lock.
    param([Parameter(Mandatory = $true)][hashtable]$Paths)

    $status = Read-RebindStatus -Path $Paths.StatusFile
    if (-not $status.Exists) { return @{ StatusCode = 200; Body = @{ operationId = ""; phase = "idle"; running = $false; error = ""; logs = @() } } }
    if (-not $status.Readable) { return @{ StatusCode = 503; Body = @{ ok = $false; phase = "unknown"; error = "The download status could not be read" } } }
    $state = $status.State
    if ($state.running -eq $true) {
        $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId "status" -Kind "server"
        if ($null -ne $lock) {
            try {
                $again = Read-RebindStatus -Path $Paths.StatusFile
                if ($again.Readable -and $again.State -and $again.State.running -eq $true -and [string]$again.State.operationId -eq [string]$state.operationId) {
                    Set-PbipDownloadInterruptedState -StatusFile $Paths.StatusFile -State $again.State
                }
                if ($again.Readable -and $again.State) { $state = $again.State }
            } finally {
                $lock.Dispose()
            }
        }
    }
    return @{ StatusCode = 200; Body = $state }
}
