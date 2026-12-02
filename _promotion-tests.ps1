# Offline tests for report and semantic model deployment. All service responses are mocked.
$ErrorActionPreference = "Stop"
. "$PSScriptRoot\runtime\deploy-core.ps1"
. "$PSScriptRoot\runtime\deploy-promotion.ps1"
$script:checks = 0

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    $script:checks++
}

function New-TestId([int]$Number) { "00000000-0000-0000-0000-$($Number.ToString('000000000000'))" }
$pipeline = New-TestId 1
$stages = @(for ($i = 0; $i -lt 3; $i++) {
    [pscustomobject]@{ id = New-TestId (10 + $i); workspaceId = New-TestId (20 + $i); order = $i; displayName = @("Development", "Test", "Production")[$i] }
})
$sourceReport = New-TestId 31
$targetReport = New-TestId 32
$sourceModel = New-TestId 41
$targetModel = New-TestId 42
$deployment = New-TestId 51
$operation = New-TestId 52
$actor = New-TestId 53
$definitionOperation = New-TestId 54
$flow = New-TestId 61
$link = "https://app.powerbi.com/groups/$($stages[1].workspaceId)/reports/$targetReport"
$request = [pscustomobject]@{
    pipelineId = $pipeline; sourceStageId = $stages[0].id; targetStageId = $stages[1].id; reportId = $sourceReport
}

function New-Definition($PageText, $ModelId, [switch]$AddedVisual, [switch]$Reordered) {
    $pageJson = if ($Reordered) { "{ ""x"": 1, ""displayName"": ""$PageText"" }" } else { "{""displayName"":""$PageText"",""x"":1}" }
    $content = @{
        "definition.pbir" = "{""datasetReference"":{""byConnection"":{""connectionString"":""semanticmodelid=$ModelId""}},""version"":""4.0""}"
        ".platform" = "{""itemId"":""$ModelId""}"
        "definition/pages/page-a/page.json" = $pageJson
        "definition/pages/page-a/visuals/visual-1/visual.json" = '{"visual":{"visualType":"table"}}'
    }
    if ($AddedVisual) { $content["definition/pages/page-a/visuals/visual-2/visual.json"] = '{"visual":{"visualType":"card"}}' }
    return @{ definition = @{ parts = @(foreach ($path in $content.Keys) {
        @{ path = $path; payloadType = "InlineBase64"; payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($content[$path])) }
    }) } }
}

$script:fixture = @{
    reportPair = $true
    modelPair = $true
    ambiguous = $false
    sourceBinding = $sourceModel
    targetBinding = $targetModel
    link = $link
    flowsDenied = $false
    definitionRead = "ready"
    sourceDefinition = New-Definition "Source page" $sourceModel -AddedVisual
    targetDefinition = New-Definition "Original page" $targetModel
    submission = "accepted"
    submits = 0
    historyCount = 0
    remoteStatus = "Succeeded"
    detailsNote = ""
    lastSubmission = $null
    flowWorkspace = $stages[0].workspaceId
}

function Get-PromotionActor { return $script:actor }

function Throw-WebTestError([int]$Status, [string]$Message) {
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data["HttpStatus"] = $Status
    throw $failure
}

