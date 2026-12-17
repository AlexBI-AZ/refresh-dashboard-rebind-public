# Offline tests for the Deploy tab's engine (runtime\deploy-core.ps1), the worker
# (runtime\Invoke-DeployRun.ps1 logic) and the Python bridge (runtime\fabric_deploy.py).
# A disposable PBIP folder is built in %TEMP%; Power BI is an in-memory fake and fabric-cicd
# is a fake Python package put first on PYTHONPATH. Nothing signs in, nothing is published.
# The worker tests need any Python 3 on PATH (or POWERBI_DEPLOY_TEST_PYTHON); without one
# they are reported as skipped.
#
# Run: powershell -ExecutionPolicy Bypass -File _deploy-tests.ps1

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

. (Join-Path $PSScriptRoot "runtime\refresh-catalog.ps1")
. (Join-Path $PSScriptRoot "runtime\deploy-core.ps1")

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("deploy-tests-" + [Guid]::NewGuid().ToString("N"))
$utf8 = New-Object System.Text.UTF8Encoding($false)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
function Write-Fixture([string]$Relative, [string]$Text, [System.Text.Encoding]$Encoding = $utf8) {
    $path = Join-Path $root $Relative
    [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($path)) | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, $Encoding)
}
function Get-FolderHashes([string]$Folder) {
    $map = @{}
    foreach ($file in Get-ChildItem -LiteralPath $Folder -Recurse -File -Force) {
        $map[$file.FullName.Substring($Folder.Length)] = Get-RebindHash ([System.IO.File]::ReadAllBytes($file.FullName))
    }
    return $map
}
function Test-SameHashes($Before, $After) {
    if ($Before.Count -ne $After.Count) { return $false }
    foreach ($key in $Before.Keys) { if ($After[$key] -ne $Before[$key]) { return $false } }
    return $true
}

# IDs: W1 is the source environment, W2 a shared workspace, T the target.
$W1 = "00000000-0000-0000-0000-000000000a01"; $W2 = "00000000-0000-0000-0000-000000000a02"
$T = "00000000-0000-0000-0000-000000000a09"
$D1 = "00000000-0000-0000-0000-000000000d01"; $D2 = "00000000-0000-0000-0000-000000000d02"; $D3 = "00000000-0000-0000-0000-000000000d03"
$T1 = "00000000-0000-0000-0000-000000000e01"; $T2a = "00000000-0000-0000-0000-000000000e2a"; $T2b = "00000000-0000-0000-0000-000000000e2b"
$L1 = "00000000-0000-0000-0000-000000000c01"
$query = {
    param([string]$Name, [string]$Workspace, [string]$Dataflow)
    @"
expression '$Name' =
		let
		    Source = PowerPlatform.Dataflows(null),
		    Workspaces = Source{[Id="Workspaces"]}[Data],
		    #"$Workspace" = Workspaces{[workspaceId="$Workspace"]}[Data],
		    #"$Dataflow" = #"$Workspace"{[dataflowId="$Dataflow"]}[Data],
		    Result = #"$Dataflow"{[entity="$Name",version=""]}[Data]
		in
		    Result
	lineageTag: 00000000-0000-0000-0000-000000000f0e

"@
}

function New-Fixture {
    if ([System.IO.Directory]::Exists($root)) { [System.IO.Directory]::Delete($root, $true) }
    Write-Fixture "Sales.pbip" '{"version":"1.0","artifacts":[{"report":{"path":"Sales.Report"}}]}'
    Write-Fixture "Sales.SemanticModel\.platform" '{"metadata":{"type":"SemanticModel","displayName":"Sales"},"config":{"version":"2.0","logicalId":"00000000-0000-0000-0000-000000000f01"}}'
    Write-Fixture "Sales.SemanticModel\definition.pbism" '{"version":"4.0"}'
    $expressions = (& $query "Alpha" $W1 $D1) + (& $query "Beta" $W1 $D2) + (& $query "Shared" $W2 $D3)
    # The shared workspace is also read by a Lakehouse query, which Deploy cannot remap.
    $expressions += "expression 'Lake' =`n`t`tlet`n`t`t    Source = Lakehouse.Contents(null){[workspaceId=""$W2""]}[Data]{[lakehouseId=""$L1""]}[Data]`n`t`tin`n`t`t    Source`n`n"
    # An upper-case copy of D1 must be replaced too (GUIDs are matched case-insensitively).
    $expressions += "/// note $($D1.ToUpperInvariant())`n"
    Write-Fixture "Sales.SemanticModel\definition\expressions.tmdl" $expressions
    Write-Fixture "Sales.SemanticModel\definition\model.tmdl" ("model Model`n`tculture: ru-RU // " + [char]0x041F + [char]0x0440 + [char]0x043E + "`n") $utf8Bom
    Write-Fixture "Sales.SemanticModel\.pbi\cache.abf" "binary cache $D1"
    Write-Fixture "Sales.SemanticModel\.pbi\localSettings.json" "{""x"":""$D1""}"
    Write-Fixture "Sales.Report\.platform" '{"metadata":{"type":"Report","displayName":"Sales"},"config":{"version":"2.0","logicalId":"00000000-0000-0000-0000-000000000f02"}}'
    Write-Fixture "Sales.Report\definition.pbir" '{"version":"4.0","datasetReference":{"byPath":{"path":"../Sales.SemanticModel"}}}'
    Write-Fixture "Sales.Report\definition\report.json" '{"themeCollection":{}}'
    Write-Fixture "Flows.Dataflow\.platform" '{"metadata":{"type":"Dataflow","displayName":"Flows"},"config":{"logicalId":"00000000-0000-0000-0000-000000000f03"}}'
}

