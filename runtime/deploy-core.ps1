# Deploy building blocks: read a local PBIP folder, find the workspace and dataflow IDs its
# queries use, match them by name to the target workspace, build a reviewed plan, copy the
# items to a temporary folder with the IDs replaced, and run fabric-cicd on that copy.
#
# The source PBIP folder is only ever read. Replacements happen in the temporary copy that
# fabric-cicd publishes; the copy is deleted after the run.
#
# Why IDs are handled per workspace. A query reads a dataflow through two navigation steps,
# {[workspaceId="W"]} and then {[dataflowId="D"]}. When W is replaced, every dataflow read
# from W must be replaced too, or the query would ask the new workspace for a dataflow that
# lives elsewhere. So a source workspace is either moved to the target as a whole (each of
# its dataflows gets a target dataflow) or kept as a whole.
#
# server.ps1 dot-sources this file for Prepare, profiles and starting the worker;
# runtime\Invoke-DeployRun.ps1 dot-sources it to run one deployment in its own process;
# _deploy-tests.ps1 exercises it offline. Nothing here signs in by itself: Power BI lookups
# go through refresh-catalog.ps1 with the caller's token.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.

. (Join-Path $PSScriptRoot "rebind-core.ps1")
. (Join-Path $PSScriptRoot "pbip-download.ps1")

$script:DeployItemTypes = @("SemanticModel", "Report")
$script:DeployFabricScope = "https://api.fabric.microsoft.com/.default"
$script:DeployGuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$script:DeployFabricCicdVersion = "1.4.0"
$script:DeployProfileLimits = @{ MaxProfiles = 200; MaxName = 200; MaxPath = 4096; MaxChoices = 500 }
$script:DeployRunTimeoutMinutes = 45
$script:DeployResultPrefix = "FABRIC_DEPLOY_RESULT "
$script:DeploySnapshotKeep = 5

# ============================================================
# Small helpers
# ============================================================
function Test-DeployGuid {
    param([AllowNull()][object]$Value)

    $parsed = [Guid]::Empty
    return [Guid]::TryParse(([string]$Value).Trim(), [ref]$parsed)
}

function ConvertTo-DeployGuidKey {
    param([AllowNull()][object]$Value)
    return ([string]$Value).Trim().ToLowerInvariant()
}

function Get-DeployTextHash {
    param([AllowEmptyString()][string]$Text)
    return Get-RebindHash ((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text))
}

function Read-DeployJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $file = Read-RebindTextFile -Path $Path
    return ConvertFrom-Json -InputObject $file.Text -ErrorAction Stop
}

