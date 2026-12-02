# Deploys published reports and semantic models through Fabric. Compatible with Windows PowerShell 5.1.
$script:PromotionFabricRoot = "https://api.fabric.microsoft.com/v1"
$script:PromotionPowerBiRoot = "https://api.powerbi.com/v1.0/myorg"

function Get-PromotionTokenClaims {
    param([string]$Token)
    $part = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $part = $part.PadRight($part.Length + ((4 - ($part.Length % 4)) % 4), '=')
    ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($part))) -ErrorAction Stop
}

function Invoke-PromotionService {
    param([string]$Api, [string]$Path, [string]$Method = "GET", [object]$Body = $null)
    $ProgressPreference = "SilentlyContinue"
    $root = if ($Api -eq "Fabric") { $script:PromotionFabricRoot } else { $script:PromotionPowerBiRoot }
    $token = if ($Api -eq "Fabric") { Get-PromotionFabricAccess } else { Get-Token }
    $argsForRequest = @{
        Uri = "$root/$Path"
        Method = $Method
        Headers = @{ Authorization = "Bearer $token" }
        UseBasicParsing = $true
        MaximumRedirection = 0
        TimeoutSec = 15
        ErrorAction = "Stop"
    }
    if ($null -ne $Body) {
        $argsForRequest.ContentType = "application/json; charset=utf-8"
        $argsForRequest.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10 -Compress))
    }
    try {
        $response = Invoke-WebRequest @argsForRequest
    } catch {
        $response = $_.Exception.Response
        $status = if ($response) { [int]$response.StatusCode } else { 0 }
        $message = "$Api request failed"
        if ($status) { $message += " (HTTP $status)" }
        if ($status -in @(401, 403)) {
            $message += ". Check the panel sign-in, pipeline administrator access, and Contributor access to the stage workspaces"
        }
        if ($status -eq 401 -and $Api -eq "Fabric") { $script:promotionFabricAccess = $null }
        $serviceError = $_.ErrorDetails.Message
        if ($serviceError) {
            try {
                $decoded = ConvertFrom-Json -InputObject $serviceError -ErrorAction Stop
                $serviceError = if ($decoded.message) { $decoded.message } else { $decoded.error.message }
                if ($serviceError) { $message += ": $(Get-RebindSafeText $serviceError 300)" }
            } catch {}
        }
        $failure = [InvalidOperationException]::new("$message.")
        $failure.Data["HttpStatus"] = $status
        if ($response -and $response.Headers) {
            $failure.Data["RetryAfter"] = Get-PromotionRetryAfter $response.Headers 0
        }
        throw $failure
    }
    $data = $null
    if ($response.Content) {
        try { $data = ConvertFrom-Json -InputObject $response.Content -ErrorAction Stop }
        catch { if ($response.StatusCode -ne 202) { throw } }
    }
    return @{ Status = [int]$response.StatusCode; Data = $data; Headers = $response.Headers }
}

function Get-PromotionFabricAccess {
    if (-not $script:promotionFabricAccess -or $script:promotionFabricAccess.ExpiresOn -lt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 120) {
        Get-Token | Out-Null
        $script:promotionFabricAccess = Get-DeployFabricToken -Context $global:authContext
    }
    return $script:promotionFabricAccess.Token
}

function Get-PromotionActor {
    $claims = Get-PromotionTokenClaims (Get-PromotionFabricAccess)
    if ($global:authContext.Mode -eq "delegated" -and -not (($claims.scp -split ' ') -contains "Pipeline.Deploy")) {
        throw "The panel's Fabric sign-in needs the delegated Pipeline.Deploy permission."
    }
    $identity = @($claims.oid)
    if ($global:authContext.Mode -eq "service-principal") { $identity += $global:authContext.ClientId }
    $identity | Where-Object { Test-DeployGuid $_ } | Select-Object -Unique
}

function Get-PromotionRetryAfter {
    param($Headers, [int]$Default = 5)
    $seconds = 0
    if ($Headers -and [int]::TryParse([string](@($Headers["Retry-After"])[0]), [ref]$seconds)) {
        return [Math]::Max(1, $seconds)
    }
    return $Default
}

function Get-PromotionRows {
    param([string]$Api, [string]$Path)
    $query = $Path
    $seen = @{}
    do {
        $page = (Invoke-PromotionService $Api $query).Data
        if ($null -eq $page -or $null -eq $page.value) { throw "The $Api service returned an invalid item list." }
        foreach ($row in @($page.value)) { if ($null -ne $row) { $row } }
        $next = [string]$page.continuationToken
        if ($next) {
            if ($seen.ContainsKey($next)) { throw "The $Api item list repeats a continuation token." }
            $seen[$next] = $true
            $query = "$($Path)?continuationToken=$([Uri]::EscapeDataString($next))"
        }
    } while ($next)
}

function Get-PromotionTransitions {
    param([string]$PipelineId = "")
    $pipelines = if ($PipelineId) {
        @((Invoke-PromotionService Fabric "deploymentPipelines/$PipelineId").Data)
    } else {
        @(Get-PromotionRows Fabric "deploymentPipelines")
    }
    foreach ($pipeline in $pipelines) {
        if (-not (Test-DeployGuid $pipeline.id)) { continue }
        $stages = @(Get-PromotionRows Fabric "deploymentPipelines/$($pipeline.id)/stages" | Sort-Object order)
        if ($stages.Count -ne 3 -or ($stages.order -join ',') -ne "0,1,2" -or
            $stages[0].displayName -notin @("Development", "Dev") -or $stages[1].displayName -ne "Test" -or
            $stages[2].displayName -notin @("Production", "Prod")) { continue }
        for ($i = 0; $i -lt 2; $i++) {
            $source = $stages[$i]
            $target = $stages[$i + 1]
            if (-not ((Test-DeployGuid $source.id) -and (Test-DeployGuid $target.id) -and
                    (Test-DeployGuid $source.workspaceId) -and (Test-DeployGuid $target.workspaceId))) { continue }
            [ordered]@{
                pipelineId = $pipeline.id
                pipelineName = $pipeline.displayName
                source = @{ id = $source.id; name = $source.displayName; workspaceId = $source.workspaceId; workspaceName = $source.workspaceName; order = $i }
                target = @{ id = $target.id; name = $target.displayName; workspaceId = $target.workspaceId; workspaceName = $target.workspaceName; order = $i + 1 }
            }
        }
    }
}