function Invoke-PromotionService {
    param($Api, $Path, $Method = "GET", $Body = $null)
    $base = "deploymentPipelines/$script:pipeline"
    switch -Wildcard ($Path) {
        "deploymentPipelines" { $data = [pscustomobject]@{ value = @([pscustomobject]@{ id = $script:pipeline; displayName = "Mock pipeline" }) } }
        "$base" { $data = [pscustomobject]@{ id = $script:pipeline; displayName = "Mock pipeline" } }
        "$base/stages" { $data = [pscustomobject]@{ value = $script:stages[0..1]; continuationToken = "more" } }
        "$base/stages?continuationToken=more" { $data = [pscustomobject]@{ value = @($script:stages[2]) } }
        "$base/stages/$($script:stages[0].id)/items" {
            $data = [pscustomobject]@{ value = @(
                [pscustomobject]@{ itemId = $script:sourceReport; itemDisplayName = "Report"; itemType = "Report"; targetItemId = if ($script:fixture.reportPair) { $script:targetReport } }
                [pscustomobject]@{ itemId = $script:sourceModel; itemDisplayName = "Dev model"; itemType = "SemanticModel"; targetItemId = if ($script:fixture.modelPair) { $script:targetModel } }
                [pscustomobject]@{ itemId = $script:flow; itemDisplayName = "Upstream flow"; itemType = "Dataflow" }
            ) }
        }
        "$base/stages/$($script:stages[1].id)/items" {
            $items = @(
                [pscustomobject]@{ itemId = $script:targetReport; itemDisplayName = "Report"; itemType = "Report"; sourceItemId = if ($script:fixture.reportPair) { $script:sourceReport } }
            )
            if ($script:fixture.modelPair) {
                $items += [pscustomobject]@{ itemId = $script:targetModel; itemDisplayName = "Test model"; itemType = "SemanticModel"; sourceItemId = $script:sourceModel }
            }
            if ($script:fixture.ambiguous) {
                $items += [pscustomobject]@{ itemId = New-TestId 333; itemDisplayName = "Extra report"; itemType = "Report"; sourceItemId = $script:sourceReport }
            }
            $data = [pscustomobject]@{ value = $items }
        }
        "groups/$($script:stages[0].workspaceId)/reports/$script:sourceReport" { $data = [pscustomobject]@{ id = $script:sourceReport; name = "Report"; datasetId = $script:fixture.sourceBinding } }
        "groups/$($script:stages[1].workspaceId)/reports/$script:targetReport" {
            $data = [pscustomobject]@{ id = $script:targetReport; name = "Report"; datasetId = $script:fixture.targetBinding; webUrl = $script:fixture.link }
        }
        "groups/$($script:stages[0].workspaceId)/datasets/upstreamDataflows" {
            $data = [pscustomobject]@{ value = @(
                [pscustomobject]@{ datasetObjectId = $script:sourceModel; dataflowObjectId = $script:flow; workspaceObjectId = $script:fixture.flowWorkspace }
                [pscustomobject]@{ datasetObjectId = New-TestId 99; dataflowObjectId = New-TestId 98; workspaceObjectId = $script:stages[0].workspaceId }
            ) }
        }
        "groups/$($script:stages[1].workspaceId)/datasets/upstreamDataflows" {
            if ($script:fixture.flowsDenied) { Throw-WebTestError 403 "Lineage denied." }
            $data = [pscustomobject]@{ value = @() }
        }
        "groups/$($script:stages[0].workspaceId)/dataflows" {
            $data = [pscustomobject]@{ value = @([pscustomobject]@{ objectId = $script:flow; name = "Upstream flow" }) }
        }
        "workspaces/$($script:stages[0].workspaceId)/reports/$script:sourceReport/getDefinition?format=PBIR" {
            if ($script:fixture.definitionRead -eq "denied") { Throw-WebTestError 403 "Definition denied." }
            if ($script:fixture.definitionRead -eq "accepted") {
                return @{ Status = 202; Headers = @{ "x-ms-operation-id" = $script:definitionOperation; "Retry-After" = "1" } }
            }
            $data = $script:fixture.sourceDefinition
        }
        "workspaces/$($script:stages[1].workspaceId)/reports/$script:targetReport/getDefinition?format=PBIR" { $data = $script:fixture.targetDefinition }
        "operations/$script:definitionOperation" { $data = @{ status = "Succeeded" } }
        "operations/$script:definitionOperation/result" { $data = $script:fixture.sourceDefinition }
        "$base/operations" {
            $rows = @(for ($i = 0; $i -lt $script:fixture.historyCount; $i++) {
                $id = if ($i -eq 0) { $script:deployment } else { New-TestId 55 }
                [pscustomobject]@{ id = $id; performedBy = @{ id = $script:actor }; executionStartTime = [DateTimeOffset]::UtcNow.ToString("o")
                    sourceStageId = $script:stages[0].id; targetStageId = $script:stages[1].id }
            })
            $data = [pscustomobject]@{ value = $rows }
        }
        "$base/operations/*" {
            $data = @{ status = $script:fixture.remoteStatus; id = ($Path -split '/')[-1]; note = @{ content = $script:fixture.detailsNote }
                performedBy = @{ id = $script:actor }; executionStartTime = [DateTimeOffset]::UtcNow.ToString("o")
                sourceStageId = $script:stages[0].id; targetStageId = $script:stages[1].id
                executionPlan = @{ steps = @(@{ sourceAndTarget = @{
                    sourceItemId = $script:sourceReport; targetItemId = $script:targetReport; itemType = "Report"
                } }) } }
        }
        "operations/$script:operation" { $data = @{ status = $script:fixture.remoteStatus } }
        "$base/deploy" {
            $script:fixture.submits++
            $script:fixture.lastSubmission = $Body
            $script:fixture.detailsNote = [string]$Body.note
            $script:fixture.savedBeforePost = Get-PromotionRecord $script:paths.PromotionStatusFile
            if ($script:fixture.submission -eq "lost") { throw "Connection interrupted." }
            if ($script:fixture.submission -eq "denied") { Throw-WebTestError 403 "Deployment permission denied." }
            return @{ Status = 202; Headers = @{ "x-ms-operation-id" = $script:operation; "deployment-id" = $script:deployment; "Retry-After" = "20" } }
        }
        default { throw "Unexpected mocked service request: $Method $Api $Path" }
    }
    return @{ Status = 200; Data = $data; Headers = @{} }
}