function Get-DeployPropertyValue {
    # A property of a parsed JSON object, or $null when it is missing.
    param([AllowNull()][object]$Object, [Parameter(Mandatory = $true)][string]$Name)

    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

# ============================================================
# The PBIP folder
# ============================================================
function Get-DeployProject {
    # Semantic model and report folders directly under the PBIP folder, read from their
    # .platform files (the names fabric-cicd uses), and how each report finds its model.
    param([AllowNull()][string]$Root)

    $fail = { param([string]$Message) [pscustomobject]@{ Ok = $false; Error = $Message; Root = $Root; Items = @(); Ignored = @(); Warnings = @() } }
    $text = ([string]$Root).Trim()
    if (-not $text) { return & $fail "Choose the PBIP project folder." }
    if ($text.Length -gt $script:DeployProfileLimits.MaxPath) { return & $fail "The folder path is too long." }
    if (-not [System.IO.Path]::IsPathRooted($text)) { return & $fail "Use the full folder path, for example C:\Projects\Sales." }
    if (-not [System.IO.Directory]::Exists($text)) { return & $fail "The folder does not exist: $(Get-RebindSafeText $text)" }
    $Root = [System.IO.Path]::GetFullPath($text).TrimEnd('\')

    $items = New-Object System.Collections.ArrayList
    $ignored = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    foreach ($directory in @([System.IO.Directory]::GetDirectories($Root) | Sort-Object)) {
        $platformPath = [System.IO.Path]::Combine($directory, ".platform")
        if (-not [System.IO.File]::Exists($platformPath)) { continue }
        $folder = [System.IO.Path]::GetFileName($directory)
        try {
            $platform = Read-DeployJsonFile -Path $platformPath
        } catch {
            return & $fail "$folder\.platform could not be read: $(Get-RebindSafeText $_.Exception.Message 200)"
        }
        $metadata = Get-DeployPropertyValue $platform "metadata"
        $config = Get-DeployPropertyValue $platform "config"
        $type = ([string](Get-DeployPropertyValue $metadata "type")).Trim()
        $name = ([string](Get-DeployPropertyValue $metadata "displayName")).Trim()
        $logicalId = ([string](Get-DeployPropertyValue $config "logicalId")).Trim()
        if (-not $type -or -not $name) { return & $fail "$folder\.platform has no type or displayName." }
        if ($script:DeployItemTypes -notcontains $type) {
            [void]$ignored.Add([pscustomobject][ordered]@{ folder = $folder; type = $type; name = $name })
            continue
        }
        if (-not $logicalId) { return & $fail "$folder\.platform has no logicalId." }
        # Deploy reads queries from TMDL; a model saved as model.bim is detected so the plan
        # can stop it instead of publishing it with its source IDs.
        $bim = $type -eq "SemanticModel" -and [System.IO.File]::Exists([System.IO.Path]::Combine($directory, "model.bim"))
        [void]$items.Add([pscustomobject][ordered]@{
            type = $type; name = $name; folder = $folder; logicalId = $logicalId
            binding = ""; modelFolder = ""; modelName = ""; bim = $bim
        })
    }
    if ($items.Count -eq 0) {
        return & $fail "No semantic model or report folder with a .platform file was found directly in this folder. Choose the folder that holds the .pbip file."
    }
    foreach ($type in $script:DeployItemTypes) {
        $duplicates = @($items | Where-Object { $_.type -eq $type } | Group-Object name | Where-Object { $_.Count -gt 1 })
        if ($duplicates.Count -gt 0) { return & $fail "Two $type folders share the name '$($duplicates[0].Name)'. fabric-cicd matches items by name, so each must be unique." }
    }

    foreach ($report in @($items | Where-Object { $_.type -eq "Report" })) {
        $pbirPath = [System.IO.Path]::Combine($Root, $report.folder, "definition.pbir")
        if (-not [System.IO.File]::Exists($pbirPath)) { $report.binding = "none"; continue }
        try { $pbir = Read-DeployJsonFile -Path $pbirPath } catch {
            return & $fail "$($report.folder)\definition.pbir could not be read: $(Get-RebindSafeText $_.Exception.Message 200)"
        }
        $reference = Get-DeployPropertyValue $pbir "datasetReference"
        $byPath = Get-DeployPropertyValue $reference "byPath"
        if ($null -ne $byPath -and (Get-DeployPropertyValue $byPath "path")) {
            $report.binding = "byPath"
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Root, $report.folder, [string](Get-DeployPropertyValue $byPath "path"))).TrimEnd('\')
            $model = @($items | Where-Object { $_.type -eq "SemanticModel" -and ([System.IO.Path]::Combine($Root, $_.folder)).TrimEnd('\') -ieq $target }) | Select-Object -First 1
            if ($null -eq $model) {
                return & $fail "Report '$($report.name)' points to a semantic model folder that is not in this project ($(Get-RebindSafeText ([string](Get-DeployPropertyValue $byPath 'path')) 200))."
            }
            $report.modelFolder = $model.folder
            $report.modelName = $model.name
        } elseif ($null -ne (Get-DeployPropertyValue $reference "byConnection")) {
            $report.binding = "byConnection"
            [void]$warnings.Add("Report '$($report.name)' is connected to a published semantic model by connection. Deploy keeps that connection as it is; only folder links (byPath) are pointed at the deployed model.")
        } else {
            $report.binding = "none"
        }
    }

    return [pscustomobject]@{ Ok = $true; Error = ""; Root = $Root; Items = @($items); Ignored = @($ignored); Warnings = @($warnings) }
}

function Get-DeployItemFiles {
    # Every file of one item folder except Power BI Desktop's .pbi cache, with paths
    # relative to the project folder. Folders that cannot be listed are reported.
    param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$Folder)

    $itemRoot = [System.IO.Path]::Combine($Root, $Folder)
    $enumErrors = @()
    $found = @(Get-ChildItem -LiteralPath $itemRoot -Recurse -File -Force -ErrorAction SilentlyContinue -ErrorVariable enumErrors)
    $files = @(foreach ($file in $found) {
        $relative = Get-RebindRelativePath -Root $itemRoot -FullName $file.FullName
        if (Test-DeployCachePath $relative) { continue }
        [pscustomobject]@{ FullName = $file.FullName; Relative = (Join-RebindPath $Folder $relative); IsText = (Test-RebindTargetPath $relative) }
    })
    $errors = @(foreach ($enumError in @($enumErrors)) {
        [pscustomobject]@{ file = $Folder; reason = "Could not list: " + (Get-RebindSafeText $enumError.Exception.Message 200) }
    })
    return [pscustomobject]@{ Files = @($files | Sort-Object Relative); Errors = @($errors) }
}

function Get-DeployReferences {
    # Hashes every file of the project's items (not .pbi caches), and reads the .tmdl and
    # .json files for the workspace and dataflow IDs used by dataflow queries. A dataflowId
    # is paired with the last workspaceId before it in the same file, which is how Power BI
    # Desktop writes the navigation steps. A workspaceId followed by another item ID (for
    # example lakehouseId or warehouseId) or by nothing is counted as an "other" reference:
    # Deploy cannot remap those items, so such a workspace may only be kept.
    param([Parameter(Mandatory = $true)][object]$Project)

    $manifest = New-Object System.Collections.ArrayList
    $unreadable = New-Object System.Collections.ArrayList
    $workspaces = [ordered]@{}
    $dataflows = [ordered]@{}
    $pattern = '(?i)\b([A-Za-z]+Id)\s*=\s*"(' + $script:DeployGuidPattern + ')"'

    foreach ($item in @($Project.Items)) {
        $listing = Get-DeployItemFiles -Root $Project.Root -Folder $item.folder
        foreach ($problem in @($listing.Errors)) { [void]$unreadable.Add($problem) }
        foreach ($file in @($listing.Files)) {
            $relative = $file.Relative
            if (-not $file.IsText) {
                try {
                    [void]$manifest.Add([pscustomobject][ordered]@{ path = $relative; hash = (Get-RebindHash ([System.IO.File]::ReadAllBytes($file.FullName))) })
                } catch {
                    [void]$unreadable.Add([pscustomobject]@{ file = $relative; reason = (Get-RebindSafeText $_.Exception.Message 200) })
                }
                continue
            }
            try {
                $content = Read-RebindTextFile -Path $file.FullName
            } catch {
                [void]$unreadable.Add([pscustomobject]@{ file = $relative; reason = (Get-RebindSafeText $_.Exception.Message 200) })
                continue
            }
            [void]$manifest.Add([pscustomobject][ordered]@{ path = $relative; hash = $content.Hash })

            $lastWorkspace = ""
            $found = @([regex]::Matches($content.Text, $pattern))
            for ($index = 0; $index -lt $found.Count; $index++) {
                $match = $found[$index]
                $kind = $match.Groups[1].Value.ToLowerInvariant()
                $id = ConvertTo-DeployGuidKey $match.Groups[2].Value
                if ($kind -eq "workspaceid") {
                    $lastWorkspace = $id
                    if (-not $workspaces.Contains($id)) {
                        $workspaces[$id] = [pscustomobject][ordered]@{ id = $id; references = 0; files = New-Object System.Collections.ArrayList; otherReferences = 0; otherKinds = New-Object System.Collections.ArrayList }
                    }
                    $entry = $workspaces[$id]
                    $next = if ($index + 1 -lt $found.Count) { $found[$index + 1].Groups[1].Value } else { "" }
                    if ($next -ine "dataflowId") {
                        $entry.otherReferences++
                        $label = if ($next) { $next } else { "no item ID" }
                        if (-not $entry.otherKinds.Contains($label)) { [void]$entry.otherKinds.Add($label) }
                    }
                } elseif ($kind -eq "dataflowid") {
                    if (-not $dataflows.Contains($id)) {
                        $dataflows[$id] = [pscustomobject][ordered]@{ id = $id; workspaceId = $lastWorkspace; references = 0; files = New-Object System.Collections.ArrayList; conflict = $false }
                    }
                    $entry = $dataflows[$id]
                    if ($lastWorkspace -and $entry.workspaceId -and $entry.workspaceId -ne $lastWorkspace) { $entry.conflict = $true }
                    if (-not $entry.workspaceId) { $entry.workspaceId = $lastWorkspace }
                } else {
                    continue
                }
                $entry.references++
                if (-not $entry.files.Contains($relative)) { [void]$entry.files.Add($relative) }
            }
        }
    }

    return [pscustomobject]@{
        Manifest = @($manifest | Sort-Object path)
        Unreadable = @($unreadable)
        Workspaces = @($workspaces.Values | ForEach-Object { [pscustomobject][ordered]@{ id = $_.id; references = $_.references; files = @($_.files); otherReferences = $_.otherReferences; otherKinds = @($_.otherKinds) } })
        Dataflows = @($dataflows.Values | ForEach-Object { [pscustomobject][ordered]@{ id = $_.id; workspaceId = $_.workspaceId; references = $_.references; files = @($_.files); conflict = $_.conflict } })
    }
}

# ============================================================
# The plan
# ============================================================
function ConvertTo-DeployChoiceMap {
    # [{id, action}] or [{fromId, toId}] from a request or profile -> hashtable keyed by
    # lower-case GUID. Invalid entries are dropped here; requests are validated earlier.
    param([AllowNull()][object[]]$Entries, [Parameter(Mandatory = $true)][string]$KeyName, [Parameter(Mandatory = $true)][string]$ValueName)

    $map = @{}
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $key = Get-DeployPropertyValue $entry $KeyName
        $value = Get-DeployPropertyValue $entry $ValueName
        if ($entry -is [System.Collections.IDictionary]) { $key = $entry[$KeyName]; $value = $entry[$ValueName] }
        if (-not (Test-DeployGuid $key)) { continue }
        $map[(ConvertTo-DeployGuidKey $key)] = ([string]$value).Trim()
    }
    return $map
}

function New-DeployPlan {
    # The reviewed plan for one PBIP folder and one target workspace. Read-only: every
    # input is already loaded. Blockers stop Deploy; warnings are shown with the plan.
    #   SourceLookups: hashtable workspace GUID (lower) -> @{ Ok; Name; Dataflows=@(@{id;name}); Error }
    #   TargetCatalog: @{ dataflows; semanticModels; reports } from the Power BI catalog
    #   WorkspaceActions: hashtable GUID -> "replace" | "keep"
    #   DataflowChoices: hashtable source dataflow GUID -> target dataflow GUID
    param(
        [Parameter(Mandatory = $true)][object]$Project,
        [Parameter(Mandatory = $true)][object]$References,
        [Parameter(Mandatory = $true)][string]$TargetWorkspaceId,
        [string]$TargetWorkspaceName = "",
        [Parameter(Mandatory = $true)][string[]]$ItemTypes,
        [hashtable]$SourceLookups = @{},
        [Parameter(Mandatory = $true)][object]$TargetCatalog,
        [hashtable]$WorkspaceActions = @{},
        [hashtable]$DataflowChoices = @{}
    )

    $target = ConvertTo-DeployGuidKey $TargetWorkspaceId
    $blockers = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    foreach ($warning in @($Project.Warnings)) { [void]$warnings.Add($warning) }
    foreach ($warning in @($TargetCatalog.warnings | Where-Object { $_ })) { [void]$warnings.Add("Target workspace: $warning") }

    $targetDataflows = @(@($TargetCatalog.dataflows) | Where-Object { $_ -and (Test-DeployGuid $_.id) } | ForEach-Object {
        [pscustomobject][ordered]@{ id = (ConvertTo-DeployGuidKey $_.id); name = ([string]$_.name).Trim() }
    } | Sort-Object name)
    $targetDataflowById = @{}
    foreach ($dataflow in $targetDataflows) { $targetDataflowById[$dataflow.id] = $dataflow }

    # Items
    $items = New-Object System.Collections.ArrayList
    foreach ($item in @($Project.Items)) {
        $selected = $ItemTypes -contains $item.type
        $collection = if ($item.type -eq "SemanticModel") { @($TargetCatalog.semanticModels) } else { @($TargetCatalog.reports) }
        # fabric-cicd matches a deployed item by its exact display name.
        $existing = @($collection | Where-Object { $_ -and [string]::Equals(([string]$_.name), $item.name, [System.StringComparison]::Ordinal) })
        $action = if ($existing.Count -eq 0) { "create" } elseif ($existing.Count -eq 1) { "update" } else { "ambiguous" }
        $note = ""
        if ($selected -and $action -eq "ambiguous") {
            [void]$blockers.Add("The target workspace has $($existing.Count) items of type $($item.type) named '$($item.name)'. fabric-cicd cannot tell which one to update; rename or remove the extra ones first.")
        }
        if ($selected -and $item.type -eq "Report" -and $item.binding -eq "byPath" -and $ItemTypes -notcontains "SemanticModel") {
            $models = @(@($TargetCatalog.semanticModels) | Where-Object { $_ -and [string]::Equals(([string]$_.name), $item.modelName, [System.StringComparison]::Ordinal) })
            if ($models.Count -eq 0) {
                [void]$blockers.Add("Report '$($item.name)' needs semantic model '$($item.modelName)', which is not in the target workspace. Deploy the semantic model too.")
            } elseif ($models.Count -gt 1) {
                [void]$blockers.Add("Report '$($item.name)' needs semantic model '$($item.modelName)', and the target workspace has $($models.Count) models with that name.")
            } else {
                $note = "Connects to the existing semantic model '$($item.modelName)' in the target."
            }
        } elseif ($item.type -eq "Report" -and $item.binding -eq "byPath") {
            $note = "Connects to the deployed semantic model '$($item.modelName)'."
        } elseif ($item.type -eq "Report" -and $item.binding -eq "byConnection") {
            $note = "Keeps its current connection."
        }
        [void]$items.Add([pscustomobject][ordered]@{
            type = $item.type; name = $item.name; folder = $item.folder; selected = $selected
            action = $action; existingId = $(if ($existing.Count -eq 1) { [string]$existing[0].id } else { "" }); note = $note
        })
        if ($selected -and $item.bim -eq $true) {
            [void]$blockers.Add("Semantic model '$($item.name)' is saved as model.bim. Deploy reads the queries from TMDL only: in Power BI Desktop turn on 'Store semantic model using TMDL format' (Options > Preview features), save the project again and Prepare again.")
        }
    }
    if (@($items | Where-Object { $_.selected }).Count -eq 0) { [void]$blockers.Add("Choose at least one item type to deploy that exists in this folder.") }

    # Workspaces
    $workspaceRows = New-Object System.Collections.ArrayList
    $workspaceAction = @{}
    foreach ($workspace in @($References.Workspaces)) {
        $id = $workspace.id
        $lookup = $SourceLookups[$id]
        $name = if ($id -eq $target) { $TargetWorkspaceName } elseif ($lookup -and $lookup.Name) { [string]$lookup.Name } else { "" }
        $action = if ($id -eq $target) { "same" } elseif ($WorkspaceActions[$id] -eq "keep") { "keep" } else { "replace" }
        $workspaceAction[$id] = $action
        $count = @($References.Dataflows | Where-Object { $_.workspaceId -eq $id }).Count
        $other = [int]$workspace.otherReferences
        $otherKinds = @($workspace.otherKinds)
        [void]$workspaceRows.Add([pscustomobject][ordered]@{ id = $id; name = $name; action = $action; references = $workspace.references; dataflowCount = $count; otherReferences = $other; otherKinds = $otherKinds })
        if ($action -eq "replace" -and $other -gt 0) {
            $label = if ($name) { "'$name'" } else { $id }
            [void]$blockers.Add("Workspace $label is also read by $other query step(s) that are not dataflows ($($otherKinds -join ', ')). Deploy can only point dataflows at the target, so this workspace can only be kept. Choose Keep, or change those sources with Rebind.")
        }
        if ($action -eq "replace" -and $lookup -and -not $lookup.Ok) {
            [void]$warnings.Add("Dataflow names in workspace $(if ($name) { "'$name'" } else { $id }) could not be read ($(Get-RebindSafeText $lookup.Error 200)). Choose the target dataflows by hand.")
        }
    }

    # Dataflows
    $dataflowRows = New-Object System.Collections.ArrayList
    $usedTargets = @{}
    foreach ($dataflow in @($References.Dataflows)) {
        $id = $dataflow.id
        $workspaceId = $dataflow.workspaceId
        $lookup = if ($workspaceId) { $SourceLookups[$workspaceId] } else { $null }
        $sourceName = ""
        if ($lookup -and $lookup.Ok) {
            $found = @(@($lookup.Dataflows) | Where-Object { (ConvertTo-DeployGuidKey $_.id) -eq $id }) | Select-Object -First 1
            if ($found) { $sourceName = ([string]$found.name).Trim() }
        }
        $row = [ordered]@{
            id = $id; name = $sourceName; workspaceId = $workspaceId; references = $dataflow.references
            status = ""; targetId = ""; targetName = ""; candidates = @()
        }
        if (-not $workspaceId) {
            $row.status = "no-workspace"
            [void]$blockers.Add("Dataflow $id is read without a workspaceId step in the same file, so its workspace is unknown. Fix the query in Power BI Desktop or use Rebind for this project.")
        } elseif ($dataflow.conflict) {
            $row.status = "conflict"
            [void]$blockers.Add("Dataflow $id is read from more than one workspace in this project. Fix the queries in Power BI Desktop first.")
        } elseif ($workspaceAction[$workspaceId] -eq "same") {
            $row.status = "same"
        } elseif ($workspaceAction[$workspaceId] -eq "keep") {
            $row.status = "keep"
        } else {
            $candidates = @()
            if ($sourceName) {
                $candidates = @($targetDataflows | Where-Object { $_.name -ieq $sourceName })
            }
            $row.candidates = @($candidates)
            $choice = ConvertTo-DeployGuidKey $DataflowChoices[$id]
            if ($choice -and $targetDataflowById.ContainsKey($choice)) {
                $row.status = if ($candidates.Count -eq 1 -and $candidates[0].id -eq $choice) { "matched" } else { "chosen" }
                $row.targetId = $choice
                $row.targetName = $targetDataflowById[$choice].name
            } elseif ($candidates.Count -eq 1) {
                $row.status = "matched"
                $row.targetId = $candidates[0].id
                $row.targetName = $candidates[0].name
            } elseif ($candidates.Count -gt 1) {
                $row.status = "choose"
                [void]$blockers.Add("The target workspace has $($candidates.Count) dataflows named '$sourceName'. Choose which one to use.")
            } else {
                $row.status = "not-found"
                $label = if ($sourceName) { "'$sourceName'" } else { $id }
                [void]$blockers.Add("No dataflow in the target workspace matches $label. Choose its target dataflow, or keep its source workspace unchanged.")
            }
            if ($choice -and -not $targetDataflowById.ContainsKey($choice)) {
                [void]$warnings.Add("A saved choice for dataflow $(if ($sourceName) { "'$sourceName'" } else { $id }) points to a dataflow that is not in the target workspace; it was ignored.")
            }
            if ($row.targetId) {
                if ($usedTargets.ContainsKey($row.targetId)) {
                    [void]$warnings.Add("Two source dataflows are pointed at the same target dataflow '$($row.targetName)'. Check that this is intended.")
                }
                $usedTargets[$row.targetId] = $true
            }
        }
        [void]$dataflowRows.Add([pscustomobject]$row)
    }

    # Replacements: one source GUID -> one target GUID, applied in a single pass.
    $replacements = New-Object System.Collections.ArrayList
    foreach ($row in @($workspaceRows | Where-Object { $_.action -eq "replace" })) {
        [void]$replacements.Add([pscustomobject][ordered]@{ kind = "Workspace"; from = $row.id; to = $target; label = $(if ($row.name) { $row.name } else { $row.id }) })
    }
    foreach ($row in @($dataflowRows | Where-Object { $_.targetId })) {
        [void]$replacements.Add([pscustomobject][ordered]@{ kind = "Dataflow"; from = $row.id; to = $row.targetId; label = $(if ($row.name) { $row.name } else { $row.id }) })
    }
    $sources = @{}
    foreach ($replacement in $replacements) { $sources[$replacement.from] = $true }
    foreach ($replacement in $replacements) {
        if ($sources.ContainsKey($replacement.to)) {
            [void]$blockers.Add("ID $($replacement.to) would be both replaced and used as a replacement. Keep one of the workspaces or use Rebind in two steps.")
        }
    }

    if (@($References.Unreadable).Count -gt 0) {
        [void]$blockers.Add("$(@($References.Unreadable).Count) project file(s) could not be read, so the folder cannot be checked completely: $((@($References.Unreadable) | Select-Object -First 3 | ForEach-Object { $_.file }) -join ', ').")
    }

    return [pscustomobject][ordered]@{
        root = $Project.Root
        target = [pscustomobject][ordered]@{ id = $target; name = $TargetWorkspaceName }
        itemTypes = @($ItemTypes)
        items = @($items)
        ignored = @($Project.Ignored)
        workspaces = @($workspaceRows)
        dataflows = @($dataflowRows)
        targetDataflows = @($targetDataflows)
        replacements = @($replacements)
        fileCount = @($References.Manifest).Count
        warnings = @($warnings | Select-Object -Unique)
        blockers = @($blockers | Select-Object -Unique)
    }
}

function Get-DeployPlanSignature {
    # Binds Deploy to exactly what was reviewed: folder, target, item types, every file's
    # hash and every replacement.
    param(
        [Parameter(Mandatory = $true)][object]$Plan,
        [Parameter(Mandatory = $true)][object[]]$Manifest
    )

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("root=" + ([string]$Plan.root).ToLowerInvariant())
    [void]$lines.Add("target=" + [string]$Plan.target.id)
    [void]$lines.Add("types=" + ((@($Plan.itemTypes) | Sort-Object) -join ","))
    foreach ($entry in @($Manifest | Sort-Object path)) { [void]$lines.Add("file=" + ([string]$entry.path).ToLowerInvariant() + "|" + $entry.hash) }
    foreach ($replacement in @($Plan.replacements | Sort-Object from)) { [void]$lines.Add("map=" + $replacement.from + ">" + $replacement.to) }
    return Get-DeployTextHash ($lines -join "`n")
}

# ============================================================
# Requests and profiles
# ============================================================
function Get-DeployChoiceList {
    # Validated [{id, action}] or [{fromId, toId}] entries; Error is set on the first bad one.
    param([AllowNull()][object]$Value, [Parameter(Mandatory = $true)][ValidateSet("Workspace", "Dataflow")][string]$Kind)

    $result = New-Object System.Collections.ArrayList
    if ($null -eq $Value) { return [pscustomobject]@{ Ok = $true; Error = ""; Items = @() } }
    # Windows PowerShell unrolls a one-element array returned from a function, so a single
    # object counts as a list of one. Text and other values are refused.
    $isList = ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) -or $Value -is [System.Management.Automation.PSCustomObject]
    if (-not $isList) {
        return [pscustomobject]@{ Ok = $false; Error = "$Kind choices must be a list."; Items = @() }
    }
    $entries = @($Value)
    if ($entries.Count -gt $script:DeployProfileLimits.MaxChoices) {
        return [pscustomobject]@{ Ok = $false; Error = "Too many $Kind choices."; Items = @() }
    }
    $seen = @{}
    foreach ($entry in $entries) {
        if ($Kind -eq "Workspace") {
            $id = Get-DeployPropertyValue $entry "id"
            $action = ([string](Get-DeployPropertyValue $entry "action")).Trim().ToLowerInvariant()
            if (-not (Test-DeployGuid $id) -or $action -notin @("replace", "keep")) {
                return [pscustomobject]@{ Ok = $false; Error = "Each workspace choice needs a workspace GUID and the action replace or keep."; Items = @() }
            }
            $key = ConvertTo-DeployGuidKey $id
            if ($seen.ContainsKey($key)) { return [pscustomobject]@{ Ok = $false; Error = "A workspace appears twice in the choices."; Items = @() } }
            $seen[$key] = $true
            [void]$result.Add([pscustomobject][ordered]@{ id = $key; action = $action })
        } else {
            $fromId = Get-DeployPropertyValue $entry "fromId"
            $toId = Get-DeployPropertyValue $entry "toId"
            if (-not (Test-DeployGuid $fromId) -or -not (Test-DeployGuid $toId)) {
                return [pscustomobject]@{ Ok = $false; Error = "Each dataflow choice needs a source and a target dataflow GUID."; Items = @() }
            }
            $key = ConvertTo-DeployGuidKey $fromId
            if ($seen.ContainsKey($key)) { return [pscustomobject]@{ Ok = $false; Error = "A dataflow appears twice in the choices."; Items = @() } }
            $seen[$key] = $true
            [void]$result.Add([pscustomobject][ordered]@{ fromId = $key; toId = (ConvertTo-DeployGuidKey $toId) })
        }
    }
    return [pscustomobject]@{ Ok = $true; Error = ""; Items = @($result) }
}

function Get-DeployItemTypeList {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return [pscustomobject]@{ Ok = $true; Error = ""; Items = @($script:DeployItemTypes) } }
    $types = @(@($Value) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($type in $types) {
        if ($script:DeployItemTypes -notcontains $type) { return [pscustomobject]@{ Ok = $false; Error = "Unknown item type '$(Get-RebindSafeText $type 60)'. Use SemanticModel or Report."; Items = @() } }
    }
    if ($types.Count -eq 0) { return [pscustomobject]@{ Ok = $false; Error = "Choose the semantic model, the report, or both."; Items = @() } }
    return [pscustomobject]@{ Ok = $true; Error = ""; Items = @($script:DeployItemTypes | Where-Object { $types -contains $_ }) }
}

function Get-DeployPrepareRequest {
    # {pbipPath, workspaceId, workspaceName?, itemTypes?, workspaceActions?, dataflowChoices?}
    param([AllowNull()][object]$Body)

    $fail = { param([string]$Message) [pscustomobject]@{ Ok = $false; Error = $Message } }
    if ($null -eq $Body -or $Body -isnot [System.Management.Automation.PSCustomObject]) { return & $fail "The request must be a JSON object." }
    $path = ([string](Get-DeployPropertyValue $Body "pbipPath")).Trim()
    if (-not $path) { return & $fail "Choose the PBIP project folder." }
    if ($path.Length -gt $script:DeployProfileLimits.MaxPath) { return & $fail "The folder path is too long." }
    $workspaceId = ([string](Get-DeployPropertyValue $Body "workspaceId")).Trim()
    if (-not (Test-DeployGuid $workspaceId)) { return & $fail "Choose the target workspace." }
    $workspaceName = Get-RebindSafeText (Get-DeployPropertyValue $Body "workspaceName") $script:DeployProfileLimits.MaxName
    $types = Get-DeployItemTypeList (Get-DeployPropertyValue $Body "itemTypes")
    if (-not $types.Ok) { return & $fail $types.Error }
    $actions = Get-DeployChoiceList (Get-DeployPropertyValue $Body "workspaceActions") -Kind Workspace
    if (-not $actions.Ok) { return & $fail $actions.Error }
    $choices = Get-DeployChoiceList (Get-DeployPropertyValue $Body "dataflowChoices") -Kind Dataflow
    if (-not $choices.Ok) { return & $fail $choices.Error }
    return [pscustomobject]@{
        Ok = $true; Error = ""
        PbipPath = $path
        WorkspaceId = ConvertTo-DeployGuidKey $workspaceId
        WorkspaceName = $workspaceName
        ItemTypes = @($types.Items)
        WorkspaceActions = @($actions.Items)
        DataflowChoices = @($choices.Items)
    }
}

function ConvertTo-DeployProfileCollection {
    # Validates a whole saved collection; the file is replaced only when every profile is valid.
    param([AllowNull()][object]$Value)

    $fail = { param([string]$Message) [pscustomobject]@{ Ok = $false; Error = $Message; Profiles = @() } }
    $entries = if ($null -eq $Value) { @() } else { @($Value) }
    if ($entries.Count -gt $script:DeployProfileLimits.MaxProfiles) { return & $fail "Too many Deploy profiles." }
    $profiles = New-Object System.Collections.ArrayList
    $names = @{}
    foreach ($entry in $entries) {
        if ($entry -isnot [System.Management.Automation.PSCustomObject]) { return & $fail "Each Deploy profile must be an object." }
        $name = ([string](Get-DeployPropertyValue $entry "name")).Trim()
        if (-not $name) { return & $fail "Each Deploy profile needs a name." }
        if (-not (Test-RebindPlainText $name $script:DeployProfileLimits.MaxName)) { return & $fail "Profile name '$(Get-RebindSafeText $name 60)' is too long or contains control characters." }
        if ($names.ContainsKey($name.ToLowerInvariant())) { return & $fail "Two Deploy profiles are named '$(Get-RebindSafeText $name 60)'." }
        $names[$name.ToLowerInvariant()] = $true
        $path = ([string](Get-DeployPropertyValue $entry "pbipPath")).Trim()
        if (-not (Test-RebindPlainText $path $script:DeployProfileLimits.MaxPath)) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': the folder path is too long or contains control characters." }
        $workspaceId = ([string](Get-DeployPropertyValue $entry "workspaceId")).Trim()
        if ($workspaceId -and -not (Test-DeployGuid $workspaceId)) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': the workspace ID is not a GUID." }
        $workspaceName = ([string](Get-DeployPropertyValue $entry "workspaceName")).Trim()
        if (-not (Test-RebindPlainText $workspaceName $script:DeployProfileLimits.MaxName)) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': the workspace name is too long." }
        $types = Get-DeployItemTypeList (Get-DeployPropertyValue $entry "itemTypes")
        if (-not $types.Ok) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': $($types.Error)" }
        $actions = Get-DeployChoiceList (Get-DeployPropertyValue $entry "workspaceActions") -Kind Workspace
        if (-not $actions.Ok) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': $($actions.Error)" }
        $choices = Get-DeployChoiceList (Get-DeployPropertyValue $entry "dataflowChoices") -Kind Dataflow
        if (-not $choices.Ok) { return & $fail "Profile '$(Get-RebindSafeText $name 60)': $($choices.Error)" }
        [void]$profiles.Add([pscustomobject][ordered]@{
            name = $name; pbipPath = $path
            workspaceId = $(if ($workspaceId) { ConvertTo-DeployGuidKey $workspaceId } else { "" }); workspaceName = $workspaceName
            itemTypes = @($types.Items); workspaceActions = @($actions.Items); dataflowChoices = @($choices.Items)
        })
    }
    return [pscustomobject]@{ Ok = $true; Error = ""; Profiles = @($profiles) }
}

function Read-DeployProfileFile {
    # Ok with Json "[]" when the file does not exist yet. An unreadable file is reported,
    # never treated as empty, so a later save cannot overwrite it by accident.
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.File]::Exists($Path)) { return [pscustomobject]@{ Ok = $true; Error = ""; Json = "[]"; Profiles = @() } }
    try {
        $text = (Read-RebindTextFile -Path $Path).Text
        $parsed = if ([string]::IsNullOrWhiteSpace($text)) { @() } else { ConvertFrom-Json -InputObject $text -ErrorAction Stop }
        $collection = ConvertTo-DeployProfileCollection $parsed
        if (-not $collection.Ok) { throw $collection.Error }
        return [pscustomobject]@{ Ok = $true; Error = ""; Json = (ConvertTo-RebindJsonArray $collection.Profiles); Profiles = @($collection.Profiles) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Error = "deploy-profiles.json could not be read: $(Get-RebindSafeText $_.Exception.Message 200). It was not changed."; Json = ""; Profiles = @() }
    }
}