function Get-PromotionTransition {
    param($Request)
    $pipelineId = [string]$Request.pipelineId
    $source = [string]$Request.sourceStageId
    $target = [string]$Request.targetStageId
    if (-not ((Test-DeployGuid $pipelineId) -and (Test-DeployGuid $source) -and (Test-DeployGuid $target))) {
        throw "Choose a pipeline and a stage transition."
    }
    $found = @(Get-PromotionTransitions $pipelineId | Where-Object { $_.source.id -eq $source -and $_.target.id -eq $target })
    if ($found.Count -ne 1) { throw "Choose Development to Test or Test to Production in a pipeline with those workspaces assigned." }
    return $found[0]
}

function Get-PromotionStageItems {
    param([string]$PipelineId, [string]$StageId)
    Get-PromotionRows Fabric "deploymentPipelines/$PipelineId/stages/$StageId/items"
}

function Resolve-PromotionPair {
    param($SourceItem, [object[]]$TargetItems)
    $forward = [string]$SourceItem.targetItemId
    $reverse = @($TargetItems | Where-Object { $_.sourceItemId -eq $SourceItem.itemId })
    if (-not $forward -and $reverse.Count -eq 0) { return @{ Item = $null; Error = "" } }
    $matched = if ($forward) { @($TargetItems | Where-Object { $_.itemId -eq $forward }) } else { $reverse }
    $matched = @($matched | Where-Object { $null -ne $_ })
    if ($matched.Count -ne 1 -or $reverse.Count -gt 1 -or -not (Test-DeployGuid $matched[0].itemId) -or
        $matched[0].itemType -ne $SourceItem.itemType -or
        ($matched[0].sourceItemId -and $matched[0].sourceItemId -ne $SourceItem.itemId) -or
        ($reverse.Count -eq 1 -and $reverse[0].itemId -ne $matched[0].itemId)) {
        return @{ Item = $null; Error = "Fabric lists conflicting or incomplete $($SourceItem.itemType) pairing. Check the pairing in the destination stage." }
    }
    return @{ Item = $matched[0]; Error = "" }
}

function Get-PromotionReport {
    param([string]$WorkspaceId, [string]$ReportId)
    $report = (Invoke-PromotionService PowerBI "groups/$WorkspaceId/reports/$ReportId").Data
    if ($report.id -ne $ReportId) { throw "Power BI did not return the requested report." }
    return $report
}

function Get-PromotionDataflows {
    param([string]$WorkspaceId, [string]$ModelId, [hashtable]$Cache)
    if (-not $Cache.ContainsKey($WorkspaceId)) {
        try { $Cache[$WorkspaceId] = @{ links = @(Get-PromotionRows PowerBI "groups/$WorkspaceId/datasets/upstreamDataflows") } }
        catch { $Cache[$WorkspaceId] = @{ error = Get-RebindSafeText $_.Exception.Message 400 } }
    }
    $lookup = $Cache[$WorkspaceId]
    if ($lookup.error) { return @{ available = $false; error = $lookup.error; items = @() } }
    $items = foreach ($link in @($lookup.links | Where-Object datasetObjectId -eq $ModelId)) {
        $flowWorkspace = [string]$link.workspaceObjectId
        $key = "catalog/$flowWorkspace"
        if ((Test-DeployGuid $flowWorkspace) -and -not $Cache.ContainsKey($key)) {
            try { $Cache[$key] = @(Get-PromotionRows PowerBI "groups/$flowWorkspace/dataflows") }
            catch { $Cache[$key] = @() }
        }
        $flow = $Cache[$key] | Where-Object objectId -eq $link.dataflowObjectId | Select-Object -First 1
        @{ id = $link.dataflowObjectId; name = [string]$flow.name; workspaceId = $flowWorkspace }
    }
    return @{ available = $true; error = ""; items = @($items) }
}

