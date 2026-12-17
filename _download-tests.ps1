# Offline tests for Download PBIP and the shared definition download engine
# (runtime\pbip-download.ps1). Fabric is an in-memory fake; nothing signs in and nothing
# leaves this process. Disposable folders are made in %TEMP%.
#
# Run: powershell -ExecutionPolicy Bypass -File _download-tests.ps1

$ErrorActionPreference = "Stop"
$script:checks = 0
function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock]$Block, [string]$Pattern, [string]$Message)
    $thrown = $null
    try { & $Block } catch { $thrown = $_.Exception.Message }
    Assert ($null -ne $thrown -and $thrown -match $Pattern) "$Message (got: $thrown)"
}

. (Join-Path $PSScriptRoot "runtime\pbip-download.ps1")

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("download-tests-" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($root) | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

$W = "00000000-0000-0000-0000-000000000a01"
$W2 = "00000000-0000-0000-0000-000000000a02"
$R1 = "00000000-0000-0000-0000-000000000b01"
$M1 = "00000000-0000-0000-0000-000000000c01"
$OP = "00000000-0000-0000-0000-0000000000f1"
$TOKEN = "eyJfake.eyJfake.sig"

function ConvertTo-B64([byte[]]$Bytes) { return [Convert]::ToBase64String($Bytes) }
function New-Part([string]$Path, [string]$Text, [switch]$Bom) {
    $bytes = $utf8.GetBytes($Text)
    if ($Bom) { $bytes = [byte[]](0xEF, 0xBB, 0xBF) + $bytes }
    return @{ path = $Path; payload = (ConvertTo-B64 $bytes); payloadType = "InlineBase64" }
}
function New-Definition([object[]]$Parts) { return (ConvertTo-Json -InputObject @{ definition = @{ parts = @($Parts) } } -Depth 6 -Compress) }

$modelParts = @(
    (New-Part ".platform" '{"metadata":{"type":"SemanticModel","displayName":"Sales"},"config":{"version":"2.0","logicalId":"00000000-0000-0000-0000-00000000f001"}}'),
    (New-Part "definition.pbism" '{"version":"4.0","settings":{}}'),
    (New-Part "definition/model.tmdl" "model Model`n`tculture: en-US`n" -Bom),
    (New-Part "definition/tables/Sales.tmdl" "table Sales`n")
)
$reportPbir = '{"$schema":"https://developer.microsoft.com/json-schemas/fabric/item/report/definitionProperties/2.0.0/schema.json","version":"4.0","datasetReference":{"byConnection":{"connectionString":"Data Source=powerbi://api.powerbi.com/v1.0/myorg/WS;semanticmodelid=' + $M1 + '"}}}'
$reportParts = @(
    (New-Part ".platform" '{"metadata":{"type":"Report","displayName":"Sales"},"config":{"version":"2.0","logicalId":"00000000-0000-0000-0000-00000000f002"}}'),
    (New-Part "definition.pbir" $reportPbir),
    (New-Part "definition/report.json" '{"themeCollection":{}}'),
    (New-Part "definition/pages/p1/page.json" '{"name":"p1","displayName":"Page 1"}')
)

# --- the fake service ------------------------------------------------------------------
# Routes: key "METHOD url-fragment" -> queue of replies. Each reply is a hashtable with
# Status, Text, Headers. Every request is recorded.
$script:routes = @{}
$script:requests = New-Object System.Collections.ArrayList
$script:sleeps = New-Object System.Collections.ArrayList
function Set-Route([string]$Key, [object[]]$Replies) { $script:routes[$Key] = New-Object System.Collections.ArrayList(, $Replies) }
function Reset-Fake { $script:routes = @{}; $script:requests.Clear(); $script:sleeps.Clear() }
$script:PbipSend = {
    param([string]$Method, [string]$Uri, [string]$Token)
    [void]$script:requests.Add("$Method $Uri")
    if ($Token -ne $TOKEN) { return @{ Status = 401; Text = ""; Headers = @{}; Error = "bad token" } }
    foreach ($key in $script:routes.Keys) {
        $parts = $key.Split(" ", 2)
        if ($parts[0] -eq $Method -and $Uri.Contains($parts[1])) {
            $queue = $script:routes[$key]
            if ($queue.Count -eq 0) { throw "fake: no reply left for $key" }
            $next = $queue[0]
            if ($queue.Count -gt 1) { $queue.RemoveAt(0) }
            if (-not $next.Headers) { $next.Headers = @{} }
            if (-not $next.Error) { $next.Error = "" }
            return $next
        }
    }
    return @{ Status = 404; Text = ""; Headers = @{}; Error = "fake: no route for $Method $Uri" }
}
$script:PbipSleep = { param([int]$Seconds) [void]$script:sleeps.Add($Seconds) }

function Route-Immediate([string]$Segment, [string]$Id, [object[]]$Parts) {
    Set-Route "POST /$Segment/$Id/getDefinition" @(@{ Status = 200; Text = (New-Definition $Parts) })
}
function Route-Operation([string]$Segment, [string]$Id, [object[]]$Parts, [string]$Op = $OP) {
    Set-Route "POST /$Segment/$Id/getDefinition" @(@{ Status = 202; Text = ""; Headers = @{ "x-ms-operation-id" = $Op; "Retry-After" = "3" } })
    Set-Route "GET /operations/$Op/result" @(@{ Status = 200; Text = (New-Definition $Parts) })
    Set-Route "GET /operations/$Op" @(@{ Status = 200; Text = '{"status":"Running"}'; Headers = @{ "Retry-After" = "2" } }, @{ Status = 200; Text = '{"status":"Succeeded"}' })
}

try {
    # --- part paths --------------------------------------------------------------------
    foreach ($bad in @("", "..\x", "a/../b", "/abs", "\abs", "C:\x", "a//b", "a/./b", "x/trailing.", " lead", "a:b")) {
        Assert (-not (Test-PbipPartPath $bad)) "unsafe part path '$bad' is refused"
    }
    foreach ($good in @(".platform", "definition.pbir", "definition/pages/p1/page.json", ".pbi/editorSettings.json", "StaticResources/RegisteredResources/logo 1.png")) {
        Assert (Test-PbipPartPath $good) "part path '$good' is accepted"
    }

    # --- 200 reply: exact bytes, BOM kept, hashes --------------------------------------
    Reset-Fake
    Route-Immediate "semanticModels" $M1 $modelParts
    $dest = Join-Path $root "a\Sales.SemanticModel"
    $saved = Save-PbipItemDefinition -WorkspaceId $W -ItemId $M1 -Type SemanticModel -Destination $dest -Token $TOKEN -Name "Sales"
    Assert ($saved.fileCount -eq 4) "200 reply writes every part"
    Assert ($script:requests[0] -like "POST */workspaces/$W/semanticModels/$M1/getDefinition?format=TMDL") "model asks for TMDL"
    $modelBytes = [System.IO.File]::ReadAllBytes((Join-Path $dest "definition\model.tmdl"))
    Assert ($modelBytes[0] -eq 0xEF -and $modelBytes[1] -eq 0xBB -and $modelBytes[2] -eq 0xBF) "a part that starts with a BOM keeps it"
    Assert ((ConvertTo-B64 $modelBytes) -eq $modelParts[2].payload) "written bytes equal the decoded payload"
    $hash = ($saved.files | Where-Object path -eq "definition/model.tmdl").sha256
    Assert ($hash -eq (Get-RebindHash $modelBytes)) "the returned hash matches the file"
    Assert ([System.IO.File]::Exists((Join-Path $dest ".platform"))) ".platform is written"

    # --- 202 reply, operation polling, Retry-After -------------------------------------
    Reset-Fake
    Route-Operation "reports" $R1 $reportParts
    $dest = Join-Path $root "b\Sales.Report"
    $saved = Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination $dest -Token $TOKEN -Name "Sales"
    Assert ($saved.fileCount -eq 4) "202 reply writes every part after the operation succeeds"
    Assert ($script:requests[0] -like "*reports/$R1/getDefinition?format=PBIR") "report asks for PBIR"
    Assert (@($script:requests | Where-Object { $_ -like "GET */operations/$OP" }).Count -eq 2) "the operation is polled until it succeeds"
    Assert (@($script:requests | Where-Object { $_ -like "GET */operations/$OP/result" }).Count -eq 1) "the result is read once"
    Assert ($script:sleeps[0] -eq 3 -and $script:sleeps[1] -eq 2) "Retry-After decides the waits"

    # --- Location header instead of x-ms-operation-id ----------------------------------
    Reset-Fake
    Set-Route "POST /reports/$R1/getDefinition" @(@{ Status = 202; Text = ""; Headers = @{ "Location" = "https://api.fabric.microsoft.com/v1/operations/$OP" } })
    Set-Route "GET /operations/$OP/result" @(@{ Status = 200; Text = (New-Definition $reportParts) })
    Set-Route "GET /operations/$OP" @(@{ Status = 200; Text = '{"status":"Succeeded"}' })
    $saved = Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $root "c\Sales.Report") -Token $TOKEN
    Assert ($saved.fileCount -eq 4) "the operation ID is read from Location when the ID header is missing"

    # --- 429 then success ---------------------------------------------------------------
    Reset-Fake
    Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 429; Text = ""; Headers = @{ "Retry-After" = "7" } }, @{ Status = 200; Text = (New-Definition $modelParts) })
    $saved = Save-PbipItemDefinition -WorkspaceId $W -ItemId $M1 -Type SemanticModel -Destination (Join-Path $root "d\Sales.SemanticModel") -Token $TOKEN
    Assert ($saved.fileCount -eq 4 -and $script:sleeps[0] -eq 7) "429 waits Retry-After and retries"

    # --- failures leave nothing behind --------------------------------------------------
    Reset-Fake
    Set-Route "POST /reports/$R1/getDefinition" @(@{ Status = 202; Text = ""; Headers = @{ "x-ms-operation-id" = $OP } })
    Set-Route "GET /operations/$OP" @(@{ Status = 200; Text = '{"status":"Failed","error":{"errorCode":"X","message":"Definition is not available"}}' })
    $dest = Join-Path $root "e\Sales.Report"
    Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination $dest -Token $TOKEN -Name "Sales" } "Report 'Sales' could not be downloaded: Definition is not available" "a failed operation names the item and the reason"
    Assert (-not [System.IO.Directory]::Exists($dest)) "a failed operation writes nothing"

    Reset-Fake
    Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 403; Text = ""; Error = "InsufficientPrivileges: no" })
    Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $M1 -Type SemanticModel -Destination (Join-Path $root "f\X") -Token $TOKEN } "HTTP 403.*Contributor" "403 explains the permission needed"

    Reset-Fake
    Set-Route "POST /reports/$R1/getDefinition" @(@{ Status = 202; Text = ""; Headers = @{ "x-ms-operation-id" = $OP } })
    Set-Route "GET /operations/$OP" @(@{ Status = 200; Text = '{"status":"Running"}' })
    Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $root "g\X") -Token $TOKEN -TimeoutSeconds 0 } "did not finish within" "the time limit stops a run that never finishes"

    foreach ($unsafe in @("..\evil.txt", "C:\evil.txt", "a/../../evil.txt")) {
        Reset-Fake
        Route-Immediate "reports" $R1 @($reportParts[0], (New-Part $unsafe "x"))
        $dest = Join-Path $root ("h" + [Guid]::NewGuid().ToString("N").Substring(0, 6) + "\Sales.Report")
        Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination $dest -Token $TOKEN } "unsafe file path" "unsafe part path '$unsafe' stops the download"
        Assert (-not [System.IO.Directory]::Exists($dest)) "unsafe part path '$unsafe' writes nothing"
    }
    Assert (-not [System.IO.File]::Exists((Join-Path $root "evil.txt"))) "nothing is written outside the item folder"

    Reset-Fake
    Route-Immediate "reports" $R1 @($reportParts[0], $reportParts[0])
    Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $root "i\X") -Token $TOKEN } "twice" "a repeated part is refused"

    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    $exists = Join-Path $root "j\Sales.Report"
    [System.IO.Directory]::CreateDirectory($exists) | Out-Null
    Assert-Throws { Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination $exists -Token $TOKEN } "already exists" "an existing destination is never overwritten"
    Assert ($script:requests.Count -eq 0) "an existing destination is refused before any request"

    # --- large definition (beyond ConvertFrom-Json's 2 MB limit in PowerShell 5.1) -----
    Reset-Fake
    $big = New-Object byte[] (3 * 1024 * 1024)
    (New-Object System.Random 7).NextBytes($big)
    Route-Immediate "reports" $R1 @($reportParts[0], @{ path = "StaticResources/RegisteredResources/big.bin"; payload = (ConvertTo-B64 $big); payloadType = "InlineBase64" })
    $saved = Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $root "k\Sales.Report") -Token $TOKEN
    Assert ($saved.bytes -gt $big.Length) "a definition of several MB is read and written"

    # --- project layout ---------------------------------------------------------------
    $project = Join-Path $root "p"
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Route-Immediate "semanticModels" $M1 $modelParts
    Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $project "Sales.Report") -Token $TOKEN | Out-Null
    Save-PbipItemDefinition -WorkspaceId $W -ItemId $M1 -Type SemanticModel -Destination (Join-Path $project "Sales Model.SemanticModel") -Token $TOKEN | Out-Null
    $binding = ConvertTo-PbipProject -Root $project -ReportFolder "Sales.Report" -ModelFolder "Sales Model.SemanticModel"
    Assert ($binding -eq "byPath") "report and model together become byPath"
    $pbir = ConvertFrom-PbipJson ([System.IO.File]::ReadAllText((Join-Path $project "Sales.Report\definition.pbir")))
    Assert ($pbir.datasetReference.byPath.path -eq "../Sales Model.SemanticModel") "definition.pbir points at the model folder"
    Assert ($pbir['$schema'] -like "*definitionProperties/2.0.0*" -and $pbir.version -eq "4.0") "schema and version are kept"
    Assert ([System.IO.File]::ReadAllText((Join-Path $project "Sales.Report\definition.pbir.service")) -eq $reportPbir) "the service version is kept beside it"
    $pbip = ConvertFrom-PbipJson ([System.IO.File]::ReadAllText((Join-Path $project "Sales.pbip")))
    Assert ($pbip.artifacts[0].report.path -eq "Sales.Report") "the .pbip points at the report"
    Assert ([System.IO.File]::Exists((Join-Path $project ".gitignore"))) ".gitignore is written"
    foreach ($file in @("Sales.pbip", "Sales.Report\definition.pbir", ".gitignore")) {
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $project $file))
        Assert (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) "$file has no BOM"
    }

    . (Join-Path $PSScriptRoot "runtime\deploy-core.ps1")
    $read = Get-DeployProject $project
    Assert ($read.Ok) "Deploy reads the download as a project ($($read.Error))"
    $readReport = $read.Items | Where-Object type -eq "Report"
    Assert ($readReport.binding -eq "byPath" -and $readReport.modelFolder -eq "Sales Model.SemanticModel") "Deploy pairs the report with the downloaded model"

    $other = Join-Path $root "p2"
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Route-Immediate "semanticModels" $M1 $modelParts
    Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $other "Sales.Report") -Token $TOKEN | Out-Null
    Save-PbipItemDefinition -WorkspaceId $W -ItemId $M1 -Type SemanticModel -Destination (Join-Path $other "Sales.SemanticModel") -Token $TOKEN | Out-Null
    Assert ((ConvertTo-PbipProject -Root $other -ReportFolder "Sales.Report" -ModelFolder "Sales.SemanticModel" -ModelId $W2) -eq "byConnection") "a report is not linked to a model its connection does not name"
    Assert ([System.IO.File]::Exists((Join-Path $other "Sales.pbip"))) "the .pbip is still written"
    Assert ((ConvertTo-PbipProject -Root (Join-Path $root "p") -ReportFolder "Sales.Report" -ModelFolder "Sales Model.SemanticModel" -ModelId $M1) -eq "byPath") "a report is linked to the model its connection names"
    Assert ([System.IO.File]::ReadAllText((Join-Path $root "p\Sales.Report\definition.pbir.service")) -eq $reportPbir) "running it again keeps the service version"

    $alone = Join-Path $root "q"
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Save-PbipItemDefinition -WorkspaceId $W -ItemId $R1 -Type Report -Destination (Join-Path $alone "Sales.Report") -Token $TOKEN | Out-Null
    Assert ((ConvertTo-PbipProject -Root $alone -ReportFolder "Sales.Report") -eq "byConnection") "a report without its model stays byConnection"
    Assert ([System.IO.File]::ReadAllText((Join-Path $alone "Sales.Report\definition.pbir")) -eq $reportPbir) "its definition.pbir is unchanged"
    Assert (-not [System.IO.File]::Exists((Join-Path $alone "Sales.Report\definition.pbir.service"))) "no .service copy when nothing was rewritten"

    $modelOnly = Join-Path $root "r"
    [System.IO.Directory]::CreateDirectory($modelOnly) | Out-Null
    Assert ((ConvertTo-PbipProject -Root $modelOnly -ModelFolder "Sales.SemanticModel") -eq "") "a model alone has no report binding"
    Assert (@(Get-ChildItem -LiteralPath $modelOnly -Filter *.pbip).Count -eq 0) "a model alone gets no .pbip (a .pbip can only point at a report)"

    # --- folder names -------------------------------------------------------------------
    Assert ((Get-PbipFolderName 'Sales: Q1/Q2 <draft>?') -eq 'Sales_ Q1_Q2 _draft__') "invalid file name characters are replaced"
    Assert ((Get-PbipFolderName "CON") -eq "_CON") "reserved device names are avoided"
    Assert ((Get-PbipFolderName "  ...  ") -eq "Download") "an empty name falls back"
    Assert ((Get-PbipFolderName "Report.") -eq "Report") "a trailing dot is removed"

    # --- request checks -----------------------------------------------------------------
    $parentOk = Join-Path $root "out"
    [System.IO.Directory]::CreateDirectory($parentOk) | Out-Null
    $req = { param($o) Get-PbipDownloadRequest ([pscustomobject]$o) }
    Assert ((& $req @{ workspaceId = $W; itemId = $R1; itemType = "Report"; parentFolder = $parentOk }).Ok) "a complete request is accepted"
    Assert (-not (& $req @{ workspaceId = "x"; itemId = $R1; itemType = "Report"; parentFolder = $parentOk }).Ok) "a bad workspace ID is refused"
    Assert (-not (& $req @{ workspaceId = $W; itemId = $R1; itemType = "Dataflow"; parentFolder = $parentOk }).Ok) "an unsupported type is refused"
    Assert (-not (& $req @{ workspaceId = $W; itemId = $R1; itemType = "report"; parentFolder = $parentOk }).Ok) "the type is matched exactly"
    Assert ((& $req @{ workspaceId = $W; itemId = $R1; itemType = "Report"; parentFolder = "relative\path" }).Error -match "full folder path") "a relative folder is refused"
    Assert ((& $req @{ workspaceId = $W; itemId = $R1; itemType = "Report"; parentFolder = (Join-Path $root "missing") }).Error -match "does not exist") "a missing folder is refused"
    Assert (-not (Get-PbipDownloadRequest $null).Ok) "a request that is not an object is refused"

    # --- name resolution (catalog is faked) ----------------------------------------------
    function Get-RefreshWorkspaceLabel { param([string]$WorkspaceId) if ($WorkspaceId -eq $W) { "BI DEV" } else { "Workspace name unavailable" } }
    function Get-RefreshCatalogWorkspaceItems {
        param([string]$WorkspaceId)
        if ($WorkspaceId -eq $W) {
            return [pscustomobject]@{
                reports = @([pscustomobject]@{ id = $R1; name = "Sales"; datasetId = $M1; datasetWorkspaceId = $W2 })
                semanticModels = @([pscustomobject]@{ id = $M1; name = "Local model" })
            }
        }
        return [pscustomobject]@{ reports = @(); semanticModels = @([pscustomobject]@{ id = $M1; name = "Shared Sales Model" }) }
    }
    $resolved = Resolve-PbipDownloadItem -Request (& $req @{ workspaceId = $W; itemId = $R1; itemType = "Report"; parentFolder = $parentOk })
    Assert ($resolved.Ok -and $resolved.Payload.ItemName -eq "Sales" -and $resolved.Payload.WorkspaceName -eq "BI DEV") "a report is resolved with its name"
    Assert ($resolved.Payload.ModelWorkspaceId -eq $W2 -and $resolved.Payload.ModelName -eq "Shared Sales Model") "a report's model in another workspace is found with its name"
    $missing = Resolve-PbipDownloadItem -Request (& $req @{ workspaceId = $W; itemId = $M1; itemType = "Report"; parentFolder = $parentOk })
    Assert ((-not $missing.Ok) -and $missing.StatusCode -eq 404) "an unknown report is refused"
    $resolvedModel = Resolve-PbipDownloadItem -Request (& $req @{ workspaceId = $W; itemId = $M1; itemType = "SemanticModel"; parentFolder = $parentOk })
    Assert ($resolvedModel.Ok -and $resolvedModel.Payload.ItemName -eq "Local model" -and -not $resolvedModel.Payload.ModelId) "a semantic model is resolved alone"

    # --- the worker -------------------------------------------------------------------
    $runDir = Join-Path $root "run"
    [System.IO.Directory]::CreateDirectory($runDir) | Out-Null
    $paths = @{ StatusFile = Join-Path $runDir "download-status.json"; LockFile = Join-Path $runDir "download.lock" }
    function Invoke-TestDownload([System.Collections.IDictionary]$Payload, [string]$Token = $TOKEN) {
        $op = [Guid]::NewGuid().ToString("N")
        $payloadPath = Join-Path $runDir "$op.payload.json"
        [System.IO.File]::WriteAllText($payloadPath, (ConvertTo-Json -InputObject $Payload -Depth 6), $utf8)
        $code = Invoke-PbipDownloadWorker -OperationId $op -PayloadPath $payloadPath -StatusFile $paths.StatusFile -LockFile $paths.LockFile -Token $Token
        $status = Get-Content -LiteralPath $paths.StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
        return [pscustomobject]@{ Code = $code; Status = $status; PayloadGone = -not [System.IO.File]::Exists($payloadPath) }
    }
    function New-ReportPayload([string]$Parent, [string]$Name = "Sales") {
        $payload = [ordered]@{}
        foreach ($key in $resolved.Payload.Keys) { $payload[$key] = $resolved.Payload[$key] }
        $payload.ParentFolder = $Parent
        $payload.ItemName = $Name
        return $payload
    }

    # Report and model, the model in another workspace.
    Reset-Fake
    Route-Operation "reports" $R1 $reportParts
    Set-Route "POST /workspaces/$W2/semanticModels/$M1/getDefinition" @(@{ Status = 200; Text = (New-Definition $modelParts) })
    $run = Invoke-TestDownload (New-ReportPayload $parentOk)
    $project = Join-Path $parentOk "Sales"
    Assert ($run.Code -eq 0 -and $run.Status.phase -eq "done" -and -not $run.Status.running) "a report download finishes ($($run.Status.error))"
    Assert ($run.PayloadGone) "the payload file is deleted"
    Assert ($run.Status.result.binding -eq "byPath" -and $run.Status.result.modelSaved) "report and model are linked"
    Assert ([System.IO.File]::Exists((Join-Path $project "Sales.pbip"))) "the project has a .pbip"
    Assert ([System.IO.File]::Exists((Join-Path $project "Shared Sales Model.SemanticModel\definition.pbism"))) "the model folder is named after the model"
    Assert ($run.Status.result.files -eq 8 -and $run.Status.result.path -eq $project) "the result names the folder and the file count"
    Assert (@(Get-ChildItem -LiteralPath $parentOk -Force -Directory | Where-Object { $_.Name -like ".*download-*" }).Count -eq 0) "no temporary folder remains"
    $statusText = [System.IO.File]::ReadAllText($paths.StatusFile)
    Assert ($statusText -notmatch "eyJ") "the status holds no token"

    # The same target again: refused, nothing written, no request made.
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    $before = (Get-ChildItem -LiteralPath $project -Recurse -Force | Measure-Object).Count
    $run = Invoke-TestDownload (New-ReportPayload $parentOk)
    Assert ($run.Status.phase -eq "failed" -and $run.Status.error -match "already exists and is not empty") "an existing non-empty folder is refused"
    Assert ($script:requests.Count -eq 0) "nothing is requested when the folder is taken"
    Assert ((Get-ChildItem -LiteralPath $project -Recurse -Force | Measure-Object).Count -eq $before) "the existing folder is left as it was"

    # An existing empty folder is used.
    $emptyParent = Join-Path $root "out-empty"
    [System.IO.Directory]::CreateDirectory((Join-Path $emptyParent "Sales")) | Out-Null
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 200; Text = (New-Definition $modelParts) })
    $run = Invoke-TestDownload (New-ReportPayload $emptyParent)
    Assert ($run.Status.phase -eq "done" -and [System.IO.File]::Exists((Join-Path $emptyParent "Sales\Sales.pbip"))) "an existing empty folder is filled"

    # The model cannot be downloaded: the report is kept with its live connection.
    $liveParent = Join-Path $root "out-live"
    [System.IO.Directory]::CreateDirectory($liveParent) | Out-Null
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 403; Text = ""; Error = "no write" })
    $run = Invoke-TestDownload (New-ReportPayload $liveParent)
    Assert ($run.Status.phase -eq "done" -and $run.Status.result.binding -eq "byConnection" -and -not $run.Status.result.modelSaved) "a report whose model cannot be read is saved with its live connection"
    Assert ($run.Status.result.warning -match "live connection" -and $run.Status.result.warning -match "Contributor") "the warning says why"
    Assert (@(Get-ChildItem -LiteralPath (Join-Path $liveParent "Sales") -Directory | Where-Object { $_.Name -like "*.SemanticModel" }).Count -eq 0) "no partial model folder is left"

    # A semantic model alone.
    $modelParent = Join-Path $root "out-model"
    [System.IO.Directory]::CreateDirectory($modelParent) | Out-Null
    Reset-Fake
    Route-Immediate "semanticModels" $M1 $modelParts
    $modelPayload = [ordered]@{}
    foreach ($key in $resolvedModel.Payload.Keys) { $modelPayload[$key] = $resolvedModel.Payload[$key] }
    $modelPayload.ParentFolder = $modelParent
    $run = Invoke-TestDownload $modelPayload
    Assert ($run.Status.phase -eq "done" -and [System.IO.File]::Exists((Join-Path $modelParent "Local model\Local model.SemanticModel\definition.pbism"))) "a semantic model downloads alone"
    Assert (-not $run.Status.result.pbipFile -and -not $run.Status.result.reportSaved) "a model alone has no .pbip"

    # A failure midway leaves nothing at the target and no temporary folder.
    $failParent = Join-Path $root "out-fail"
    [System.IO.Directory]::CreateDirectory($failParent) | Out-Null
    Reset-Fake
    Set-Route "POST /reports/$R1/getDefinition" @(@{ Status = 500; Text = ""; Error = "boom" })
    $run = Invoke-TestDownload (New-ReportPayload $failParent)
    Assert ($run.Code -eq 0 -and $run.Status.phase -eq "failed" -and $run.Status.error -match "HTTP 500") "a failed report download is reported"
    Assert (@(Get-ChildItem -LiteralPath $failParent -Force).Count -eq 0) "a failed download leaves nothing behind"

    # No token.
    Reset-Fake
    $run = Invoke-TestDownload (New-ReportPayload $failParent) ""
    Assert ($run.Status.phase -eq "failed" -and $run.Status.error -match "No Fabric token") "a run without a token stops"

    # A hostile item name cannot escape the parent folder.
    Reset-Fake
    Route-Immediate "reports" $R1 $reportParts
    Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 200; Text = (New-Definition $modelParts) })
    $run = Invoke-TestDownload (New-ReportPayload $failParent "..\..\escape")
    Assert ($run.Status.phase -eq "done" -and $run.Status.result.path.StartsWith($failParent + "\")) "a name with .. stays inside the chosen folder"

    # The lock: a second download waits for none and changes nothing; a Deploy lock does not block.
    $held = Enter-RebindLock -Path $paths.LockFile -OperationId "other" -Kind "download"
    try {
        $op = [Guid]::NewGuid().ToString("N")
        $payloadPath = Join-Path $runDir "$op.payload.json"
        [System.IO.File]::WriteAllText($payloadPath, "{}", $utf8)
        $code = Invoke-PbipDownloadWorker -OperationId $op -PayloadPath $payloadPath -StatusFile (Join-Path $runDir "other.json") -LockFile $paths.LockFile -Token $TOKEN
        Assert ($code -eq 3 -and -not [System.IO.File]::Exists((Join-Path $runDir "other.json"))) "a held download lock stops a second download before it writes status"
    } finally { $held.Dispose() }
    $deployLock = Enter-RebindLock -Path (Join-Path $runDir "deploy.lock") -OperationId "deploy" -Kind "deploy"
    try {
        $lockParent = Join-Path $root "out-lock"
        [System.IO.Directory]::CreateDirectory($lockParent) | Out-Null
        Reset-Fake
        Route-Immediate "reports" $R1 $reportParts
        Set-Route "POST /semanticModels/$M1/getDefinition" @(@{ Status = 200; Text = (New-Definition $modelParts) })
        $run = Invoke-TestDownload (New-ReportPayload $lockParent)
        Assert ($run.Status.phase -eq "done") "a download runs while a Deploy holds its lock"
    } finally { $deployLock.Dispose() }

    # A status left running by a worker that is gone becomes interrupted.
    Write-RebindJsonAtomic -Path $paths.StatusFile -Value ([ordered]@{ operationId = "gone"; phase = "downloading"; running = $true; error = ""; logs = @() })
    $response = Get-PbipDownloadStatusResponse -Paths $paths
    Assert ($response.Body.phase -eq "failed" -and $response.Body.interrupted -eq $true -and $response.Body.error -match "stopped before it finished") "an orphaned running status is marked interrupted"

    Write-Host "Download tests OK ($script:checks checks)" -ForegroundColor Green
} finally {
    if ([System.IO.Directory]::Exists($root)) { Remove-PbipFolder $root }
}