function Save-DeployProfileFile {
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyString()][string]$Json)

    $current = Read-DeployProfileFile -Path $Path
    if (-not $current.Ok) { return @{ StatusCode = 409; Body = @{ ok = $false; error = $current.Error } } }
    try { $parsed = ConvertFrom-Json -InputObject $Json -ErrorAction Stop } catch {
        return @{ StatusCode = 400; Body = @{ ok = $false; error = "Invalid profile JSON" } }
    }
    $collection = ConvertTo-DeployProfileCollection $parsed
    if (-not $collection.Ok) { return @{ StatusCode = 400; Body = @{ ok = $false; error = $collection.Error } } }
    try {
        Write-RebindJsonAtomic -Path $Path -Json (ConvertTo-RebindJsonArray $collection.Profiles)
    } catch {
        return @{ StatusCode = 500; Body = @{ ok = $false; error = "deploy-profiles.json could not be saved: $(Get-RebindSafeText $_.Exception.Message 200)" } }
    }
    return @{ StatusCode = 200; Body = @{ ok = $true } }
}

# ============================================================
# The temporary copy
# ============================================================
function Test-DeployCachePath {
    # Power BI Desktop's local cache (.pbi) is never copied or published.
    param([string]$RelativePath)
    return ("\" + $RelativePath.Replace('/', '\')) -match '\\\.pbi(\\|$)'
}

function Remove-DeployFolder {
    # Deletes a temporary copy, read-only files included (Directory.Delete refuses them).
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return }
    foreach ($file in [System.IO.Directory]::GetFiles($Path, "*", [System.IO.SearchOption]::AllDirectories)) {
        [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)
    }
    [System.IO.Directory]::Delete($Path, $true)
}