function New-PromotionReportPreview {
    param($Transition, [string]$ReportId, $SourceItems, $TargetItems, [hashtable]$FlowCache, [string[]]$SelectedIds)
    $source = $transition.source
    $target = $transition.target
    $sourceItem = @($sourceItems | Where-Object { $_.itemId -eq $reportId -and $_.itemType -eq "Report" })
    if ($sourceItem.Count -ne 1) { throw "A selected report ($reportId) is no longer available in the source stage." }
    $report = Get-PromotionReport $source.workspaceId $reportId
    $reportPair = Resolve-PromotionPair $sourceItem[0] $targetItems
    $targetReport = $null
    if ($reportPair.Item) { $targetReport = Get-PromotionReport $target.workspaceId $reportPair.Item.itemId }

    $blockers = @()
    $warnings = @()
    if ($reportPair.Error) { $blockers += $reportPair.Error }
    if ($targetReport -and -not $targetReport.webUrl) {
        $blockers += "Power BI did not return the destination report's link. Check access to that report before promoting."
    }
    if (-not $reportPair.Item -and -not $reportPair.Error -and @($targetItems | Where-Object {
        $_.itemType -eq "Report" -and $_.itemDisplayName -eq $sourceItem[0].itemDisplayName
    }).Count) {
        $warnings += "An unpaired report with the same name already exists in the destination. Fabric may reject the deployment."
    }
    $sourceModel = @($sourceItems | Where-Object { $_.itemId -eq $report.datasetId -and $_.itemType -eq "SemanticModel" })
    $targetModel = $null
    $modelSelected = $report.datasetId -in $SelectedIds
    if ($sourceModel.Count -ne 1) {
        $blockers += "The source report must use a model in its own stage. Connect the published report to the source stage's model in Power BI Service, then preview again."
    } else {
        $modelPair = Resolve-PromotionPair $sourceModel[0] $targetItems
        if ($modelPair.Error) { $blockers += $modelPair.Error }
        elseif (-not $modelPair.Item -and -not $modelSelected) { $blockers += "The source model has no paired model in the destination. Include the semantic model or pair it first." }
        else { $targetModel = $modelPair.Item }
    }

    $sourceFlows = if ($sourceModel.Count -eq 1) { Get-PromotionDataflows $source.workspaceId $report.datasetId $FlowCache }
                   else { @{ available = $false; error = "The source model workspace could not be determined."; items = @() } }
    $connected = @()
    if ($sourceModel.Count -eq 1) {
        $connected += @{ id = $sourceModel[0].itemId; name = $sourceModel[0].itemDisplayName; type = "SemanticModel"
            selected = $modelSelected; eligible = $true; targetId = $targetModel.itemId
            action = if ($targetModel) { "update" } else { "create" } }
    }
    foreach ($id in $SelectedIds) {
        if ($id -notin $connected.id) { $blockers += "Only the report's connected semantic model can be included. Dataflows are currently unsupported." }
    }

    $action = if ($reportPair.Error) { "unknown" } elseif ($targetReport) { "update" } else { "create" }
    return [ordered]@{
        transition = $transition
        report = @{ id = $report.id; name = $report.name }
        destinationReport = if ($targetReport) { @{ id = $targetReport.id; name = $targetReport.name; url = $targetReport.webUrl; modelId = $targetReport.datasetId } } else { $null }
        action = $action
        sourceModel = @{ id = $report.datasetId; name = if ($sourceModel.Count -eq 1) { $sourceModel[0].itemDisplayName } else { "" } }
        destinationModel = if ($targetModel) { @{ id = $targetModel.itemId; name = $targetModel.itemDisplayName } } else { $null }
        sourceDataflows = $sourceFlows
        targetDataflows = if ($targetModel) { Get-PromotionDataflows $target.workspaceId $targetModel.itemId $FlowCache } else { @{ available = $false; error = "The expected destination model could not be determined."; items = @() } }
        deploymentTimes = @([string]$sourceItem[0].lastDeploymentTime, [string]$reportPair.Item.lastDeploymentTime)
        blockers = $blockers
        warnings = $warnings
        connected = $connected
    }
}

function New-PromotionModelPreview {
    param($Transition, [string]$ModelId, $SourceItems, $TargetItems)
    $source = @($SourceItems | Where-Object { $_.itemType -eq "SemanticModel" -and $_.itemId -eq $ModelId })
    if ($source.Count -ne 1) { throw "The selected semantic model is no longer available in the source stage." }
    $pair = Resolve-PromotionPair $source[0] $TargetItems
    $target = $pair.Item
    $flowCache = @{}
    $blockers = @()
    if ($pair.Error) { $blockers += $pair.Error }
    if (-not $pair.Error -and -not $target -and @($TargetItems | Where-Object {
        $_.itemType -eq "SemanticModel" -and $_.itemDisplayName -eq $source[0].itemDisplayName
    }).Count) {
        $blockers += "An unpaired semantic model with the same name exists in the destination. Resolve the name conflict before deploying."
    }
    $targetFlows = if ($target) {
        Get-PromotionDataflows $Transition.target.workspaceId $target.itemId $flowCache
    } else { @{ available = $false; error = "There is no paired destination model."; items = @() } }
    return [ordered]@{
        transition = $Transition
        sourceModel = @{ id = $source[0].itemId; name = $source[0].itemDisplayName }
        destinationModel = if ($target) { @{ id = $target.itemId; name = $target.itemDisplayName } } else { $null }
        action = if ($pair.Error) { "unknown" } elseif ($target) { "update" } else { "create" }
        sourceDataflows = Get-PromotionDataflows $Transition.source.workspaceId $ModelId $flowCache
        targetDataflows = $targetFlows
        deploymentTimes = @([string]$source[0].lastDeploymentTime, [string]$target.lastDeploymentTime)
        blockers = $blockers
    }
}

function New-PromotionPreview {
    param($Request)
    $reportId = [string]$Request.reportId
    $modelId = [string]$Request.modelId
    if (($reportId -and $modelId) -or -not ((Test-DeployGuid $reportId) -or (Test-DeployGuid $modelId))) {
        throw "Select one report or semantic model from the source stage."
    }
    if ($Request.PSObject.Properties["connectedIds"] -and $Request.connectedIds -isnot [array]) {
        throw "Select connected items from the report preview."
    }
    $ids = @($Request.connectedIds | Where-Object { $null -ne $_ })
    if ($ids.Count -gt 1 -or ($ids.Count -and ($modelId -or $ids[0] -isnot [string] -or -not (Test-DeployGuid $ids[0])))) {
        throw "Select only the report's connected semantic model as an additional item."
    }
    $transition = Get-PromotionTransition $Request
    $sourceItems = @(Get-PromotionStageItems $transition.pipelineId $transition.source.id)
    $targetItems = @(Get-PromotionStageItems $transition.pipelineId $transition.target.id)
    if ($modelId) { return New-PromotionModelPreview $transition $modelId $sourceItems $targetItems }
    return New-PromotionReportPreview $transition $reportId $sourceItems $targetItems @{} $ids
}