function Reset-Poll([switch]$ExpireVerification) {
    $state = Get-PromotionRecord $paths.PromotionStatusFile
    $state.nextPoll = 0
    if ($ExpireVerification) { $state.verificationDeadline = 0 }
    Write-RebindJsonAtomic -Path $paths.PromotionStatusFile -Value $state
}

$folder = Join-Path ([IO.Path]::GetTempPath()) ("promotion-test-" + [Guid]::NewGuid().ToString("N"))
[IO.Directory]::CreateDirectory($folder) | Out-Null
$paths = @{ LockFile = Join-Path $folder "deploy.lock"; PromotionStatusFile = Join-Path $folder "promotion.json" }
try {
    $options = Invoke-PromotionRequest "options" ([pscustomobject]@{}) $paths
    Assert ($options.Status -eq 200 -and $options.Body.transitions.Count -eq 2) "Both forward transitions found with pagination."
    Assert ($options.Body.transitions[1].target.name -eq "Production") "Second transition is Test to Production."
    $forward = $request.PSObject.Copy()
    $forward.targetStageId = $stages[2].id
    Assert ((Invoke-PromotionRequest "reports" $forward $paths).Status -eq 400) "Development to Production is rejected."
    $reports = Invoke-PromotionRequest "reports" $request $paths
    Assert ($reports.Body.reports.Count -eq 1 -and $reports.Body.reports[0].id -eq $sourceReport) "The source report is selectable."
    Assert ($reports.Body.models.Count -eq 1 -and $reports.Body.models[0].id -eq $sourceModel) "The source model is selectable, with no dataflow in either list."

    $prepared = Invoke-PromotionRequest "preview" $request $paths
    if ($prepared.Status -ne 200) { throw $prepared.Body.error }
    $view = $prepared.Body.preview
    Assert ($view.action -eq "update" -and $view.destinationReport.id -eq $targetReport) "Report update uses service pairing."
    Assert ($view.destinationModel.id -eq $targetModel -and $view.blockers.Count -eq 0) "Expected destination model is paired to the actual source model."
    Assert ($view.sourceDataflows.items.Count -eq 1 -and $view.sourceDataflows.items[0].name -eq "Upstream flow") "Dataflows are filtered by model ID and named."
    Assert ($view.targetDataflows.available -and $view.targetDataflows.items.Count -eq 0) "An empty lineage response is known to have zero links."
    $script:fixture.flowsDenied = $true
    $view = New-PromotionPreview $request
    Assert (-not $view.targetDataflows.available -and $view.targetDataflows.error -match "denied") "Denied lineage is unavailable, not empty."
    $script:fixture.flowsDenied = $false

    $script:fixture.reportPair = $false
    $view = New-PromotionPreview $request
    Assert ($view.action -eq "create" -and $view.warnings.Count -eq 1) "A same-name but unpaired report does not overwrite."
    $script:fixture.reportPair = $true
    $script:fixture.ambiguous = $true
    $view = New-PromotionPreview $request
    Assert ($view.action -eq "unknown" -and $view.blockers.Count -eq 1) "Conflicting pairing blocks a submit."
    $script:fixture.ambiguous = $false
    $script:fixture.modelPair = $false
    Assert ((New-PromotionPreview $request).blockers[0] -match "no paired model") "Missing paired model blocks a submit."
    $script:fixture.modelPair = $true
    $script:fixture.sourceBinding = New-TestId 77
    Assert ((New-PromotionPreview $request).blockers[0] -match "own stage") "Off-stage model binding blocks a submit."
    $script:fixture.sourceBinding = $sourceModel

    $sm = ConvertFrom-PromotionDefinition (New-Definition "Same" $sourceModel)
    $tm = ConvertFrom-PromotionDefinition (New-Definition "Same" $targetModel -Reordered)
    Assert ((Compare-PromotionDefinitions $sm $tm).changes.Count -eq 0) "Model, item ID, property order and whitespace are excluded from content differences."
    $diffRequest = [pscustomobject]@{ planId = $prepared.Body.planId }
    $script:fixture.definitionRead = "denied"
    Assert ((Invoke-PromotionRequest "diff" $diffRequest $paths).Body.phase -eq "unavailable") "Definition denial is shown in the preview."
    $script:fixture.definitionRead = "accepted"
    $loading = Invoke-PromotionRequest "diff" $diffRequest $paths
    Assert ($loading.Status -eq 202 -and $loading.Body.readyDefinitions -eq 1) "A pending comparison reports how many definitions are ready."
    $script:promotionPlan.comparison.source.next = [DateTime]::UtcNow.AddSeconds(-1)
    $diff = Invoke-PromotionRequest "diff" $diffRequest $paths
    Assert ($diff.Body.phase -eq "ready" -and $diff.Body.changes.Count -eq 2) "Asynchronous comparison shows page and visual changes."
    Assert (@($diff.Body.changes | Where-Object { $_.kind -eq "Visual" -and $_.change -eq "Added" }).Count -eq 1) "Visual addition is classified."
    $reversed = Compare-PromotionDefinitions $tm (ConvertFrom-PromotionDefinition $script:fixture.sourceDefinition)
    Assert (@($reversed.changes | Where-Object { $_.kind -eq "Visual" -and $_.change -eq "Removed" }).Count -eq 1) "Visual removal is classified."
    $script:fixture.definitionRead = "ready"
    $script:fixture.sourceDefinition = New-Definition "A different edit" $sourceModel
    Assert ((Invoke-PromotionRequest "confirm" $diffRequest $paths).Body.changed) "Changes to reviewed definitions require a new preview."
    Assert ($script:fixture.submits -eq 0) "Stale differences make no deployment request."

    $prepared = Invoke-PromotionRequest "preview" $request $paths
    $submit = [pscustomobject]@{ planId = $prepared.Body.planId; note = "a" * 1025 }
    Assert ((Invoke-PromotionRequest "confirm" $submit $paths).Status -eq 400) "Confirm rejects notes above the Fabric limit."
    $submit.note = "a" * 1024
    $script:fixture.targetBinding = New-TestId 79
    Assert ((Invoke-PromotionRequest "confirm" $submit $paths).Body.changed) "Binding changes invalidate a reviewed preview."
    Assert ($script:fixture.submits -eq 0) "Stale metadata makes no deployment request."
    $script:fixture.targetBinding = $targetModel

    $prepared = Invoke-PromotionRequest "preview" $request $paths
    $submit.planId = $prepared.Body.planId
    $accepted = Invoke-PromotionRequest "confirm" $submit $paths
    Assert ($accepted.Body.phase -eq "submitted" -and $accepted.Body.deploymentId -eq $deployment -and $accepted.Body.serviceOperationId -eq $operation) "Both service IDs are persisted."
    Assert ($script:fixture.savedBeforePost.phase -eq "reconciling") "Intent is persisted before the deploy request."
    Assert ($script:fixture.lastSubmission.items.Count -eq 1 -and $script:fixture.lastSubmission.items[0].sourceItemId -eq $sourceReport -and
        $script:fixture.lastSubmission.items[0].itemType -eq "Report") "Only the selected report is sent."
    Assert ($script:fixture.lastSubmission.note.Length -eq 1024) "A note at the limit is passed intact."
    Assert ((Invoke-PromotionRequest "confirm" $submit $paths).Body.operationId -eq $accepted.Body.operationId -and $script:fixture.submits -eq 1) "Duplicate confirmation attaches to the accepted operation."

    $script:promotionPlan = $null
    $script:fixture.remoteStatus = "Running"
    Reset-Poll
    Assert ((Get-PromotionStatus $paths).running) "A restarted app tracks the same running operation by service ID."
    $script:fixture.remoteStatus = "Succeeded"
    Reset-Poll
    $completed = Get-PromotionStatus $paths
    Assert ($completed.phase -eq "done" -and $completed.result.id -eq $targetReport -and $completed.result.url -eq $link) "Update verifies existing item, link and semantic model."

    $script:fixture.submission = "denied"
    $submit.planId = (Invoke-PromotionRequest "preview" $request $paths).Body.planId
    $rejected = Invoke-PromotionRequest "confirm" $submit $paths
    Assert ($rejected.Body.phase -eq "rejected" -and -not $rejected.Body.running -and $rejected.Body.error -match "permission denied") "A permission rejection is terminal and explains the issue."

    $script:fixture.submission = "lost"
    $submit.planId = (Invoke-PromotionRequest "preview" $request $paths).Body.planId
    $submit.note = "One promotion"
    $uncertain = Invoke-PromotionRequest "confirm" $submit $paths
    Assert ($uncertain.Body.phase -eq "reconciling" -and $uncertain.Body.running) "A lost response leaves an unresolved operation."
    $duplicate = Invoke-PromotionRequest "confirm" $submit $paths
    Assert ($duplicate.Body.operationId -eq $uncertain.Body.operationId -and $script:fixture.submits -eq 3) "Uncertain submission is not repeated."
    $newSubmit = [pscustomobject]@{ planId = (Invoke-PromotionRequest "preview" $request $paths).Body.planId; note = "Another promotion" }
    Assert ((Invoke-PromotionRequest "confirm" $newSubmit $paths).Status -eq 409) "A fresh plan cannot replace uncertain tracking."
    $script:fixture.historyCount = 2
    Reset-Poll
    Assert ((Get-PromotionStatus $paths).phase -eq "reconciling") "Multiple plausible history entries are not guessed."
    $recover = [pscustomobject]@{ operationId = $uncertain.Body.operationId; deploymentId = $deployment }
    $script:fixture.detailsNote = "Unrelated entry"
    Assert ((Invoke-PromotionRequest "recover" $recover $paths).Status -eq 400) "Manual tracking checks the report, stages, identity, and note."
    $script:fixture.detailsNote = $submit.note
    Assert ((Invoke-PromotionRequest "recover" $recover $paths).Body.deploymentId -eq $deployment) "A matching history ID can resume tracking without a second submission."
    $pending = Get-PromotionRecord $paths.PromotionStatusFile
    $pending.deploymentId = ""
    $pending.phase = "reconciling"
    Write-RebindJsonAtomic -Path $paths.PromotionStatusFile -Value $pending
    $script:fixture.historyCount = 1
    Reset-Poll
    $resolved = Get-PromotionStatus $paths
    Assert ($resolved.phase -eq "done" -and $resolved.deploymentId -eq $deployment -and $script:fixture.submits -eq 3) "Unique history match resumes by deployment ID."

    $script:fixture.historyCount = 0
    $script:fixture.submission = "accepted"
    $script:fixture.reportPair = $false
    $submit.planId = (Invoke-PromotionRequest "preview" $request $paths).Body.planId
    Assert ((Invoke-PromotionRequest "confirm" $submit $paths).Body.phase -eq "submitted") "Create submission is accepted."
    $script:fixture.reportPair = $true
    Reset-Poll
    Assert ((Get-PromotionStatus $paths).result.action -eq "create") "Create verifies the service-created pairing."

    $submit.planId = (Invoke-PromotionRequest "preview" $request $paths).Body.planId
    $null = Invoke-PromotionRequest "confirm" $submit $paths
    $script:fixture.targetBinding = New-TestId 81
    Reset-Poll
    Assert ((Get-PromotionStatus $paths).phase -eq "verifying") "Fabric success is separated from destination verification."
    Reset-Poll -ExpireVerification
    Assert ((Get-PromotionStatus $paths).phase -eq "verification-failed") "A wrong destination binding does not report a verified success."

    $script:fixture.targetBinding = $targetModel
    $view = (Invoke-PromotionRequest "preview" $request $paths).Body.preview
    Assert ($view.connected.Count -eq 1 -and -not $view.connected[0].selected -and $view.sourceDataflows.items.Count -eq 1) "The report preview offers its model and shows the dataflow as a reference."
    $withModel = $request.PSObject.Copy()
    $withModel | Add-Member connectedIds @($sourceModel)
    $selectedModel = Invoke-PromotionRequest "preview" $withModel $paths
    $modelBody = New-PromotionDeploymentBody $selectedModel.Body.preview ""
    Assert (($modelBody.items.itemType -join ',') -eq "Report,SemanticModel") "A model can deploy with the report."
    $script:fixture.modelPair = $false
    $newModel = (Invoke-PromotionRequest "preview" $withModel $paths).Body.preview
    Assert ($newModel.blockers.Count -eq 0 -and $newModel.connected[0].action -eq "create") "Selecting the model allows a missing destination model to be created."
    $script:fixture.modelPair = $true

    $withFlow = $request.PSObject.Copy()
    $withFlow | Add-Member connectedIds @($flow)
    $blocked = Invoke-PromotionRequest "preview" $withFlow $paths
    Assert ($blocked.Body.preview.blockers[0] -match "Dataflows are currently unsupported") "A dataflow ID cannot be included through the API."
    $submit.planId = $blocked.Body.planId
    Assert ((Invoke-PromotionRequest "confirm" $submit $paths).Status -eq 409) "A dataflow cannot reach submission."

    $standalone = [pscustomobject]@{
        pipelineId = $pipeline; sourceStageId = $stages[0].id; targetStageId = $stages[1].id; modelId = $sourceModel
    }
    $script:fixture.modelPair = $false
    $createModel = Invoke-PromotionRequest "preview" $standalone $paths
    Assert ($createModel.Body.preview.action -eq "create") "A standalone model can be previewed for creation."
    $script:fixture.modelPair = $true
    $modelPlan = Invoke-PromotionRequest "preview" $standalone $paths
    Assert ($modelPlan.Body.preview.action -eq "update" -and $modelPlan.Body.preview.destinationModel.id -eq $targetModel) "The model-only preview uses the paired Test ID."
    Assert ((Invoke-PromotionRequest "diff" ([pscustomobject]@{ planId = $modelPlan.Body.planId }) $paths).Body.phase -eq "unavailable") "Report differences are unavailable for model-only deployment."
    $submit.planId = $modelPlan.Body.planId
    $modelAccepted = Invoke-PromotionRequest "confirm" $submit $paths
    Assert ($modelAccepted.Body.phase -eq "submitted" -and $modelAccepted.Body.itemType -eq "SemanticModel") "A standalone model is submitted as a semantic model operation."
    $modelItems = $script:fixture.lastSubmission.items
    Assert ($modelItems.Count -eq 1 -and $modelItems[0].itemType -eq "SemanticModel" -and $modelItems[0].sourceItemId -eq $sourceModel) "The service request contains exactly the standalone semantic model."
    Reset-Poll
    $modelDone = Get-PromotionStatus $paths
    Assert ($modelDone.phase -eq "done" -and $modelDone.result.id -eq $targetModel) "Model-only completion verifies the existing Test model ID."

} finally {
    $resolvedFolder = [IO.Path]::GetFullPath($folder)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedFolder.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedFolder) -match '^promotion-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $resolvedFolder -Recurse -Force
    }
}
Write-Host "Report promotion tests OK ($script:checks checks)"