function New-DeployStaging {
    # Copies every item folder (without .pbi) into StagingDir, refuses when a reviewed file
    # changed or a new one appeared, replaces the old GUIDs in one pass and checks that none
    # is left. Throws on any problem; the caller deletes StagingDir.
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Manifest,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Replacements,
        [Parameter(Mandatory = $true)][string]$StagingDir,
        [hashtable]$Writer
    )

    $ErrorActionPreference = "Stop"
    $expected = @{}
    foreach ($entry in @($Manifest)) { $expected[([string]$entry.path).ToLowerInvariant()] = [string]$entry.hash }
    $map = @{}
    $labels = @{}
    foreach ($replacement in @($Replacements)) {
        $map[(ConvertTo-DeployGuidKey $replacement.from)] = ConvertTo-DeployGuidKey $replacement.to
        $labels[(ConvertTo-DeployGuidKey $replacement.from)] = $replacement
    }
    foreach ($to in @($map.Values)) {
        if ($map.ContainsKey($to)) { throw "ID $to is both replaced and used as a replacement. Prepare again; nothing was deployed." }
    }

    [System.IO.Directory]::CreateDirectory($StagingDir) | Out-Null
    $copied = 0
    $targets = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($item in @($Items)) {
        $listing = Get-DeployItemFiles -Root $Root -Folder $item.folder
        if (@($listing.Errors).Count -gt 0) { throw "$($listing.Errors[0].reason). Nothing was deployed." }
        foreach ($file in @($listing.Files)) {
            $destination = [System.IO.Path]::Combine($StagingDir, $file.Relative)
            [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($destination)) | Out-Null
            [System.IO.File]::Copy($file.FullName, $destination, $false)
            # A read-only source (TFVC, Perforce, extracted archives) must not make the copy
            # read-only: the copy is rewritten below and deleted afterwards.
            [System.IO.File]::SetAttributes($destination, [System.IO.FileAttributes]::Normal)
            $copied++
            # The copy must be exactly the reviewed folder.
            $key = $file.Relative.ToLowerInvariant()
            $seen[$key] = $true
            if (-not $expected.ContainsKey($key)) { throw "The project changed after Prepare: $($file.Relative) is new. Prepare again; nothing was deployed." }
            $hash = Get-RebindHash ([System.IO.File]::ReadAllBytes($destination))
            if ($hash -ne $expected[$key]) { throw "The project changed after Prepare: $($file.Relative) was edited. Prepare again; nothing was deployed." }
            if ($file.IsText) { [void]$targets.Add([pscustomobject]@{ Relative = $file.Relative; Path = $destination }) }
        }
    }
    foreach ($key in $expected.Keys) {
        if (-not $seen.ContainsKey($key)) { throw "The project changed after Prepare: $key is missing. Prepare again; nothing was deployed." }
    }

    $counts = @{}
    foreach ($key in $map.Keys) { $counts[$key] = 0 }
    $changed = 0
    if ($map.Count -gt 0) {
        $pattern = "(?i)" + ((@($map.Keys) | ForEach-Object { [regex]::Escape($_) }) -join "|")
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{
            param($match)
            $key = $match.Value.ToLowerInvariant()
            $counts[$key] = $counts[$key] + 1
            return $map[$key]
        }
        foreach ($target in $targets) {
            $content = Read-RebindTextFile -Path $target.Path
            $updated = [regex]::Replace($content.Text, $pattern, $evaluator)
            if ($updated -cne $content.Text) {
                [System.IO.File]::WriteAllBytes($target.Path, (ConvertTo-RebindEncodedBytes -Text $updated -Encoding $content.Encoding))
                $changed++
            }
        }
        $remaining = New-Object System.Collections.ArrayList
        foreach ($target in $targets) {
            $text = (Read-RebindTextFile -Path $target.Path).Text
            foreach ($key in $map.Keys) {
                $found = Find-RebindGuidLines -Text $text -Guid $key
                foreach ($line in @($found.Lines)) { [void]$remaining.Add("$($target.Relative):$($line.line)") }
            }
        }
        if ($remaining.Count -gt 0) { throw "Old IDs are still in the copy after replacement ($((@($remaining) | Select-Object -First 5) -join ', ')). Nothing was deployed." }
    }

    $perId = @(foreach ($key in $map.Keys) {
        [pscustomobject][ordered]@{ kind = $labels[$key].kind; label = $labels[$key].label; from = $key; to = $map[$key]; count = $counts[$key] }
    })
    $total = 0
    foreach ($entry in $perId) { $total += $entry.count }
    if ($Writer) {
        Add-RebindLog $Writer "Copied $copied file(s) to a temporary folder (the project folder is not changed)."
        foreach ($entry in @($perId | Sort-Object kind, label)) { Add-RebindLog $Writer "  $($entry.kind) '$($entry.label)': $($entry.count) replacement(s)" }
        Add-RebindLog $Writer "Replaced $total ID occurrence(s) in $changed file(s); no old ID is left in the copy."
    }
    return [pscustomobject][ordered]@{ filesCopied = $copied; filesChanged = $changed; totalReplacements = $total; replacements = @($perId) }
}