function Get-PromotionSelectedItems {
    param($Preview)
    if ($Preview.report) {
        @{ id = $Preview.report.id; name = $Preview.report.name; type = "Report"; targetId = $Preview.destinationReport.id; action = $Preview.action }
        $Preview.connected | Where-Object { $_.selected -and $_.type -eq "SemanticModel" }
    } else {
        @{ id = $Preview.sourceModel.id; name = $Preview.sourceModel.name; type = "SemanticModel"; targetId = $Preview.destinationModel.id; action = $Preview.action }
    }
}

function Get-PromotionPreviewHash {
    param($Preview)
    $flows = foreach ($side in @($Preview.sourceDataflows, $Preview.targetDataflows)) {
        ,@([bool]$side.available, @($side.items | ForEach-Object { "$($_.workspaceId)/$($_.id)" } | Sort-Object))
    }
    $values = @(
        $Preview.transition.pipelineId, $Preview.transition.source.id, $Preview.transition.source.name,
        $Preview.transition.source.workspaceId, $Preview.transition.target.id, $Preview.transition.target.name,
        $Preview.transition.target.workspaceId, $Preview.report.id, $Preview.report.name,
        $Preview.destinationReport.id, $Preview.destinationReport.name, $Preview.destinationReport.url,
        $Preview.destinationReport.modelId, $Preview.action, $Preview.sourceModel.id, $Preview.sourceModel.name,
        $Preview.destinationModel.id, $Preview.destinationModel.name, $Preview.deploymentTimes,
        $Preview.blockers, $Preview.warnings, $flows,
        @(Get-PromotionSelectedItems $Preview | ForEach-Object { "$($_.type)/$($_.id)/$($_.targetId)/$($_.action)/$($_.name)" })
    )
    Get-DeployTextHash (ConvertTo-Json -InputObject $values -Depth 8 -Compress)
}

function ConvertTo-PromotionCanonical {
    param($Value)
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $ordered = [ordered]@{}
        foreach ($name in ($Value.PSObject.Properties.Name | Sort-Object -CaseSensitive)) {
            $ordered[$name] = ConvertTo-PromotionCanonical $Value.PSObject.Properties[$name].Value
        }
        return $ordered
    }
    if ($Value -is [array]) {
        $children = @(foreach ($entry in $Value) {
            ,(ConvertTo-PromotionCanonical $entry)
        })
        return ,$children
    }
    return $Value
}

function ConvertFrom-PromotionDefinition {
    param($Result)
    $parts = @{}
    $pageNames = @{}
    $pages = 0
    foreach ($part in @($Result.definition.parts)) {
        $path = [string]$part.path
        if ($path -eq ".platform") { continue }
        if (-not $path -or $parts.ContainsKey($path) -or $part.payloadType -ne "InlineBase64") {
            throw "Fabric returned a definition part that cannot be compared."
        }
        $bytes = [Convert]::FromBase64String($part.payload)
        $kind = "Report detail"
        $pageId = ""
        $name = $path
        if ($path -match '^definition/pages/([^/]+)/page\.json$') {
            $kind = "Page"
            $pageId = $Matches[1]
            $pages++
        } elseif ($path -match '^definition/pages/([^/]+)/visuals/([^/]+)/visual\.json$') {
            $kind = "Visual"
            $pageId = $Matches[1]
            $name = $Matches[2]
        }

        if ($path -eq "definition.pbir" -or $path -like "*.json") {
            $json = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)) -ErrorAction Stop
            if ($path -eq "definition.pbir") { $json.PSObject.Properties.Remove("datasetReference") }
            if ($kind -eq "Page" -and $json.displayName) { $name = [string]$json.displayName }
            if ($kind -eq "Page") { $pageNames[$pageId] = $name }
            if ($kind -eq "Visual" -and $json.visual.visualType) { $name = "$($json.visual.visualType) ($name)" }
            $normalized = ConvertTo-PromotionCanonical $json
            $digest = Get-DeployTextHash (ConvertTo-Json -InputObject $normalized -Depth 100 -Compress)
        } else {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $digest = [Convert]::ToBase64String($sha.ComputeHash($bytes)) } finally { $sha.Dispose() }
        }
        $parts[$path] = @{ kind = $kind; pageId = $pageId; name = $name; digest = $digest }
    }
    if (-not $pages -or -not $parts.ContainsKey("definition.pbir")) {
        throw "This report definition does not contain the supported PBIR page structure."
    }
    return @{ parts = $parts; pageNames = $pageNames }
}

function Compare-PromotionDefinitions {
    param($Source, $Target)
    $paths = @(@($Source.parts.Keys) + @($Target.parts.Keys) | Sort-Object -Unique)
    $changes = foreach ($path in $paths) {
        $from = $Target.parts[$path]
        $to = $Source.parts[$path]
        if ($from -and $to -and $from.digest -ceq $to.digest) { continue }
        $entry = if ($to) { $to } else { $from }
        $change = if (-not $from) { "Added" } elseif (-not $to) { "Removed" } else { "Changed" }
        $page = ""
        if ($entry.pageId) {
            $page = $Source.pageNames[$entry.pageId]
            if (-not $page) { $page = $Target.pageNames[$entry.pageId] }
        }
        @{ kind = $entry.kind; page = $page; name = $entry.name; change = $change }
    }
    $signature = @(
        foreach ($path in $paths) {
            @($path, [string]$Source.parts[$path].digest, [string]$Target.parts[$path].digest) |
                ConvertTo-Json -Compress
        }
    )
    return @{ changes = @($changes); version = Get-DeployTextHash ($signature -join [char]10) }
}