$catalog = [pscustomobject]@{
    dataflows = @([pscustomobject]@{ id = $T1; name = "Alpha" }, [pscustomobject]@{ id = $T2a; name = "Beta" }, [pscustomobject]@{ id = $T2b; name = "beta " })
    semanticModels = @([pscustomobject]@{ id = "00000000-0000-0000-0000-000000000b01"; name = "Sales" })
    reports = @()
    warnings = @()
}
$lookups = @{
    $W1 = @{ Ok = $true; Name = "BI PROD"; Dataflows = @(@{ id = $D1; name = "Alpha" }, @{ id = $D2; name = "Beta" }); Error = "" }
    $W2 = @{ Ok = $true; Name = "Shared"; Dataflows = @(@{ id = $D3; name = "Shared dates" }); Error = "" }
}
function New-TestPlan {
    param([string[]]$Types = @("SemanticModel", "Report"), [hashtable]$Actions = @{}, [hashtable]$Choices = @{}, $Catalog = $catalog, [hashtable]$Lookups = $lookups, [string]$Target = $T)
    New-DeployPlan -Project $script:project -References $script:refs -TargetWorkspaceId $Target -TargetWorkspaceName "BI DEV" -ItemTypes $Types `
        -SourceLookups $Lookups -TargetCatalog $Catalog -WorkspaceActions $Actions -DataflowChoices $Choices
}

try {
    New-Fixture
    $sourceBefore = Get-FolderHashes $root

    # --- the PBIP folder ----------------------------------------------------------------------
    $script:project = Get-DeployProject -Root $root
    Assert $project.Ok "project reads: $($project.Error)"
    Assert (@($project.Items).Count -eq 2) "model and report found"
    $report = @($project.Items | Where-Object type -eq "Report")[0]
    Assert ($report.binding -eq "byPath" -and $report.modelName -eq "Sales") "report is linked to its model by path"
    Assert (@($project.Ignored).Count -eq 1 -and $project.Ignored[0].type -eq "Dataflow") "other item types are listed as ignored"
    Assert (-not (Get-DeployProject -Root "").Ok) "empty path refused"
    Assert ((Get-DeployProject -Root "relative\folder").Error -match "full folder path") "relative path refused"
    Assert ((Get-DeployProject -Root (Join-Path $root "missing")).Error -match "does not exist") "missing folder refused"
    Assert ((Get-DeployProject -Root (Join-Path $root "Sales.Report\definition")).Error -match "No semantic model or report") "folder without items refused"

    # --- references --------------------------------------------------------------------------
    $script:refs = Get-DeployReferences -Project $project
    $paths = @($refs.Manifest | ForEach-Object { $_.path })
    Assert (-not ($paths -match '\\\.pbi\\')) ".pbi cache is not part of the manifest"
    Assert ($paths -contains "Sales.Report\.platform" -and $paths -contains "Sales.Report\definition.pbir") "every other file is in the manifest"
    Assert (@($refs.Workspaces).Count -eq 2) "two source workspaces"
    $byId = @{}; foreach ($d in $refs.Dataflows) { $byId[$d.id] = $d }
    Assert ($byId[$D1].workspaceId -eq $W1 -and $byId[$D2].workspaceId -eq $W1 -and $byId[$D3].workspaceId -eq $W2) "each dataflow is paired with its workspace"
    $wsById = @{}; foreach ($w in $refs.Workspaces) { $wsById[$w.id] = $w }
    Assert ($wsById[$W1].otherReferences -eq 0 -and $wsById[$W2].otherReferences -eq 1 -and @($wsById[$W2].otherKinds) -contains "lakehouseId") "a Lakehouse step is counted as another source"
    Assert (@($refs.Unreadable).Count -eq 0) "nothing unreadable"

    # --- the plan --------------------------------------------------------------------------------
    $plan = New-TestPlan
    $row = @{}; foreach ($d in $plan.dataflows) { $row[$d.id] = $d }
    Assert ($row[$D1].status -eq "matched" -and $row[$D1].targetId -eq $T1) "unique name match"
    Assert ($row[$D2].status -eq "choose" -and @($row[$D2].candidates).Count -eq 2) "two dataflows named Beta (trim, any case) need a choice"
    Assert ($row[$D3].status -eq "not-found") "no match for the shared dataflow"
    Assert (@($plan.blockers).Count -eq 3) "choose and not-found block Deploy"
    Assert ((@($plan.blockers) -join " ") -match "can only be kept") "a workspace with a Lakehouse step cannot be replaced"
    Assert ((@($plan.items | Where-Object type -eq "SemanticModel")[0]).action -eq "update") "existing model is updated"
    Assert ((@($plan.items | Where-Object type -eq "Report")[0]).action -eq "create") "missing report is created"

    $plan = New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2b }
    $row = @{}; foreach ($d in $plan.dataflows) { $row[$d.id] = $d }
    Assert (@($plan.blockers).Count -eq 0) "choices resolve the plan: $(@($plan.blockers) -join ' | ')"
    Assert ($row[$D2].status -eq "chosen" -and $row[$D2].targetId -eq $T2b) "chosen dataflow is used"
    Assert ($row[$D3].status -eq "keep") "a kept workspace keeps its dataflows"
    $maps = @{}; foreach ($r in $plan.replacements) { $maps[$r.from] = $r.to }
    Assert ($maps.Count -eq 3 -and $maps[$W1] -eq $T -and $maps[$D1] -eq $T1 -and $maps[$D2] -eq $T2b -and -not $maps.ContainsKey($W2)) "replacements cover the moved workspace and its dataflows only"
    $readyPlan = $plan

    $plan = New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = "00000000-0000-0000-0000-000000000f99" }
    Assert ((@($plan.warnings) -join " ") -match "ignored" -and ($plan.dataflows | Where-Object id -eq $D2).status -eq "choose") "a choice outside the target is ignored"

    $plan = New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T1 }
    Assert ((@($plan.warnings) -join " ") -match "same target dataflow") "two sources on one target are flagged"

    $plan = New-TestPlan -Target $W1 -Actions @{ $W2 = "keep" }
    Assert (@($plan.replacements).Count -eq 0 -and ($plan.workspaces | Where-Object id -eq $W1).action -eq "same") "deploying to the source workspace replaces nothing"

    $failing = @{ $W1 = @{ Ok = $false; Name = ""; Dataflows = @(); Error = "401 Unauthorized" }; $W2 = $lookups[$W2] }
    $plan = New-TestPlan -Lookups $failing -Actions @{ $W2 = "keep" }
    Assert ((@($plan.warnings) -join " ") -match "could not be read" -and @($plan.dataflows | Where-Object status -eq "not-found").Count -eq 2) "unreadable source names ask for a manual choice"

    $twoModels = [pscustomobject]@{ dataflows = $catalog.dataflows; reports = @(); warnings = @(); semanticModels = @([pscustomobject]@{ id = "x1"; name = "Sales" }, [pscustomobject]@{ id = "x2"; name = "Sales" }) }
    $plan = New-TestPlan -Catalog $twoModels -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2a }
    Assert ((@($plan.blockers) -join " ") -match "cannot tell which one") "two same-named target models block"

    $noModel = [pscustomobject]@{ dataflows = $catalog.dataflows; reports = @(); warnings = @(); semanticModels = @() }
    $plan = New-TestPlan -Types @("Report") -Catalog $noModel -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2a }
    Assert ((@($plan.blockers) -join " ") -match "Deploy the semantic model too") "report alone needs its model in the target"
    $plan = New-TestPlan -Types @("Report") -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2a }
    Assert (@($plan.blockers).Count -eq 0 -and (@($plan.items | Where-Object type -eq "Report")[0]).note -match "existing semantic model") "report alone uses the existing model"

    Write-Fixture "Sales.SemanticModel\model.bim" "{""model"":{""expressions"":[{""expression"":""workspaceId=\""$W1\""""}]}}"
    $bimProject = Get-DeployProject -Root $root
    $bimPlan = New-DeployPlan -Project $bimProject -References (Get-DeployReferences -Project $bimProject) -TargetWorkspaceId $T -ItemTypes @("SemanticModel") -SourceLookups $lookups -TargetCatalog $catalog -WorkspaceActions @{ $W2 = "keep" } -DataflowChoices @{ $D2 = $T2a }
    Assert ((@($bimPlan.blockers) -join " ") -match "model\.bim") "a model saved as model.bim is stopped"
    $bimReportOnly = New-DeployPlan -Project $bimProject -References (Get-DeployReferences -Project $bimProject) -TargetWorkspaceId $T -ItemTypes @("Report") -SourceLookups $lookups -TargetCatalog $catalog -WorkspaceActions @{ $W2 = "keep" } -DataflowChoices @{ $D2 = $T2a }
    Assert ((@($bimReportOnly.blockers) -join " ") -notmatch "model\.bim") "a report-only deploy is not stopped by the model's format"
    [System.IO.File]::Delete((Join-Path $root "Sales.SemanticModel\model.bim"))

    $sig1 = Get-DeployPlanSignature -Plan $readyPlan -Manifest $refs.Manifest
    $sig2 = Get-DeployPlanSignature -Plan (New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2b }) -Manifest $refs.Manifest
    $sig3 = Get-DeployPlanSignature -Plan (New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2a }) -Manifest $refs.Manifest
    $changed = @($refs.Manifest | ForEach-Object { [pscustomobject]@{ path = $_.path; hash = $(if ($_.path -like "*report.json") { "0" } else { $_.hash }) } })
    Assert ($sig1 -eq $sig2 -and $sig1 -ne $sig3 -and $sig1 -ne (Get-DeployPlanSignature -Plan $readyPlan -Manifest $changed)) "signature follows choices and file hashes"

    # --- the temporary copy ----------------------------------------------------------------------
    $staging = Join-Path $root "..\$(Split-Path $root -Leaf)-stage"
    $staging = [System.IO.Path]::GetFullPath($staging)
    $result = New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $readyPlan.replacements -StagingDir $staging
    $stagedText = [System.IO.File]::ReadAllText((Join-Path $staging "Sales.SemanticModel\definition\expressions.tmdl"))
    Assert (-not ($stagedText -match [regex]::Escape($W1)) -and -not ($stagedText -imatch [regex]::Escape($D1)) -and -not ($stagedText -match [regex]::Escape($D2))) "old IDs are gone from the copy"
    Assert (([regex]::Matches($stagedText, [regex]::Escape($W2))).Count -eq 4 -and $stagedText -match [regex]::Escape($D3)) "the kept workspace and dataflow stay"
    Assert ($result.totalReplacements -eq 13) "every occurrence counted, upper case included (got $($result.totalReplacements))"
    Assert (-not (Test-Path -LiteralPath (Join-Path $staging "Sales.SemanticModel\.pbi"))) ".pbi is not copied"
    $modelBytes = [System.IO.File]::ReadAllBytes((Join-Path $staging "Sales.SemanticModel\definition\model.tmdl"))
    Assert ($modelBytes[0] -eq 0xEF -and $modelBytes[1] -eq 0xBB) "byte order mark kept"
    Assert (Test-SameHashes $sourceBefore (Get-FolderHashes $root)) "the project folder is unchanged"
    [System.IO.Directory]::Delete($staging, $true)

    # Read-only source files are copied as writable files and the copy can be deleted.
    $readOnly = Join-Path $root "Sales.SemanticModel\definition\expressions.tmdl"
    [System.IO.File]::SetAttributes($readOnly, [System.IO.FileAttributes]::ReadOnly)
    try {
        $roResult = New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $readyPlan.replacements -StagingDir $staging
        Assert ($roResult.totalReplacements -eq 13) "a read-only source file is still replaced in the copy"
        Assert (([System.IO.File]::GetAttributes($readOnly) -band [System.IO.FileAttributes]::ReadOnly) -ne 0) "the source file keeps its attribute"
        [System.IO.File]::SetAttributes((Join-Path $staging "Sales.Report\definition\report.json"), [System.IO.FileAttributes]::ReadOnly)
        Remove-DeployFolder -Path $staging
        Assert (-not [System.IO.Directory]::Exists($staging)) "a copy with read-only files is deleted"
    } finally {
        [System.IO.File]::SetAttributes($readOnly, [System.IO.FileAttributes]::Normal)
    }

    # A chain (X -> Y and Y -> Z) is refused: Y could not be verified as gone.
    $chain = @([pscustomobject]@{ kind = "Dataflow"; label = "x"; from = $D1; to = $D2 }, [pscustomobject]@{ kind = "Dataflow"; label = "y"; from = $D2; to = $D3 })
    Assert-Throws { New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $chain -StagingDir $staging } "both replaced" "chained replacements are refused"
    if ([System.IO.Directory]::Exists($staging)) { [System.IO.Directory]::Delete($staging, $true) }
    $chainPlan = New-TestPlan -Actions @{ $W2 = "keep" } -Choices @{ $D2 = $T2b } -Catalog ([pscustomobject]@{ dataflows = @([pscustomobject]@{ id = $W1; name = "Alpha" }, [pscustomobject]@{ id = $T2b; name = "Beta" }); semanticModels = @(); reports = @(); warnings = @() })
    Assert ((@($chainPlan.blockers) -join " ") -match "both replaced") "the plan blocks a chain too"

    Write-Fixture "Sales.Report\definition\report.json" '{"themeCollection":{"edited":true}}'
    Assert-Throws { New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $readyPlan.replacements -StagingDir $staging } "was edited" "an edited file stops the run"
    [System.IO.Directory]::Delete($staging, $true)
    New-Fixture
    Write-Fixture "Sales.Report\definition\pages\new.json" '{}'
    Assert-Throws { New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $readyPlan.replacements -StagingDir $staging } "is new" "a new file stops the run"
    [System.IO.Directory]::Delete($staging, $true)
    New-Fixture
    [System.IO.File]::Delete((Join-Path $root "Sales.Report\definition\report.json"))
    Assert-Throws { New-DeployStaging -Root $root -Items $project.Items -Manifest $refs.Manifest -Replacements $readyPlan.replacements -StagingDir $staging } "is missing" "a deleted file stops the run"
    [System.IO.Directory]::Delete($staging, $true)
    New-Fixture

    # --- requests, profiles, run checks ------------------------------------------------------------
    $req = Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T.ToUpperInvariant(); itemTypes = @("Report", "SemanticModel"); workspaceActions = @([pscustomobject]@{ id = $W2; action = "Keep" }); dataflowChoices = @([pscustomobject]@{ fromId = $D2; toId = $T2b }) })
    Assert ($req.Ok -and $req.WorkspaceId -eq $T -and ($req.ItemTypes -join ",") -eq "SemanticModel,Report" -and $req.WorkspaceActions[0].action -eq "keep") "valid request normalised"
    Assert ((Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = "nope" })).Error -match "target workspace") "bad workspace refused"
    Assert ((Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T; itemTypes = @("Notebook") })).Error -match "Unknown item type") "unknown item type refused"
    Assert ((Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T; workspaceActions = @([pscustomobject]@{ id = $W2; action = "delete" }) })).Error -match "replace or keep") "unknown action refused"
    Assert ((Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T; dataflowChoices = "x" })).Error -match "must be a list") "choices must be a list"
    Assert (-not (Get-DeployPrepareRequest "text").Ok) "non-object refused"

    $profileFile = "$root-profiles.json"
    $saved = Save-DeployProfileFile -Path $profileFile -Json (ConvertTo-Json -InputObject @([pscustomobject]@{ name = "Sales to DEV"; pbipPath = $root; workspaceId = $T; workspaceName = "BI DEV"; itemTypes = @("SemanticModel"); workspaceActions = @(@{ id = $W2; action = "keep" }); dataflowChoices = @(@{ fromId = $D2; toId = $T2b }) }) -Depth 5)
    Assert ($saved.StatusCode -eq 200) "profile saved: $($saved.Body.error)"
    $read = Read-DeployProfileFile -Path $profileFile
    Assert ($read.Ok -and $read.Profiles[0].dataflowChoices[0].toId -eq $T2b -and $read.Profiles[0].itemTypes[0] -eq "SemanticModel") "profile round-trips"
    Assert ((Save-DeployProfileFile -Path $profileFile -Json '[{"name":"a"},{"name":"A"}]').Body.error -match "Two Deploy profiles") "duplicate names refused"
    Assert ((Save-DeployProfileFile -Path $profileFile -Json '[{"name":"a","workspaceId":"zz"}]').StatusCode -eq 400) "bad workspace ID refused"
    [System.IO.File]::WriteAllText($profileFile, "{broken", $utf8)
    Assert ((Save-DeployProfileFile -Path $profileFile -Json '[]').StatusCode -eq 409 -and [System.IO.File]::ReadAllText($profileFile) -eq "{broken") "an unreadable profile file is never overwritten"
    Assert ((Read-DeployProfileFile -Path (Join-Path $root "none.json")).Json -eq "[]") "missing profile file reads as empty"

    $stored = [pscustomobject]@{ PlanId = "abc"; Plan = $readyPlan; Manifest = $refs.Manifest; CreatedAt = (Get-Date) }
    Assert ((Test-DeployRunRequest -Body ([pscustomobject]@{ planId = "abc" }) -Stored $null) -match "No prepared plan") "no plan, no run"
    Assert ((Test-DeployRunRequest -Body ([pscustomobject]@{ planId = "old" }) -Stored $stored) -match "no longer the current") "stale plan refused"
    Assert ((Test-DeployRunRequest -Body ([pscustomobject]@{ planId = "abc" }) -Stored $stored) -eq "") "current plan accepted"
    $blocked = [pscustomobject]@{ PlanId = "abc"; Plan = (New-TestPlan); Manifest = $refs.Manifest; CreatedAt = (Get-Date) }
    Assert ((Test-DeployRunRequest -Body ([pscustomobject]@{ planId = "abc" }) -Stored $blocked) -match "problems to resolve") "a plan with blockers cannot run"
    $old = [pscustomobject]@{ PlanId = "abc"; Plan = $readyPlan; Manifest = $refs.Manifest; CreatedAt = (Get-Date).AddHours(-2) }
    Assert ((Test-DeployRunRequest -Body ([pscustomobject]@{ planId = "abc" }) -Stored $old) -match "more than an hour") "an old plan is refused"

    Assert ((ConvertFrom-DeployToolLine "[info]   15:44:53 - ######") -eq "") "banner lines are dropped"
    Assert ((ConvertFrom-DeployToolLine "Authorization: Bearer eyJabcdefghijkl.mnopqrstuvwx.yz123") -notmatch "eyJ") "tokens are masked"
    Assert ((ConvertFrom-DeployToolLine ([string][char]27 + "[32mPublished" + [char]27 + "[0m")) -eq "Published") "colour codes removed"

    # --- Prepare with a fake Power BI service --------------------------------------------------
    $script:pbiCalls = New-Object System.Collections.Generic.List[string]
    function Invoke-PowerBiRequest {
        param([string]$Method, [string]$Uri, [string]$Body)
        $script:pbiCalls.Add($Uri)
        if ($Method -ne "GET") { throw "Prepare must only read, but sent $Method $Uri" }
        $path = $Uri.Substring("https://api.powerbi.com/v1.0/myorg".Length)
        switch -Regex ($path) {
            "^/groups/$T/reports$" { return [pscustomobject]@{ value = @() } }
            "^/groups/$T/datasets$" { return [pscustomobject]@{ value = @([pscustomobject]@{ id = "00000000-0000-0000-0000-000000000b01"; name = "Sales"; isRefreshable = $true }) } }
            "^/groups/$T/dataflows$" { return [pscustomobject]@{ value = @([pscustomobject]@{ objectId = $T1; name = "Alpha" }, [pscustomobject]@{ objectId = $T2a; name = "Beta" }) } }
            "^/groups/$T$" { return [pscustomobject]@{ name = "BI DEV" } }
            "^/groups/$W1/dataflows$" { return [pscustomobject]@{ value = @([pscustomobject]@{ objectId = $D1; name = "Alpha" }, [pscustomobject]@{ objectId = $D2; name = "Beta" }) } }
            "^/groups/$W1$" { return [pscustomobject]@{ name = "BI PROD" } }
            "^/groups/$W2" { throw "Power BI rejected authorization even after silent renewal." }
        }
        throw "Fake service: unexpected $path"
    }
    $script:RefreshQuiet = $true
    $cache = @{}
    $prepareRequest = Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T; workspaceActions = @([pscustomobject]@{ id = $W2; action = "keep" }) })
    Initialize-RefreshCatalog -Token "fake-token"
    $prepared = Invoke-DeployPrepare -Request $prepareRequest -Cache $cache -Refresh
    Assert ($prepared.StatusCode -eq 200 -and @($prepared.Body.plan.blockers).Count -eq 0) "Prepare builds a ready plan: $(@($prepared.Body.plan.blockers) -join ' | ') $($prepared.Body.error)"
    Assert ($prepared.Body.plan.target.name -eq "BI DEV" -and $prepared.Stored.PlanId -eq $prepared.Body.planId) "target name and stored plan"
    Assert ((@($prepared.Body.plan.workspaces | Where-Object id -eq $W2)[0]).name -eq "" -and (@($prepared.Body.plan.warnings) -join " ") -notmatch "Shared") "a kept unreadable workspace is not an error"
    $callsAfterFirst = $script:pbiCalls.Count
    Initialize-RefreshCatalog -Token "fake-token"
    Invoke-DeployPrepare -Request $prepareRequest -Cache $cache | Out-Null
    Assert ($script:pbiCalls.Count -eq $callsAfterFirst + 1) "a second Prepare uses cached lookups (only the target name is read again)"
    Initialize-RefreshCatalog -Token "fake-token"
    Invoke-DeployPrepare -Request $prepareRequest -Cache $cache -Refresh | Out-Null
    Assert ($script:pbiCalls.Count -gt $callsAfterFirst + 3) "Refresh reads Power BI again"
    $badFolder = Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = (Join-Path $root "missing"); workspaceId = $T })
    Assert ((Invoke-DeployPrepare -Request $badFolder -Cache $cache).StatusCode -eq 400) "a bad folder is a 400"
    $idAsName = Get-DeployPrepareRequest ([pscustomobject]@{ pbipPath = $root; workspaceId = $T; workspaceName = $T; workspaceActions = @([pscustomobject]@{ id = $W2; action = "keep" }) })
    Initialize-RefreshCatalog -Token "fake-token"
    Assert ((Invoke-DeployPrepare -Request $idAsName -Cache $cache).Body.plan.target.name -eq "BI DEV") "an ID typed as the name is replaced by the real name"

    # --- worker and bridge with a fake fabric-cicd -------------------------------------------------
    $python = [Environment]::GetEnvironmentVariable("POWERBI_DEPLOY_TEST_PYTHON")
    if (-not $python) {
        $python = @(Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch '\\WindowsApps\\' } | Select-Object -First 1 -ExpandProperty Source)
        $python = if ($python.Count -gt 0) { $python[0] } else { "" }
    }
    if (-not $python) {
        Write-Host "SKIPPED: worker and bridge tests (no Python on PATH)" -ForegroundColor Yellow
    } else {
        $fake = Join-Path $root "..\$(Split-Path $root -Leaf)-fakepy"
        $fake = [System.IO.Path]::GetFullPath($fake)
        $record = Join-Path $fake "record.json"
        function Write-Py([string]$Relative, [string]$Text) {
            $path = Join-Path $fake $Relative
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($path)) | Out-Null
            [System.IO.File]::WriteAllText($path, $Text, $utf8)
        }
        Write-Py "azure\__init__.py" ""
        Write-Py "azure\core\__init__.py" ""
        Write-Py "azure\core\credentials.py" "from collections import namedtuple`nAccessToken = namedtuple('AccessToken', ['token', 'expires_on'])`n"
        Write-Py "azure\core\exceptions.py" "class ClientAuthenticationError(Exception):`n    def __init__(self, message=None, **kwargs):`n        super().__init__(message)`n"
        Write-Py "fabric_cicd\constants.py" "VERSION = '1.4.0'`n"
        Write-Py "fabric_cicd\__init__.py" @"
import json, os, sys
from pathlib import Path
FLAGS = set()
RECORD = os.environ['FAKE_FABRIC_RECORD']
def _save(**data):
    old = json.loads(Path(RECORD).read_text()) if Path(RECORD).exists() else {}
    old.update(data)
    Path(RECORD).write_text(json.dumps(old))
def disable_file_logging():
    _save(file_logging_disabled=True)
def append_feature_flag(flag):
    FLAGS.add(flag)
class _Item:
    def __init__(self, guid=''):
        self.guid = guid
class FabricWorkspace:
    def __init__(self, **kwargs):
        cred = kwargs['token_credential']
        token = cred.get_token('https://api.fabric.microsoft.com/.default')
        repo = Path(kwargs['repository_directory'])
        text = (repo / 'Sales.SemanticModel' / 'definition' / 'expressions.tmdl').read_text(encoding='utf-8')
        _save(token_ok=token.token == 'secret-token-123', expires=token.expires_on, workspace_id=kwargs['workspace_id'],
              types=kwargs['item_type_in_scope'], skip_parameterization=kwargs.get('skip_parameterization'),
              trace=os.environ.get('FABRIC_CICD_HTTP_TRACE_ENABLED'),
              staged_has_old=('$W1' in text), staged_has_target=('$T' in text), pbi_copied=(repo / 'Sales.SemanticModel' / '.pbi').exists())
        self.repository_items = {}
    def _refresh_deployed_items(self):
        _save(read_deployed=True)
    def _refresh_repository_items(self):
        self.repository_items = {'SemanticModel': {'Sales': _Item('model-guid')}, 'Report': {'Sales': _Item('')}}
def publish_all_items(workspace):
    _save(published=True, flags=sorted(FLAGS))
    if os.environ.get('FAKE_FABRIC_FAIL'):
        raise RuntimeError('Item definition rejected by the service')
    print('[info] Publishing SemanticModel Sales', flush=True)
    print('[info] Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc', flush=True)
    workspace.repository_items = {'SemanticModel': {'Sales': _Item('model-guid')}, 'Report': {'Sales': _Item('report-guid')}}
def unpublish_all_orphan_items(*args, **kwargs):
    _save(unpublished=True)
"@
        $env:PYTHONPATH = $fake
        $env:FAKE_FABRIC_RECORD = $record
        $env:POWERBI_DEPLOY_PYTHON = $python
        $info = Get-DeployPythonInfo
        Assert ($info.available -and $info.fabricCicdVersion -eq "1.4.0" -and $info.source -eq "POWERBI_DEPLOY_PYTHON") "Python with fabric-cicd is found: $($info.error)"
        $env:POWERBI_DEPLOY_PYTHON = Join-Path $fake "missing\python.exe"
        $missing = Get-DeployPythonInfo
        Assert ($missing.source -ne "POWERBI_DEPLOY_PYTHON") "a POWERBI_DEPLOY_PYTHON that does not exist is not used"
        $env:POWERBI_DEPLOY_PYTHON = $python

        $statusFile = Join-Path $fake "deploy-status.json"
        $lockFile = Join-Path $fake "deploy.lock"
        $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "PowerBIControlPanel-deploy"
        # Fabric getDefinition for the snapshot: an in-memory fake that serves the target
        # model's definition, or refuses when FAKE_SNAPSHOT_FAIL is set.
        $snapshotRoot = Join-Path $fake "snapshots"
        $script:snapshotRequests = New-Object System.Collections.ArrayList
        $script:PbipSend = {
            param([string]$Method, [string]$Uri, [string]$Token)
            [void]$script:snapshotRequests.Add("$Method $Uri")
            if ($env:FAKE_SNAPSHOT_FAIL) { return @{ Status = 403; Text = ""; Headers = @{}; Error = "InsufficientPrivileges" } }
            if ($Token -ne "secret-token-123") { return @{ Status = 401; Text = ""; Headers = @{}; Error = "bad token" } }
            $part = { param($path, $text) @{ path = $path; payload = [Convert]::ToBase64String($utf8.GetBytes($text)); payloadType = "InlineBase64" } }
            $body = @{ definition = @{ parts = @(
                (& $part ".platform" '{"metadata":{"type":"SemanticModel","displayName":"Sales"},"config":{"version":"2.0","logicalId":"00000000-0000-0000-0000-00000000f001"}}'),
                (& $part "definition.pbism" '{"version":"4.0"}'),
                (& $part "definition/model.tmdl" "model Model")
            ) } }
            return @{ Status = 200; Text = (ConvertTo-Json -InputObject $body -Depth 6 -Compress); Headers = @{}; Error = "" }
        }
        function Invoke-TestRun([bool]$CheckOnly, [string]$OperationId, $Manifest = $refs.Manifest, [long]$ExpiresOn = 1900000000, $Snapshot = $true) {
            if (Test-Path -LiteralPath $record) { Remove-Item -LiteralPath $record }
            $script:snapshotRequests.Clear()
            $payloadPath = Join-Path $fake "$OperationId.payload.json"
            $payload = @{
                PlanId = "p"; Root = $root; Target = @{ id = $T; name = "BI DEV" }; ItemTypes = @("SemanticModel", "Report")
                Items = @($readyPlan.items | ForEach-Object { @{ type = $_.type; name = $_.name; folder = $_.folder; selected = $_.selected; action = $_.action; existingId = $_.existingId } })
                Manifest = @($Manifest | ForEach-Object { @{ path = $_.path; hash = $_.hash } })
                Replacements = @($readyPlan.replacements | ForEach-Object { @{ kind = $_.kind; label = $_.label; from = $_.from; to = $_.to } })
                PythonPath = $python; CheckOnly = $CheckOnly; Snapshot = $Snapshot; SnapshotRoot = $snapshotRoot
            }
            Write-RebindJsonAtomic -Path $payloadPath -Json (ConvertTo-Json -InputObject $payload -Depth 8 -Compress)
            $code = Invoke-DeployWorker -OperationId $OperationId -PayloadPath $payloadPath -StatusFile $statusFile -LockFile $lockFile -Token "secret-token-123" -TokenExpiresOn $ExpiresOn
            $state = (Read-RebindStatus -Path $statusFile).State
            return [pscustomobject]@{ Code = $code; State = $state; PayloadLeft = (Test-Path -LiteralPath $payloadPath); Record = $(if (Test-Path -LiteralPath $record) { Get-Content -LiteralPath $record -Raw | ConvertFrom-Json } else { $null }) }
        }

        $check = Invoke-TestRun $true "check1"
        Assert ($check.Code -eq 0 -and $check.State.phase -eq "done" -and $check.State.kind -eq "check") "Check finishes: $($check.State.error)"
        Assert ($check.Record.read_deployed -eq $true -and -not $check.Record.published -and -not $check.Record.unpublished) "Check only reads"
        Assert ((@($check.State.published) | Where-Object type -eq "Report")[0].action -eq "create") "Check reports create or update"
        Assert ($check.Record.token_ok -eq $true -and $check.Record.expires -eq 1900000000) "the token reaches fabric-cicd through the credential"
        Assert ($check.Record.staged_has_old -eq $false -and $check.Record.staged_has_target -eq $true -and $check.Record.pbi_copied -eq $false) "fabric-cicd sees the replaced copy without .pbi"
        Assert ($check.Record.skip_parameterization -eq $true -and $check.Record.file_logging_disabled -eq $true) "no parameter.yml and no log file"
        Assert (-not $check.PayloadLeft -and -not (Test-Path -LiteralPath (Join-Path $tempRoot "check1"))) "payload and temporary copy are deleted"
        Assert ($null -eq $check.State.snapshot -and $script:snapshotRequests.Count -eq 0) "a Check saves no copy"

        $deploy = Invoke-TestRun $false "deploy1"
        Assert ($deploy.State.phase -eq "done" -and $deploy.State.kind -eq "deploy") "Deploy finishes: $($deploy.State.error)"
        Assert ((@($deploy.Record.flags) -contains "disable_workspace_folder_publish") -and -not $deploy.Record.unpublished) "folders stay put and nothing is removed"
        Assert ((@($deploy.State.published) | Where-Object type -eq "Report")[0].id -eq "report-guid") "published IDs are reported"
        $statusText = [System.IO.File]::ReadAllText($statusFile)
        Assert ($statusText -notmatch "secret-token-123" -and $statusText -notmatch "eyJhbGci") "no token in the status or log"
        Assert (Test-SameHashes $sourceBefore (Get-FolderHashes $root)) "the project folder is still unchanged"
        $copy = $deploy.State.snapshot
        Assert ($copy -and -not $copy.skipped -and $copy.path -like "$snapshotRoot\*-deploy1") "Deploy saves a copy before publishing: $($deploy.State.error)"
        Assert (@($copy.items).Count -eq 1 -and @($copy.items)[0].type -eq "SemanticModel") "only the item that is updated is copied (the report is new)"
        Assert ($script:snapshotRequests[0] -like "POST */workspaces/$T/semanticModels/00000000-0000-0000-0000-000000000b01/getDefinition?format=TMDL") "the copy is read from the target item"
        $savedManifest = Get-Content -LiteralPath (Join-Path $copy.path "snapshot.json") -Raw | ConvertFrom-Json
        Assert ($savedManifest.target.id -eq $T -and $savedManifest.items[0].id -eq "00000000-0000-0000-0000-000000000b01" -and $savedManifest.items[0].files.Count -eq 3) "snapshot.json records the item and its file hashes"
        Assert ((Get-Content -LiteralPath (Join-Path $copy.path "snapshot.json") -Raw) -notmatch "secret-token-123") "snapshot.json holds no token"
        Assert ([System.IO.File]::Exists((Join-Path $copy.path "Sales.SemanticModel\definition\model.tmdl"))) "the copy is a PBIP item folder"
        Assert (($deploy.State.logs | ForEach-Object { $_.text }) -contains "Copy saved to $($copy.path)") "the log names the copy folder"

        $env:FAKE_SNAPSHOT_FAIL = "1"
        $noCopy = Invoke-TestRun $false "deploy5"
        Assert ($noCopy.State.phase -eq "failed" -and $noCopy.State.error -match "^Nothing was published, because a copy" -and $noCopy.State.error -match "Contributor") "a failed copy stops the deployment and says why"
        Assert ($null -eq $noCopy.Record) "fabric-cicd is never started when the copy fails"
        Assert (@(Get-ChildItem -LiteralPath $snapshotRoot -Directory | Where-Object Name -like "*-deploy5").Count -eq 0) "a failed copy leaves no folder"
        $without = Invoke-TestRun $false "deploy6" -Snapshot $false
        Remove-Item Env:\FAKE_SNAPSHOT_FAIL
        Assert ($without.State.phase -eq "done" -and $without.Record.published -and $without.State.snapshot.skipped -and $without.State.snapshot.reason -eq "turned off") "with the copy turned off the run publishes"
        Assert ($script:snapshotRequests.Count -eq 0) "with the copy turned off nothing is downloaded"
        Assert (@(@($without.State.logs | ForEach-Object { $_.text }) -match "no copy of the published items is saved").Count -eq 1) "the log says no copy was saved"

        $env:FAKE_FABRIC_FAIL = "1"
        $failed = Invoke-TestRun $false "deploy2"
        Remove-Item Env:\FAKE_FABRIC_FAIL
        Assert ($failed.State.phase -eq "failed" -and $failed.State.error -match "Item definition rejected" -and $failed.State.error -match "stay published") "a failure is reported with its reason"
        Assert (-not (Test-Path -LiteralPath (Join-Path $tempRoot "deploy2"))) "the copy is deleted after a failure"

        $edited = @($refs.Manifest | ForEach-Object { [pscustomobject]@{ path = $_.path; hash = $(if ($_.path -like "*report.json") { "0" } else { $_.hash }) } })
        $refused = Invoke-TestRun $false "deploy3" $edited
        Assert ($refused.State.phase -eq "failed" -and $refused.State.error -match "changed after Prepare" -and $null -eq $refused.Record) "an edited folder stops before Python starts"

        $held = Enter-RebindLock -Path $lockFile -OperationId "other" -Kind "deploy"
        try {
            $payloadPath = Join-Path $fake "busy.payload.json"
            [System.IO.File]::WriteAllText($payloadPath, "{}", $utf8)
            $busy = Invoke-DeployWorker -OperationId "busy" -PayloadPath $payloadPath -StatusFile $statusFile -LockFile $lockFile -Token "t"
            Assert ($busy -eq 3 -and -not (Test-Path -LiteralPath $payloadPath) -and (Read-RebindStatus -Path $statusFile).State.operationId -eq "deploy3") "a second deployment waits for the lock and changes nothing"
        } finally { $held.Dispose() }

        $env:FABRIC_CICD_HTTP_TRACE_ENABLED = "1"
        $traced = Invoke-TestRun $true "check2"
        Remove-Item Env:\FABRIC_CICD_HTTP_TRACE_ENABLED
        Assert ($traced.State.phase -eq "done" -and $null -eq $traced.Record.trace) "the HTTP trace variable is removed for Python"

        $expired = Invoke-TestRun $false "deploy4" -ExpiresOn 1000000000
        Assert ($expired.State.phase -eq "failed" -and $expired.State.error -match "has expired" -and -not $expired.Record.published) "an expired token stops the run instead of looping"

        $script:PbipSend = $null
        Remove-Item Env:\PYTHONPATH, Env:\FAKE_FABRIC_RECORD, Env:\POWERBI_DEPLOY_PYTHON -ErrorAction SilentlyContinue
        [System.IO.Directory]::Delete($fake, $true)
    }

    # Snapshot retention: the newest 5 copies of each item are kept, per workspace.
    $keepRoot = "$root-snapshots"
    $writeCopy = {
        param([string]$Name, [string]$Workspace, [string[]]$Ids, [string]$SavedAt)
        $dir = Join-Path $keepRoot $Name
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
        $manifest = [ordered]@{ savedAt = $SavedAt; target = @{ id = $Workspace }; items = @($Ids | ForEach-Object { @{ id = $_ } }) }
        [System.IO.File]::WriteAllText((Join-Path $dir "snapshot.json"), (ConvertTo-Json -InputObject $manifest -Depth 5), $utf8)
    }
    $A = "00000000-0000-0000-0000-0000000000aa"; $B = "00000000-0000-0000-0000-0000000000bb"
    # A rarely deployed item (B) shares only the oldest folder with A.
    & $writeCopy "01" $T @($A, $B) "2026-12-01T00:00:01Z"
    foreach ($n in 2..7) { & $writeCopy ("0$n") $T @($A) ("2026-12-0$($n)T00:00:00Z") }
    & $writeCopy "other-ws" $W1 @($A) "2026-11-01T00:00:00Z"
    [System.IO.Directory]::CreateDirectory((Join-Path $keepRoot "no-manifest")) | Out-Null
    $removed = @(Remove-DeploySnapshots -Root $keepRoot -WorkspaceId $T -Keep 5)
    Assert ($removed.Count -eq 1 -and $removed[0] -like "*\02") "only a folder whose every item has 5 newer copies is removed"
    Assert ([System.IO.Directory]::Exists((Join-Path $keepRoot "01"))) "the only copy of a rarely deployed item is kept"
    Assert ([System.IO.Directory]::Exists((Join-Path $keepRoot "other-ws")) -and [System.IO.Directory]::Exists((Join-Path $keepRoot "no-manifest"))) "other workspaces and unknown folders are left alone"
    & $writeCopy "08" $T @($A, $B) "2026-12-08T00:00:00Z"
    foreach ($n in 9..13) { & $writeCopy ("$n") $T @($B) ("2026-12-$($n)T00:00:00Z") }
    $removed = @(Remove-DeploySnapshots -Root $keepRoot -WorkspaceId $T -Keep 5)
    Assert (($removed | ForEach-Object { Split-Path $_ -Leaf }) -contains "01") "once both items have 5 newer copies the oldest folder goes"
    [System.IO.Directory]::Delete($keepRoot, $true)

    Write-Host "Deploy tests OK ($script:checks checks)" -ForegroundColor Green
} finally {
    foreach ($folder in @($root, "$root-stage", "$root-fakepy")) {
        if ([System.IO.Directory]::Exists($folder)) { [System.IO.Directory]::Delete($folder, $true) }
    }
    if ([System.IO.File]::Exists("$root-profiles.json")) { [System.IO.File]::Delete("$root-profiles.json") }
}