# ============================================================
# Python and fabric-cicd
# ============================================================
function Get-DeployPythonCandidates {
    # In order: POWERBI_DEPLOY_PYTHON, the panel's own environment made by
    # Install-DeployTools.ps1, then python.exe on PATH (not the Microsoft Store alias,
    # which opens the Store instead of running).
    $candidates = New-Object System.Collections.ArrayList
    foreach ($scope in @("Process", "User")) {
        $configured = [Environment]::GetEnvironmentVariable("POWERBI_DEPLOY_PYTHON", $scope)
        if (-not [string]::IsNullOrWhiteSpace($configured)) {
            [void]$candidates.Add([pscustomobject]@{ Path = $configured.Trim().Trim('"'); Source = "POWERBI_DEPLOY_PYTHON" })
            break
        }
    }
    $localAppData = [Environment]::GetFolderPath("LocalApplicationData")
    if ($localAppData) {
        [void]$candidates.Add([pscustomobject]@{ Path = [System.IO.Path]::Combine($localAppData, "PowerBIControlPanel", "deploy-venv", "Scripts", "python.exe"); Source = "panel environment" })
    }
    foreach ($command in @(Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue)) {
        if ($command.Source -and $command.Source -notmatch '\\WindowsApps\\') {
            [void]$candidates.Add([pscustomobject]@{ Path = $command.Source; Source = "PATH" })
        }
    }
    return @($candidates)
}

function Invoke-DeployProcess {
    # Runs a program without a window and returns its exit code and output. UTF-8 both ways.
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$Arguments,
        [AllowEmptyString()][string]$InputText = "",
        [int]$TimeoutSeconds = 60,
        [hashtable]$Environment = @{}
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8"
    $psi.EnvironmentVariables["PYTHONUTF8"] = "1"
    foreach ($key in $Environment.Keys) {
        if ($null -eq $Environment[$key]) { $psi.EnvironmentVariables.Remove($key) } else { $psi.EnvironmentVariables[$key] = [string]$Environment[$key] }
    }
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($InputText)
    try {
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.Close()
    } catch { }
    $timedOut = -not $process.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) { try { $process.Kill() } catch { } ; $process.WaitForExit(5000) | Out-Null }
    return [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $process.ExitCode })
        TimedOut = $timedOut
        StdOut = $(if ($stdout.Wait(5000)) { $stdout.Result } else { "" })
        StdErr = $(if ($stderr.Wait(5000)) { $stderr.Result } else { "" })
    }
}

function Get-DeployPythonInfo {
    # The first Python that can import fabric-cicd, or why none can. Nothing is installed.
    $installHint = "Run setup.bat again (it installs Python and fabric-cicd for your user), or set POWERBI_DEPLOY_PYTHON to a python.exe that has fabric-cicd $($script:DeployFabricCicdVersion)."
    $probe = "-X utf8 -c ""import sys; from fabric_cicd import constants; print(sys.version.split()[0]); print(constants.VERSION)"""
    $tried = New-Object System.Collections.ArrayList
    foreach ($candidate in @(Get-DeployPythonCandidates)) {
        if (-not [System.IO.File]::Exists($candidate.Path)) {
            if ($candidate.Source -eq "POWERBI_DEPLOY_PYTHON") { [void]$tried.Add("POWERBI_DEPLOY_PYTHON points to a file that does not exist") }
            continue
        }
        try {
            $run = Invoke-DeployProcess -FilePath $candidate.Path -Arguments $probe -TimeoutSeconds 90
        } catch {
            [void]$tried.Add("$($candidate.Source): $(Get-RebindSafeText $_.Exception.Message 120)")
            continue
        }
        $lines = @(([string]$run.StdOut) -split "\r?\n" | Where-Object { $_.Trim() })
        if ($run.ExitCode -eq 0 -and $lines.Count -ge 2) {
            $version = $lines[1].Trim()
            $warning = if ($version -ne $script:DeployFabricCicdVersion) { "fabric-cicd $version is installed; the panel was tested with $($script:DeployFabricCicdVersion)." } else { "" }
            return [pscustomobject][ordered]@{
                available = $true; pythonPath = $candidate.Path; source = $candidate.Source
                pythonVersion = $lines[0].Trim(); fabricCicdVersion = $version; expectedVersion = $script:DeployFabricCicdVersion
                warning = $warning; error = ""; installHint = ""
            }
        }
        $reason = if ($run.TimedOut) { "did not answer in time" } elseif (([string]$run.StdErr) -match "No module named 'fabric_cicd'") { "has no fabric-cicd" } else { "could not import fabric-cicd" }
        [void]$tried.Add("$($candidate.Source) Python $reason")
    }
    $message = if ($tried.Count -gt 0) { "No usable Python with fabric-cicd was found ($($tried -join '; '))." } else { "Python was not found on this PC." }
    return [pscustomobject][ordered]@{
        available = $false; pythonPath = ""; source = ""; pythonVersion = ""; fabricCicdVersion = ""; expectedVersion = $script:DeployFabricCicdVersion
        warning = ""; error = $message; installHint = $installHint
    }
}

function Get-DeployFabricToken {
    # A Fabric API token from the panel's own sign-in context (New-PowerBiAuthContext):
    # app-only with the certificate, or silently from the device-code cache. Never
    # interactive. Returns Token and ExpiresOn (Unix seconds).
    param([Parameter(Mandatory = $true)][object]$Context)

    try {
        if ($Context.Mode -eq "service-principal") {
            $assertion = New-PowerBiClientAssertion -Certificate $Context.Certificate -ClientId $Context.ClientId -Audience $Context.TokenEndpoint
            $client = New-MsalClientApplication -ClientId $Context.ClientId -TenantId $Context.TenantId -ClientAssertion $assertion -ErrorAction Stop
            $result = Get-MsalToken -ConfidentialClientApplication $client -Scopes $script:DeployFabricScope -ErrorAction Stop
        } else {
            # Forced, so a cached token close to expiry is never handed to a long run.
            $result = Get-MsalToken -PublicClientApplication $Context.Client -Scopes $script:DeployFabricScope -Silent -ForceRefresh -ErrorAction Stop
        }
    } catch {
        $hint = if ($Context.Mode -eq "service-principal") {
            "The tenant setting 'Service principals can call Fabric public APIs' must allow the certificate app."
        } else {
            "Sign in again from the Deploy tab."
        }
        throw "A Fabric API token could not be obtained ($($Context.Mode) sign-in). $hint Entra said: $(Get-PowerBiSafeText $_)"
    }
    $token = [string]$result.AccessToken
    if ([string]::IsNullOrWhiteSpace($token)) { throw "Fabric sign-in returned an empty access token." }
    $expires = [DateTimeOffset]::UtcNow.AddMinutes(50).ToUnixTimeSeconds()
    try { if ($result.ExpiresOn) { $expires = ([DateTimeOffset]$result.ExpiresOn).ToUnixTimeSeconds() } } catch { }
    return [pscustomobject]@{ Token = $token; ExpiresOn = [long]$expires }
}