function New-PromotionDefinitionRead {
    param([string]$WorkspaceId, [string]$ReportId)
    $reply = Invoke-PromotionService Fabric "workspaces/$WorkspaceId/reports/$ReportId/getDefinition?format=PBIR" "POST"
    if ($reply.Status -eq 200) { return @{ result = ConvertFrom-PromotionDefinition $reply.Data } }
    $id = [string](@($reply.Headers["x-ms-operation-id"])[0])
    if ($reply.Status -ne 202 -or -not (Test-DeployGuid $id)) { throw "Fabric did not return a definition operation ID." }
    return @{ id = $id; next = [DateTime]::UtcNow.AddSeconds((Get-PromotionRetryAfter $reply.Headers)); result = $null }
}

function Update-PromotionDefinitionRead {
    param($Read)
    if ($Read.result -or $Read.next -gt [DateTime]::UtcNow) { return }
    try {
        $operation = Invoke-PromotionService Fabric "operations/$($Read.id)"
        if ($operation.Data.status -eq "Succeeded") {
            $reply = Invoke-PromotionService Fabric "operations/$($Read.id)/result"
            $Read.result = ConvertFrom-PromotionDefinition $reply.Data
        } elseif ($operation.Data.status -in @("NotStarted", "Running", "Undefined")) {
            $Read.next = [DateTime]::UtcNow.AddSeconds((Get-PromotionRetryAfter $operation.Headers))
        } else {
            throw "Fabric definition retrieval ended with status '$($operation.Data.status)'."
        }
    } catch {
        if ($_.Exception.Data["HttpStatus"] -ne 429) { throw }
        $Read.next = [DateTime]::UtcNow.AddSeconds([Math]::Max(5, [int]$_.Exception.Data["RetryAfter"]))
    }
}

function New-PromotionComparison {
    param($Preview)
    return @{
        started = [DateTime]::UtcNow
        source = New-PromotionDefinitionRead $Preview.transition.source.workspaceId $Preview.report.id
        target = New-PromotionDefinitionRead $Preview.transition.target.workspaceId $Preview.destinationReport.id
    }
}

function Get-PromotionComparison {
    param($Comparison)
    if ($Comparison.started -lt [DateTime]::UtcNow.AddMinutes(-10)) { throw "The report definition comparison timed out." }
    Update-PromotionDefinitionRead $Comparison.source
    Update-PromotionDefinitionRead $Comparison.target
    if ($Comparison.source.result -and $Comparison.target.result) {
        return Compare-PromotionDefinitions $Comparison.source.result $Comparison.target.result
    }
}

function Get-PromotionRecord {
    param([string]$Path)
    $saved = Read-RebindStatus -Path $Path
    if (-not $saved.Readable -or ($saved.Exists -and ($saved.State.kind -ne "promote" -or -not $saved.State.planId))) {
        throw "The saved promotion status could not be read. Check the deployment history before submitting another promotion."
    }
    return $saved.State
}

function Get-PromotionPublicStatus {
    param($Record)
    if (-not $Record) { return @{ phase = "idle"; running = $false } }
    return @{
        operationId = $Record.operationId
        planId = $Record.planId
        serviceOperationId = $Record.serviceOperationId
        deploymentId = $Record.deploymentId
        phase = $Record.phase
        running = $Record.running
        error = $Record.error
        reportName = $Record.preview.report.name
        itemName = if ($Record.preview.report) { $Record.preview.report.name } else { $Record.preview.sourceModel.name }
        itemType = if ($Record.preview.report) { "Report" } else { "SemanticModel" }
        transition = $Record.preview.transition
        result = $Record.result
        connectedResults = @($Record.connectedResults | Where-Object { $null -ne $_ })
    }
}

function New-PromotionDeploymentBody {
    param($Preview, [string]$Note)
    $stage = $Preview.transition
    $items = @(Get-PromotionSelectedItems $Preview)
    $body = @{
        sourceStageId = $stage.source.id
        targetStageId = $stage.target.id
        items = @($items | ForEach-Object { @{ sourceItemId = $_.id; itemType = $_.type } })
    }
    if ($Note.Length) { $body.note = $Note }
    return $body
}

function Start-Promotion {
    param($Plan, [string]$Note, [hashtable]$Paths)
    $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId $Plan.id -Kind "promote"
    if (-not $lock) { return @{ Status = 409; Body = @{ error = "A Deploy operation is already running." } } }
    try {
        $previous = Get-PromotionRecord $Paths.PromotionStatusFile
        if ($previous.planId -eq $Plan.id) { return @{ Status = 200; Body = Get-PromotionPublicStatus $previous } }
        if ($previous.running) { return @{ Status = 409; Body = @{ error = "Track the active deployment before starting another one." } } }
        $preview = New-PromotionPreview $Plan.request
        if (@($preview.blockers).Count -gt 0 -or (Get-PromotionPreviewHash $preview) -ne $Plan.hash) {
            return @{ Status = 409; Body = @{ error = "The deployment preview changed. Review a fresh preview and confirm again."; changed = $true } }
        }

        $actors = @(Get-PromotionActor)
        if (-not $actors.Count) { throw "The panel could not determine the deployment identity." }
        $base = "deploymentPipelines/$($preview.transition.pipelineId)"
        $history = @(Get-PromotionRows Fabric "$base/operations" | ForEach-Object { $_.id })
        $now = [DateTimeOffset]::UtcNow
        $record = [ordered]@{
            kind = "promote"
            operationId = [Guid]::NewGuid().ToString("N")
            planId = $Plan.id
            phase = "reconciling"
            running = $true
            error = "Waiting to confirm whether Fabric accepted the request."
            serviceOperationId = ""
            deploymentId = ""
            preview = $preview
            note = $Note
            actors = $actors
            previousHistoryIds = $history
            startedAt = $now.ToString("o")
            nextPoll = $now.AddSeconds(5).ToUnixTimeSeconds()
            verificationDeadline = 0
            result = $null
            connectedResults = @()
        }
        Write-RebindJsonAtomic -Path $Paths.PromotionStatusFile -Value $record

        $request = New-PromotionDeploymentBody $preview $Note
        try {
            $reply = Invoke-PromotionService Fabric "$base/deploy" "POST" $request
            if ($reply.Status -eq 202) {
                $operationId = [string](@($reply.Headers["x-ms-operation-id"])[0])
                $deploymentId = [string](@($reply.Headers["deployment-id"])[0])
                if (Test-DeployGuid $operationId) { $record.serviceOperationId = $operationId }
                if (Test-DeployGuid $deploymentId) { $record.deploymentId = $deploymentId }
                if ($record.serviceOperationId -or $record.deploymentId) {
                    $record.phase = "submitted"
                    $record.error = ""
                }
                $record.nextPoll = [DateTimeOffset]::UtcNow.AddSeconds((Get-PromotionRetryAfter $reply.Headers)).ToUnixTimeSeconds()
            }
        } catch {
            $status = [int]$_.Exception.Data["HttpStatus"]
            if ($status -in @(400, 401, 403, 404, 409, 422, 429)) {
                $record.phase = "rejected"
                $record.running = $false
                $record.error = Get-RebindSafeText $_.Exception.Message 500
            } else {
                $record.error = "The submission response was lost. Checking Fabric deployment history for this attempt."
            }
        }
        Write-RebindJsonAtomic -Path $Paths.PromotionStatusFile -Value $record
        return @{ Status = 200; Body = Get-PromotionPublicStatus $record }
    } finally {
        $lock.Dispose()
    }
}

function Test-PromotionHistoryEntry {
    param($Record, $Entry)
    $transition = $Record.preview.transition
    if (-not (Test-DeployGuid $Entry.id) -or $Entry.id -in @($Record.previousHistoryIds) -or
        -not $Entry.executionStartTime -or $Entry.sourceStageId -ne $transition.source.id -or $Entry.targetStageId -ne $transition.target.id -or
        $Entry.performedBy.id -notin @($Record.actors)) { return $false }
    $start = [DateTimeOffset]$Record.startedAt
    $when = [DateTimeOffset]$Entry.executionStartTime
    return $when -ge $start.AddSeconds(-5) -and $when -le $start.AddMinutes(2)
}

function Get-PromotionExecutionItems {
    param($Operation)
    foreach ($step in $Operation.executionPlan.steps) {
        $pair = $step.sourceAndTarget
        if ($pair.sourceItemId) {
            @{ id = $pair.sourceItemId; targetId = $pair.targetItemId; status = $step.status }
        }
    }
}

function Test-PromotionHistoryDetails {
    param($Record, $Entry)
    if (-not (Test-PromotionHistoryEntry $Record $Entry) -or
        [string]$Entry.note.content -cne [string]$Record.note -or $Entry.note.isTruncated) { return $false }
    $items = @(Get-PromotionExecutionItems $Entry)
    $planned = @(Get-PromotionSelectedItems $Record.preview)
    if ($items.Count -ne $planned.Count) { return $false }
    foreach ($item in $planned) {
        $match = @($items | Where-Object id -eq $item.id)
        if ($match.Count -ne 1 -or
            ($item.action -eq "update" -and $match[0].targetId -and $match[0].targetId -ne $item.targetId)) {
            return $false
        }
    }
    return $true
}

function Find-PromotionInHistory {
    param($Record, [string]$Base)
    foreach ($row in @(Get-PromotionRows Fabric "$Base/operations")) {
        if (-not (Test-PromotionHistoryEntry $Record $row)) { continue }
        $operation = (Invoke-PromotionService Fabric "$Base/operations/$($row.id)").Data
        if ($operation.id -eq $row.id -and (Test-PromotionHistoryDetails $Record $operation)) { $operation }
    }
}

function Restore-PromotionTracking {
    param($Request, [hashtable]$Paths)
    $id = [string]$Request.deploymentId
    if (-not (Test-DeployGuid $id)) { throw "Enter the deployment ID from Fabric pipeline history." }
    $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId $id -Kind "promote-status"
    if (-not $lock) { throw "A Deploy operation is busy. Try tracking again shortly." }
    try {
        $record = Get-PromotionRecord $Paths.PromotionStatusFile
        if ($record.operationId -ne $Request.operationId -or $record.phase -ne "reconciling") {
            throw "This promotion no longer needs a history ID. Check its status."
        }
        $base = "deploymentPipelines/$($record.preview.transition.pipelineId)"
        $entry = (Invoke-PromotionService Fabric "$base/operations/$id").Data
        if ($entry.id -ne $id -or -not (Test-PromotionHistoryDetails $record $entry)) {
            throw "This deployment history entry does not match the recorded promotion."
        }
        $record.deploymentId = $id
        $record.phase = "submitted"
        $record.error = ""
        $record.nextPoll = 0
        Write-RebindJsonAtomic -Path $Paths.PromotionStatusFile -Value $record
        return Get-PromotionPublicStatus $record
    } finally {
        $lock.Dispose()
    }
}