# ============================================================
# Prepare (server side; needs refresh-catalog.ps1 loaded and initialised with a token)
# ============================================================
function Get-DeployCachedLookup {
    # Power BI lookups are kept for five minutes, so changing a choice and preparing again
    # is quick. Refresh forces new lookups (the Prepare button).
    param([Parameter(Mandatory = $true)][hashtable]$Cache, [Parameter(Mandatory = $true)][string]$Key, [Parameter(Mandatory = $true)][scriptblock]$Load, [switch]$Refresh)

    $entry = $Cache[$Key]
    if (-not $Refresh -and $entry -and ((Get-Date) - $entry.At) -lt [TimeSpan]::FromMinutes(5)) { return $entry.Value }
    $value = & $Load
    $Cache[$Key] = @{ At = Get-Date; Value = $value }
    return $value
}

function Get-DeploySourceLookup {
    # Name and dataflows of a workspace the project reads from. Any failure (including no
    # access, which Power BI may report as 401) becomes a warning: the user can still
    # choose target dataflows by hand.
    param([Parameter(Mandatory = $true)][string]$WorkspaceId)

    try {
        $list = @((Invoke-PowerBiRequest -Method GET -Uri "$script:PowerBiApi/groups/$WorkspaceId/dataflows").value)
        $dataflows = @($list | Where-Object { $_ -and ($_.objectId -or $_.id) } | ForEach-Object {
            [pscustomobject]@{ id = $(if ($_.objectId) { [string]$_.objectId } else { [string]$_.id }); name = ([string]$_.name).Trim() }
        })
        $name = ""
        try { $name = ([string](Invoke-PowerBiRequest -Method GET -Uri "$script:PowerBiApi/groups/$WorkspaceId").name).Trim() } catch { }
        return @{ Ok = $true; Name = $name; Dataflows = @($dataflows); Error = "" }
    } catch {
        return @{ Ok = $false; Name = ""; Dataflows = @(); Error = (Get-RebindSafeText $_.Exception.Message 200) }
    }
}