function Confirm-PromotionReport {
    param($Preview, $SourceItems, $TargetItems, $NewModel)
    $transition = $Preview.transition
    $source = @($sourceItems | Where-Object { $_.itemId -eq $Preview.report.id -and $_.itemType -eq "Report" })
    if ($source.Count -ne 1) { throw "The source report is unavailable for verification." }
    $pair = Resolve-PromotionPair $source[0] $targetItems
    if (-not $pair.Item) { throw "The destination report pairing could not be verified." }
    $report = Get-PromotionReport $transition.target.workspaceId $pair.Item.itemId
    if ($Preview.action -eq "update" -and
        ($report.id -ne $Preview.destinationReport.id -or -not $Preview.destinationReport.url -or
         [string]$report.webUrl -cne [string]$Preview.destinationReport.url)) {
        throw "The destination report ID or link could not be verified against the preview."
    }
    $expected = if ($Preview.destinationModel) { $Preview.destinationModel } else { $NewModel }
    if (-not $expected.id -or $report.datasetId -ne $expected.id) {
        throw "The destination report uses a different semantic model than the one in the preview."
    }
    return @{ id = $report.id; name = $report.name; url = $report.webUrl; model = $expected.name; action = $Preview.action }
}

function Confirm-PromotionModels {
    param($Preview, $SourceItems, $TargetItems)
    foreach ($item in (Get-PromotionSelectedItems $Preview | Where-Object type -eq "SemanticModel")) {
        $source = @($SourceItems | Where-Object { $_.itemId -eq $item.id -and $_.itemType -eq $item.type })
        if ($source.Count -ne 1) { throw "The source item '$($item.name)' is unavailable for verification." }
        $pair = Resolve-PromotionPair $source[0] $TargetItems
        if (-not $pair.Item -or ($item.action -eq "update" -and $item.targetId -ne $pair.Item.itemId)) {
            throw "The destination pairing for '$($item.name)' could not be verified."
        }
        @{ id = $pair.Item.itemId; name = $pair.Item.itemDisplayName; type = $item.type; action = $item.action }
    }
}

function Update-PromotionRecord {
    param($Record)
    if ($Record.preview.api -eq "PowerBIUser") {
        $Record.phase = "verification-failed"
        $Record.running = $false
        $Record.error = "Check this older dataflow deployment in Power BI Service."
        return
    }
    $base = "deploymentPipelines/$($Record.preview.transition.pipelineId)"
    $now = [DateTimeOffset]::UtcNow
    $Record.nextPoll = $now.AddSeconds(5).ToUnixTimeSeconds()
    if ($Record.phase -eq "reconciling") {
        $candidates = @(Find-PromotionInHistory $Record $base)
        if ($candidates.Count -eq 1) {
            $Record.deploymentId = [string]$candidates[0].id
            $Record.phase = "submitted"
            $Record.error = ""
        } else {
            $Record.error = "Fabric acceptance is still uncertain. The app is checking deployment history. Review the pipeline history before taking action in the service."
            $Record.nextPoll = $now.AddSeconds(30).ToUnixTimeSeconds()
            return
        }
    }
    if ($Record.phase -eq "submitted") {
        $path = if ($Record.deploymentId) { "$base/operations/$($Record.deploymentId)" } else { "operations/$($Record.serviceOperationId)" }
        try {
            $reply = Invoke-PromotionService Fabric $path
        } catch {
            # The pipeline history entry can appear after the operation itself.
            if ($Record.deploymentId -and $Record.serviceOperationId -and $_.Exception.Data["HttpStatus"] -eq 404) {
                $reply = Invoke-PromotionService Fabric "operations/$($Record.serviceOperationId)"
            } else { throw }
        }
        switch ($reply.Data.status) {
            "Succeeded" {
                $Record.phase = "verifying"
                $Record.verificationDeadline = $now.AddMinutes(2).ToUnixTimeSeconds()
            }
            { $_ -in @("Failed", "Canceled", "Cancelled") } {
                $Record.phase = "failed"
                $Record.running = $false
                $Record.error = "Fabric marked the deployment as $($reply.Data.status.ToLowerInvariant())."
                if ($reply.Data.error.message) { $Record.error += " $(Get-RebindSafeText $reply.Data.error.message 500)" }
                if (@($Record.preview.connected | Where-Object selected).Count) {
                    $steps = @(Get-PromotionExecutionItems $reply.Data)
                    $itemStatuses = foreach ($item in (Get-PromotionSelectedItems $Record.preview)) {
                        $step = $steps | Where-Object id -eq $item.id | Select-Object -First 1
                        if ($step.status) { "$($item.name) - $($step.status)" }
                    }
                    $Record.error += " Check the results in Fabric history before retrying."
                    if ($itemStatuses) { $Record.error += " $($itemStatuses -join '. ')." }
                }
            }
            default {
                $Record.error = ""
                $Record.nextPoll = $now.AddSeconds((Get-PromotionRetryAfter $reply.Headers)).ToUnixTimeSeconds()
            }
        }
    }
    if ($Record.phase -eq "verifying") {
        try {
            $transition = $Record.preview.transition
            $source = @(Get-PromotionStageItems $transition.pipelineId $transition.source.id)
            $target = @(Get-PromotionStageItems $transition.pipelineId $transition.target.id)
            $models = @(Confirm-PromotionModels $Record.preview $source $target)
            if ($Record.preview.report) {
                $Record.result = Confirm-PromotionReport $Record.preview $source $target ($models | Select-Object -First 1)
                Set-RebindStateValue $Record "connectedResults" $models
            } else {
                $Record.result = $models[0]
            }
            $Record.phase = "done"
            $Record.running = $false
            $Record.error = ""
        } catch {
            $Record.error = "Fabric completed the deployment. $(Get-RebindSafeText $_.Exception.Message 500)"
            if ($now.ToUnixTimeSeconds() -ge $Record.verificationDeadline) {
                $Record.phase = "verification-failed"
                $Record.running = $false
            }
        }
    }
}