function Invoke-DeployPrepare {
    # Builds the plan for a validated request. Returns StatusCode, Body for the page, and
    # Stored (the plan with its file list) for the run that follows.
    param(
        [Parameter(Mandatory = $true)][object]$Request,
        [Parameter(Mandatory = $true)][hashtable]$Cache,
        [switch]$Refresh
    )

    $project = Get-DeployProject -Root $Request.PbipPath
    if (-not $project.Ok) { return @{ StatusCode = 400; Body = @{ ok = $false; error = $project.Error } } }
    $references = Get-DeployReferences -Project $project
    $target = $Request.WorkspaceId

    try {
        $catalog = Get-DeployCachedLookup -Cache $Cache -Key "items:$target" -Refresh:$Refresh -Load { Get-RefreshCatalogWorkspaceItems -WorkspaceId $target }
    } catch {
        if (Test-RefreshAuthorizationError $_) { return @{ StatusCode = 401; Body = @{ ok = $false; error = "Power BI rejected the sign-in. Sign in again." } } }
        return @{ StatusCode = 502; Body = @{ ok = $false; error = "The target workspace could not be read: $(Get-RefreshShortError $_)" } }
    }
    $targetName = if ($Request.WorkspaceName -and -not (Test-DeployGuid $Request.WorkspaceName)) { $Request.WorkspaceName } else { Get-RefreshWorkspaceLabel $target }

    $lookups = @{}
    foreach ($workspace in @($references.Workspaces | Where-Object { $_.id -ne $target })) {
        $id = $workspace.id
        $lookups[$id] = Get-DeployCachedLookup -Cache $Cache -Key "source:$id" -Refresh:$Refresh -Load { Get-DeploySourceLookup -WorkspaceId $id }
    }

    $plan = New-DeployPlan -Project $project -References $references -TargetWorkspaceId $target -TargetWorkspaceName $targetName -ItemTypes $Request.ItemTypes `
        -SourceLookups $lookups -TargetCatalog $catalog `
        -WorkspaceActions (ConvertTo-DeployChoiceMap $Request.WorkspaceActions -KeyName "id" -ValueName "action") `
        -DataflowChoices (ConvertTo-DeployChoiceMap $Request.DataflowChoices -KeyName "fromId" -ValueName "toId")
    $planId = Get-DeployPlanSignature -Plan $plan -Manifest $references.Manifest
    return @{
        StatusCode = 200
        Body = @{ ok = $true; planId = $planId; plan = $plan }
        Stored = [pscustomobject]@{ PlanId = $planId; Plan = $plan; Manifest = @($references.Manifest); CreatedAt = (Get-Date) }
    }
}

# ============================================================
# The worker (Invoke-DeployRun.ps1)
# ============================================================
function ConvertFrom-DeployToolLine {
    # One output line of the bridge without colour codes and with any bearer token masked.
    # fabric-cicd's banner lines (only '#' or '-') come back empty and are not logged.
    param([AllowEmptyString()][string]$Line)

    $text = $Line -replace '\x1b\[[0-9;]*[A-Za-z]', ''
    $text = $text -replace '(?i)(bearer\s+)[A-Za-z0-9\-\._~\+/]+=*', '$1***'
    $text = $text -replace 'eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]+', '***'
    if ($text -match '^\s*(\[\w+\]\s+)?(\d\d:\d\d:\d\d\s+-\s*)?[#\-\s]*$') { return "" }
    return Get-RebindSafeText $text 1000
}

function Invoke-DeployBridge {
    # Runs runtime\fabric_deploy.py on the temporary copy and streams its log into the
    # status. The token goes to Python on standard input only.
    param(
        [Parameter(Mandatory = $true)][string]$PythonPath,
        [Parameter(Mandatory = $true)][string]$BridgePath,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][hashtable]$Writer,
        [int]$TimeoutMinutes = $script:DeployRunTimeoutMinutes
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PythonPath
    $psi.Arguments = "-u -X utf8 " + (ConvertTo-RebindProcessArgument $BridgePath)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.WorkingDirectory = [string]$Config.repositoryDirectory
    $psi.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8"
    $psi.EnvironmentVariables["PYTHONUTF8"] = "1"
    foreach ($name in @("FABRIC_CICD_HTTP_TRACE_ENABLED", "FABRIC_CICD_HTTP_TRACE_FILE", "FABRIC_CICD_FILE_LOGGING_ENABLED", "POWERBI_DEPLOY_FABRIC_TOKEN", "POWERBI_DEPLOY_FABRIC_TOKEN_EXPIRES")) {
        $psi.EnvironmentVariables.Remove($name)
    }

    $process = [System.Diagnostics.Process]::Start($psi)
    $stderr = $process.StandardError.ReadToEndAsync()
    $json = ConvertTo-Json -InputObject $Config -Depth 6 -Compress
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    $json = $null
    $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $process.StandardInput.Close()
    [Array]::Clear($bytes, 0, $bytes.Length)

    $result = $null
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $timedOut = $false
    while ($true) {
        $read = $process.StandardOutput.ReadLineAsync()
        while (-not $read.Wait(1000)) {
            if ((Get-Date) -gt $deadline) { $timedOut = $true; break }
        }
        if ($timedOut) { break }
        $line = $read.Result
        if ($null -eq $line) { break }
        if ($line.StartsWith($script:DeployResultPrefix)) {
            try { $result = ConvertFrom-Json -InputObject $line.Substring($script:DeployResultPrefix.Length) -ErrorAction Stop } catch { }
            continue
        }
        $text = ConvertFrom-DeployToolLine $line
        if ($text) { Add-RebindLog $Writer $text }
    }
    if ($timedOut) {
        try { $process.Kill() } catch { }
        Add-RebindLog $Writer "ERROR: fabric-cicd did not finish within $TimeoutMinutes minutes and was stopped. Check the target workspace before trying again."
    }
    $process.WaitForExit(10000) | Out-Null
    $errorText = if ($stderr.Wait(5000)) { [string]$stderr.Result } else { "" }
    foreach ($line in @($errorText -split "\r?\n" | Where-Object { $_.Trim() } | Select-Object -Last 15)) {
        Add-RebindLog $Writer (ConvertFrom-DeployToolLine $line)
    }
    $exitCode = if ($timedOut) { -1 } elseif ($process.HasExited) { $process.ExitCode } else { -1 }
    return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = $timedOut; Result = $result }
}

function Invoke-DeployWorker {
    # Returns 0 when the run finished (the status says whether it passed), 1 on an
    # unexpected error, 3 when another deployment holds the lock (nothing was done).
    # The payload file is read once and deleted.
    param(
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$PayloadPath,
        [Parameter(Mandatory = $true)][string]$StatusFile,
        [Parameter(Mandatory = $true)][string]$LockFile,
        [string]$ErrorLogPath = "",
        [string]$Token = "",
        [long]$TokenExpiresOn = 0
    )

    $ErrorActionPreference = "Stop"
    $lock = Enter-RebindLock -Path $LockFile -OperationId $OperationId -Kind "deploy" -Attempts 10
    if ($null -eq $lock) {
        Write-RebindErrorLog $ErrorLogPath "Deploy $OperationId not started: another deployment holds the lock"
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        return 3
    }

    $payload = $null
    $state = [ordered]@{
        operationId = $OperationId
        kind = "deploy"
        ownerPid = $PID
        phase = "starting"
        running = $true
        error = ""
        logs = New-Object System.Collections.ArrayList
        target = $null
        items = @()
        staging = $null
        snapshot = $null
        published = @()
        startedAt = (Get-Date).ToUniversalTime().ToString("o")
        finishedAt = ""
    }
    $writer = New-RebindStatusWriter -Path $StatusFile -State $state
    $stagingDir = ""
    try {
        $payloadText = Read-RebindSharedText -Path $PayloadPath
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        $payload = ConvertFrom-Json -InputObject $payloadText -ErrorAction Stop
        $payloadText = $null
        $checkOnly = $payload.CheckOnly -eq $true
        $state.kind = if ($checkOnly) { "check" } else { "deploy" }
        $state.target = $payload.Target
        $state.items = @($payload.Items | Where-Object { $_.selected })
        $state.planId = [string]$payload.PlanId
        $state.phase = "staging"
        Save-RebindStatus $writer
        $verb = if ($checkOnly) { "Check (nothing is published)" } else { "Deploy" }
        Add-RebindLog $writer "$verb to workspace '$($payload.Target.name)' ($($payload.Target.id)) with fabric-cicd."

        if ([string]::IsNullOrWhiteSpace($Token)) { throw "No Fabric token was handed to the worker. Sign in and try again." }
        $stagingDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "PowerBIControlPanel-deploy", $OperationId)
        $state.staging = New-DeployStaging -Root ([string]$payload.Root) -Items @($payload.Items) -Manifest @($payload.Manifest) -Replacements @($payload.Replacements) -StagingDir $stagingDir -Writer $writer

        if (-not $checkOnly) {
            $toUpdate = @($payload.Items | Where-Object { $_.selected -and ([string]$_.action) -eq "update" })
            if ($payload.Snapshot -eq $false) {
                $state.snapshot = [ordered]@{ path = ""; items = @(); skipped = $true; reason = "turned off" }
                Add-RebindLog $writer "WARNING: no copy of the published items is saved for this run (turned off)."
            } elseif ($toUpdate.Count -eq 0) {
                $state.snapshot = [ordered]@{ path = ""; items = @(); skipped = $true; reason = "nothing updated" }
                Add-RebindLog $writer "No copy needed: every item is new in the target workspace."
            } else {
                $state.phase = "snapshot"
                Save-RebindStatus $writer
                try {
                    $state.snapshot = Save-DeploySnapshot -Items $toUpdate -Target $payload.Target -OperationId $OperationId -PlanId ([string]$payload.PlanId) -Token $Token -Root ([string]$payload.SnapshotRoot) -Writer $writer
                } catch {
                    $state.error = "Nothing was published, because a copy of the published items could not be saved: $(Get-RebindSafeText $_.Exception.Message 700) To deploy without a copy, turn off 'Save a copy of the published items first' for this run."
                    Add-RebindLog $writer "=== FAILED ==="
                    Add-RebindLog $writer $state.error
                    Set-RebindPhase $writer "failed"
                    return 0
                }
            }
        }

        $state.phase = if ($checkOnly) { "checking" } else { "publishing" }
        Save-RebindStatus $writer
        $config = @{
            repositoryDirectory = $stagingDir
            workspaceId = [string]$payload.Target.id
            itemTypes = @($payload.ItemTypes)
            checkOnly = $checkOnly
            token = $Token
            expiresOn = $TokenExpiresOn
        }
        $Token = $null
        $run = Invoke-DeployBridge -PythonPath ([string]$payload.PythonPath) -BridgePath ([System.IO.Path]::Combine($PSScriptRoot, "fabric_deploy.py")) -Config $config -Writer $writer
        $config.token = $null
        $result = $run.Result
        if ($run.ExitCode -eq 0 -and $result -and $result.ok -eq $true) {
            $state.published = @($result.items)
            if ($checkOnly) {
                Add-RebindLog $writer "=== CHECK PASSED ==="
                Add-RebindLog $writer "fabric-cicd read the target workspace and the copied items. Nothing was published."
            } else {
                Add-RebindLog $writer "=== DEPLOYED ==="
                foreach ($item in @($result.items)) { Add-RebindLog $writer "  $($item.type) '$($item.name)' -> $($item.id)" }
                Add-RebindLog $writer "Next: refresh the semantic model in the target workspace. Until then the workspace list keeps showing the last data refresh date. Dataflows are not published by Deploy. A newly created model also needs its data source credentials in the Power BI service."
            }
            Set-RebindPhase $writer "done"
        } else {
            $reason = if ($result -and $result.error) { [string]$result.error } elseif ($run.TimedOut) { "fabric-cicd timed out" } else { "fabric-cicd stopped with exit code $($run.ExitCode)" }
            $state.error = Get-RebindSafeText $reason 1000
            if (-not $checkOnly) {
                $state.error += " Items published before the failure stay published; check the target workspace."
            }
            Add-RebindLog $writer "=== FAILED ==="
            Add-RebindLog $writer $state.error
            Set-RebindPhase $writer "failed"
        }
        return 0
    } catch {
        $message = Get-RebindSafeText $_.Exception.Message 1000
        Write-RebindErrorLog $ErrorLogPath "Deploy $OperationId failed: $message"
        try {
            Add-RebindLog $writer "ERROR: $message"
            $state.error = $message
            Set-RebindPhase $writer "failed"
        } catch { }
        return 1
    } finally {
        $state.finishedAt = (Get-Date).ToUniversalTime().ToString("o")
        if ($stagingDir -and [System.IO.Directory]::Exists($stagingDir)) {
            try { Remove-DeployFolder -Path $stagingDir } catch {
                try { Add-RebindLog $writer "WARNING: the temporary copy could not be deleted: $stagingDir" } catch { }
            }
        }
        try { Save-RebindStatus $writer } catch { }
        $lock.Dispose()
    }
}

# ============================================================
# Snapshot of the published items (worker side)
# ============================================================
function Get-DeploySnapshotRoot {
    param([string]$Root)
    if ($Root) { return $Root }
    return [System.IO.Path]::Combine($env:LOCALAPPDATA, "PowerBIControlPanel", "deploy-snapshots")
}

function Save-DeploySnapshot {
    # Downloads the published version of every item the run will update into
    # <root>\<yyyyMMdd-HHmmss>-<operation>\, writes snapshot.json, makes the folder a PBIP
    # project, then applies retention. Throws, leaving no folder, when any item cannot be
    # saved. Returns the status record for the page.
    param(
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][object]$Target,
        [Parameter(Mandatory = $true)][string]$OperationId,
        [string]$PlanId = "",
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$Root = "",
        [hashtable]$Writer = $null
    )

    $Root = Get-DeploySnapshotRoot $Root
    $stamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    $folder = [System.IO.Path]::Combine($Root, "$stamp-$($OperationId.Substring(0, [Math]::Min(8, $OperationId.Length)))")
    Add-RebindLog $Writer "Saving a copy of the $($Items.Count) published item(s) that will be updated."
    [System.IO.Directory]::CreateDirectory($folder) | Out-Null
    $saved = New-Object System.Collections.ArrayList
    try {
        foreach ($item in $Items) {
            $type = [string]$item.type
            $name = [string]$item.name
            $id = ([string]$item.existingId).Trim()
            if (-not (Test-DeployGuid $id)) { throw "$(Get-PbipItemLabel $type $name) has no ID in the target workspace. Prepare again." }
            $itemFolder = (Get-PbipFolderName $name) + "." + $type
            $result = Save-PbipItemDefinition -WorkspaceId ([string]$Target.id) -ItemId $id -Type $type -Destination ([System.IO.Path]::Combine($folder, $itemFolder)) -Token $Token -Name $name
            [void]$saved.Add($result)
            Add-RebindLog $Writer "  $(Get-PbipItemLabel $type $name): $($result.fileCount) files in $($result.seconds) s."
        }
        $report = @($saved | Where-Object type -eq "Report") | Select-Object -First 1
        $model = @($saved | Where-Object type -eq "SemanticModel") | Select-Object -First 1
        $binding = ConvertTo-PbipProject -Root $folder -ReportFolder $(if ($report) { $report.folder } else { "" }) -ModelFolder $(if ($model) { $model.folder } else { "" }) -ModelId $(if ($model) { $model.id } else { "" })
        $manifest = [ordered]@{
            savedAt = (Get-Date).ToUniversalTime().ToString("o")
            operationId = $OperationId
            planId = $PlanId
            target = [ordered]@{ id = [string]$Target.id; name = [string]$Target.name }
            reportBinding = $binding
            items = @($saved | ForEach-Object {
                [ordered]@{ type = $_.type; name = $_.name; id = $_.id; folder = $_.folder; fileCount = $_.fileCount; files = @($_.files | ForEach-Object { [ordered]@{ path = $_.path; sha256 = $_.sha256 } }) }
            })
        }
        Write-RebindJsonAtomic -Path ([System.IO.Path]::Combine($folder, "snapshot.json")) -Value $manifest
    } catch {
        try { Remove-PbipFolder $folder } catch { }
        throw
    }
    Add-RebindLog $Writer "Copy saved to $folder"
    try {
        $removed = @(Remove-DeploySnapshots -Root $Root -WorkspaceId ([string]$Target.id) -Keep $script:DeploySnapshotKeep)
        if ($removed.Count -gt 0) { Add-RebindLog $Writer "Removed $($removed.Count) older copy folder(s); the newest $($script:DeploySnapshotKeep) copies of each item are kept." }
    } catch {
        Add-RebindLog $Writer "WARNING: older copies could not be cleaned up: $(Get-RebindSafeText $_.Exception.Message 300)"
    }
    return [ordered]@{
        path = $folder; skipped = $false; reason = ""
        items = @($saved | ForEach-Object { [ordered]@{ type = $_.type; name = $_.name; files = $_.fileCount } })
    }
}

function Remove-DeploySnapshots {
    # Retention: keeps the newest $Keep copies of each item (by its ID in the service).
    # A folder is deleted only when every item in it has at least $Keep newer copies.
    # Only folders of the given workspace with a readable snapshot.json are considered.
    # Returns the deleted folder paths.
    param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][string]$WorkspaceId, [int]$Keep = 5)

    if (-not [System.IO.Directory]::Exists($Root)) { return @() }
    $entries = New-Object System.Collections.ArrayList
    foreach ($directory in [System.IO.Directory]::GetDirectories($Root)) {
        $manifestPath = [System.IO.Path]::Combine($directory, "snapshot.json")
        if (-not [System.IO.File]::Exists($manifestPath)) { continue }
        try { $manifest = ConvertFrom-Json -InputObject (Read-RebindSharedText -Path $manifestPath) -ErrorAction Stop } catch { continue }
        if ([string]$manifest.target.id -ne $WorkspaceId) { continue }
        $ids = @($manifest.items | ForEach-Object { ([string]$_.id).ToLowerInvariant() } | Where-Object { $_ })
        if ($ids.Count -eq 0) { continue }
        [void]$entries.Add([pscustomobject]@{ Path = $directory; SavedAt = [string]$manifest.savedAt; Ids = $ids })
    }
    $ordered = @($entries | Sort-Object -Property @{ Expression = "SavedAt"; Descending = $true }, @{ Expression = "Path"; Descending = $true })
    $seen = @{}
    $removable = New-Object System.Collections.ArrayList
    foreach ($entry in $ordered) {
        $allOld = $true
        foreach ($id in $entry.Ids) {
            $count = if ($seen.ContainsKey($id)) { $seen[$id] } else { 0 }
            if ($count -lt $Keep) { $allOld = $false }
            $seen[$id] = $count + 1
        }
        if ($allOld) { [void]$removable.Add($entry.Path) }
    }
    foreach ($path in $removable) { Remove-PbipFolder $path }
    return @($removable)
}

# ============================================================
# Server side
# ============================================================
function New-DeployWorkerStartInfo {
    # The plan (paths, hashes and IDs; no secret) travels in a payload file, because a
    # project's file list is too long for a command line. The token travels only in the
    # child's environment.
    param(
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$PayloadPath,
        [Parameter(Mandatory = $true)][hashtable]$Paths,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][long]$ExpiresOn
    )

    $arguments = @(
        "-NoProfile"
        "-ExecutionPolicy Bypass"
        "-WindowStyle Hidden"
        "-File $(ConvertTo-RebindProcessArgument $Paths.RunnerPath)"
        "-OperationId $OperationId"
        "-PayloadPath $(ConvertTo-RebindProcessArgument $PayloadPath)"
        "-StatusFile $(ConvertTo-RebindProcessArgument $Paths.StatusFile)"
        "-LockFile $(ConvertTo-RebindProcessArgument $Paths.LockFile)"
    )
    if ($Paths.ErrorLogPath) { $arguments += "-ErrorLogPath $(ConvertTo-RebindProcessArgument $Paths.ErrorLogPath)" }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = $arguments -join " "
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables["POWERBI_DEPLOY_FABRIC_TOKEN"] = $Token
    $psi.EnvironmentVariables["POWERBI_DEPLOY_FABRIC_TOKEN_EXPIRES"] = [string]$ExpiresOn
    return $psi
}

function Test-DeployRunRequest {
    # Checks a run request against the plan the server stored at Prepare.
    param([AllowNull()][object]$Body, [AllowNull()][object]$Stored)

    if ($null -eq $Body -or $Body -isnot [System.Management.Automation.PSCustomObject]) { return "The request must be a JSON object." }
    $planId = ([string](Get-DeployPropertyValue $Body "planId")).Trim()
    if (-not $planId) { return "Prepare the deployment and review the plan first." }
    if ($null -eq $Stored) { return "No prepared plan is waiting. Prepare again." }
    if ($planId -ne [string]$Stored.PlanId) { return "The plan you reviewed is no longer the current one. Prepare again." }
    if (((Get-Date) - $Stored.CreatedAt) -gt [TimeSpan]::FromMinutes(60)) { return "The plan is more than an hour old. Prepare again." }
    if (@($Stored.Plan.blockers).Count -gt 0) { return "The plan has problems to resolve first: $(@($Stored.Plan.blockers)[0])" }
    return ""
}

function Start-DeployOperation {
    # Starts the worker for a stored plan and waits until it owns the status. Returns
    # StatusCode and Body. A refused request changes nothing.
    param(
        [Parameter(Mandatory = $true)][object]$Stored,
        [Parameter(Mandatory = $true)][bool]$CheckOnly,
        [Parameter(Mandatory = $true)][string]$PythonPath,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][long]$ExpiresOn,
        [Parameter(Mandatory = $true)][hashtable]$Paths,
        [bool]$Snapshot = $true,
        [int]$TimeoutSeconds = 30
    )

    if (Test-RebindLockHeld -Path $Paths.LockFile) {
        return @{ StatusCode = 409; Body = @{ ok = $false; error = "A deployment is already running" } }
    }
    $plan = $Stored.Plan
    $payload = @{
        PlanId = [string]$Stored.PlanId
        Root = [string]$plan.root
        Target = @{ id = [string]$plan.target.id; name = [string]$plan.target.name }
        ItemTypes = @($plan.itemTypes)
        Items = @($plan.items | ForEach-Object { @{ type = $_.type; name = $_.name; folder = $_.folder; selected = $_.selected; action = $_.action; existingId = $_.existingId } })
        Manifest = @($Stored.Manifest | ForEach-Object { @{ path = $_.path; hash = $_.hash } })
        Replacements = @($plan.replacements | ForEach-Object { @{ kind = $_.kind; label = $_.label; from = $_.from; to = $_.to } })
        PythonPath = $PythonPath
        CheckOnly = $CheckOnly
        Snapshot = $Snapshot
        SnapshotRoot = [string]$Paths.SnapshotRoot
    }
    $operationId = [Guid]::NewGuid().ToString("N")
    $payloadDir = if ($Paths.PayloadDir) { [string]$Paths.PayloadDir } else { [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "PowerBIControlPanel-deploy") }
    [System.IO.Directory]::CreateDirectory($payloadDir) | Out-Null
    $payloadPath = [System.IO.Path]::Combine($payloadDir, "$operationId.payload.json")
    Write-RebindJsonAtomic -Path $payloadPath -Json (ConvertTo-Json -InputObject $payload -Depth 12 -Compress)
    $psi = New-DeployWorkerStartInfo -OperationId $operationId -PayloadPath $payloadPath -Paths $Paths -Token $Token -ExpiresOn $ExpiresOn
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
    } catch {
        try { [System.IO.File]::Delete($payloadPath) } catch { }
        return @{ StatusCode = 500; Body = @{ ok = $false; error = "The Deploy worker could not be started: $(Get-RebindSafeText $_.Exception.Message 200)" } }
    } finally {
        $psi.EnvironmentVariables.Remove("POWERBI_DEPLOY_FABRIC_TOKEN")
    }
    $wait = Wait-RebindWorkerOwnership -StatusFile $Paths.StatusFile -OperationId $operationId -Process $process -TimeoutSeconds $TimeoutSeconds
    if ($wait.Result -ne "Owned") { try { [System.IO.File]::Delete($payloadPath) } catch { } }
    switch ($wait.Result) {
        "Owned" { return @{ StatusCode = 200; Body = @{ ok = $true; operationId = $operationId } } }
        "Busy" { return @{ StatusCode = 409; Body = @{ ok = $false; error = "A deployment is already running" } } }
        "Exited" { return @{ StatusCode = 500; Body = @{ ok = $false; error = "The Deploy worker stopped before it started (exit code $($wait.ExitCode)). See logs\deploy-worker-errors.log." } } }
        default { return @{ StatusCode = 504; Body = @{ ok = $false; operationId = $operationId; error = "The Deploy worker did not report within $TimeoutSeconds seconds. Check the Deploy status before starting again." } } }
    }
}

function Initialize-DeployStatus {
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
            Set-DeployInterruptedState -StatusFile $Paths.StatusFile -State $status.State
            return "Interrupted"
        }
        return "Kept"
    } finally {
        $lock.Dispose()
    }
}

function Set-DeployInterruptedState {
    param([Parameter(Mandatory = $true)][string]$StatusFile, [Parameter(Mandatory = $true)][object]$State)

    Set-RebindStateValue $State "running" $false
    Set-RebindStateValue $State "phase" "failed"
    Set-RebindStateValue $State "interrupted" $true
    Set-RebindStateValue $State "error" "The Deploy worker stopped before it finished. Items published before it stopped stay published; check the target workspace."
    Write-RebindJsonAtomic -Path $StatusFile -Value $State
}

function Get-DeployStatusResponse {
    # Status for the page. A record marked running whose worker is gone is converted to
    # "interrupted" once, under the lock.
    param([Parameter(Mandatory = $true)][hashtable]$Paths)

    $status = Read-RebindStatus -Path $Paths.StatusFile
    if (-not $status.Exists) { return @{ StatusCode = 200; Body = @{ operationId = ""; phase = "idle"; running = $false; error = ""; logs = @() } } }
    if (-not $status.Readable) { return @{ StatusCode = 503; Body = @{ ok = $false; phase = "unknown"; error = "The Deploy status could not be read" } } }
    $state = $status.State
    if ($state.running -eq $true) {
        $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId "status" -Kind "server"
        if ($null -ne $lock) {
            try {
                $again = Read-RebindStatus -Path $Paths.StatusFile
                if ($again.Readable -and $again.State -and $again.State.running -eq $true -and [string]$again.State.operationId -eq [string]$state.operationId) {
                    Set-DeployInterruptedState -StatusFile $Paths.StatusFile -State $again.State
                }
                if ($again.Readable -and $again.State) { $state = $again.State }
            } finally {
                $lock.Dispose()
            }
        }
    }
    return @{ StatusCode = 200; Body = $state }
}