function Get-PromotionStatus {
    param([hashtable]$Paths)
    $record = Get-PromotionRecord $Paths.PromotionStatusFile
    if (-not $record.running -or $record.nextPoll -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
        return Get-PromotionPublicStatus $record
    }
    $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId $record.operationId -Kind "promote-status"
    if (-not $lock) { return Get-PromotionPublicStatus $record }
    try {
        $record = Get-PromotionRecord $Paths.PromotionStatusFile
        if ($record.running -and $record.nextPoll -le [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
            try {
                Update-PromotionRecord $record
            } catch {
                $record.error = "Status check interrupted. $(Get-RebindSafeText $_.Exception.Message 500)"
                $record.nextPoll = [DateTimeOffset]::UtcNow.AddSeconds([Math]::Max(10, [int]$_.Exception.Data["RetryAfter"])).ToUnixTimeSeconds()
            }
            Write-RebindJsonAtomic -Path $Paths.PromotionStatusFile -Value $record
        }
        return Get-PromotionPublicStatus $record
    } finally {
        $lock.Dispose()
    }
}

function Invoke-PromotionRequest {
    param([string]$Action, $Request, [hashtable]$Paths)
    try {
        switch ($Action) {
            "status" { return @{ Status = 200; Body = Get-PromotionStatus $Paths } }
            "recover" { return @{ Status = 200; Body = Restore-PromotionTracking $Request $Paths } }
            "options" { return @{ Status = 200; Body = @{ transitions = @(Get-PromotionTransitions) } } }
            "reports" {
                $transition = Get-PromotionTransition $Request
                $items = @(Get-PromotionStageItems $transition.pipelineId $transition.source.id | Sort-Object itemDisplayName)
                return @{ Status = 200; Body = @{
                    reports = @($items | Where-Object itemType -eq "Report" | ForEach-Object { @{ id = $_.itemId; name = $_.itemDisplayName } })
                    models = @($items | Where-Object itemType -eq "SemanticModel" | ForEach-Object { @{ id = $_.itemId; name = $_.itemDisplayName } })
                } }
            }
            "preview" {
                $script:promotionPlan = $null
                $preview = New-PromotionPreview $Request
                $script:promotionPlan = @{
                    id = [Guid]::NewGuid().ToString("N")
                    request = $Request
                    hash = Get-PromotionPreviewHash $preview
                    preview = $preview
                    expires = [DateTime]::UtcNow.AddHours(1)
                    comparison = $null
                    differences = $null
                    review = $null
                }
                return @{ Status = 200; Body = @{ planId = $script:promotionPlan.id; preview = $preview } }
            }
        }

        if ($Action -eq "confirm") {
            $record = Get-PromotionRecord $Paths.PromotionStatusFile
            if ($Request.planId -and $Request.planId -eq $record.planId) {
                return @{ Status = 200; Body = Get-PromotionPublicStatus $record }
            }
        }
        $plan = $script:promotionPlan
        if (-not ($Request.planId -and $plan -and $Request.planId -eq $plan.id -and $plan.expires -gt [DateTime]::UtcNow)) {
            return @{ Status = 409; Body = @{ error = "The deployment preview is no longer current. Preview the item again."; changed = $true } }
        }
        if ($Action -eq "diff") {
            if (-not $plan.preview.destinationReport) {
                return @{ Status = 200; Body = @{ phase = "unavailable"; error = "There is no paired destination report to compare." } }
            }
            try {
                if (-not $plan.differences) {
                    if (-not $plan.comparison) { $plan.comparison = New-PromotionComparison $plan.preview }
                    $plan.differences = Get-PromotionComparison $plan.comparison
                }
                if ($plan.differences) {
                    $plan.comparison = $null
                    return @{ Status = 200; Body = @{ phase = "ready"; changes = $plan.differences.changes } }
                }
                $ready = @(@($plan.comparison.source, $plan.comparison.target) | Where-Object { $null -ne $_.result }).Count
                return @{ Status = 202; Body = @{ phase = "loading"; readyDefinitions = $ready } }
            } catch {
                $plan.comparison = $null
                return @{ Status = 200; Body = @{ phase = "unavailable"; error = Get-RebindSafeText $_.Exception.Message 500 } }
            }
        }

        if (@($plan.preview.blockers).Count -gt 0) { return @{ Status = 409; Body = @{ error = $plan.preview.blockers[0] } } }
        if ($null -ne $Request.note -and ($Request.note -isnot [string] -or $Request.note.Length -gt 1024)) {
            return @{ Status = 400; Body = @{ error = "Enter a deployment note of up to 1,024 characters." } }
        }
        if ($plan.comparison) { return @{ Status = 409; Body = @{ error = "Wait for View differences to finish before confirming." } } }
        if ($plan.differences) {
            try {
                if (-not $plan.review -or $plan.review.note -cne [string]$Request.note) {
                    $plan.review = @{ comparison = New-PromotionComparison $plan.preview; note = [string]$Request.note }
                }
                $checked = Get-PromotionComparison $plan.review.comparison
                if (-not $checked) { return @{ Status = 202; Body = @{ phase = "reviewing" } } }
                $plan.review = $null
                if ($checked.version -cne $plan.differences.version) {
                    $script:promotionPlan = $null
                    return @{ Status = 409; Body = @{ error = "A report definition changed. Review a fresh preview and confirm again."; changed = $true } }
                }
            } catch {
                $script:promotionPlan = $null
                return @{ Status = 409; Body = @{ error = "The differences could not be rechecked. $(Get-RebindSafeText $_.Exception.Message 400)"; changed = $true } }
            }
        }
        $result = Start-Promotion $plan ([string]$Request.note) $Paths
        if ($result.Status -eq 200 -or $result.Body.changed) { $script:promotionPlan = $null }
        return $result
    } catch {
        $status = [int]$_.Exception.Data["HttpStatus"]
        if ($status -notin @(401, 403, 404, 429)) { $status = 400 }
        return @{ Status = $status; Body = @{ error = Get-RebindSafeText $_.Exception.Message 600 } }
    }
}
