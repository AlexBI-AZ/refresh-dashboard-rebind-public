# Offline tests for parallel refresh runs in server.ps1: run IDs, run names, conflict keys,
# liveness, the effective status, conflicts, pruning, the run list and startup with the old
# server's single-run files. The functions are taken from server.ps1 by name and run in a
# sandbox under %TEMP% whose path holds a space. Nothing signs in or calls the service.
# Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File _refresh-runs-tests.ps1
$ErrorActionPreference = "Stop"

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$serverSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "server.ps1"))
$tokens = $null
$errors = $null
$serverAst = [System.Management.Automation.Language.Parser]::ParseInput($serverSource, [ref]$tokens, [ref]$errors)
Assert ($errors.Count -eq 0) "server.ps1 must parse"
$functionNames = @(
    "ConvertTo-JsonArray", "Get-NormalizedRecipients", "Get-RefreshBaselineRunsBack", "Get-RefreshRequest", "Test-RefreshWorkerAlive",
    "New-RefreshRunId", "Test-RefreshRunId", "Get-RefreshRunName", "Get-RefreshRequestKeys",
    "Read-RefreshRunJson", "Write-RefreshRunJson", "Test-RefreshRunLive", "Get-RefreshRunFileStamp",
    "Get-RefreshRunStatus", "ConvertTo-RefreshRunListEntry", "Get-RefreshRuns", "Find-RefreshRunConflicts",
    "Get-RefreshConflictMessage", "Remove-OldRefreshRuns", "Initialize-RefreshRuns"
)
foreach ($functionName in $functionNames) {
    $functionAst = $serverAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
    }, $true)
    Assert ($null -ne $functionAst) "Missing $functionName in server.ps1"
    Invoke-Expression $functionAst.Extent.Text
}
. (Join-Path $PSScriptRoot "_refresh-contract.ps1")
$checks = 0

$ws = "00000000-0000-0000-0000-000000000101"
$otherWs = "00000000-0000-0000-0000-000000000102"
$d1 = "00000000-0000-0000-0000-000000000201"
$d2 = "00000000-0000-0000-0000-000000000202"
$d3 = "00000000-0000-0000-0000-000000000203"
$mx = "00000000-0000-0000-0000-000000000301"
$my = "00000000-0000-0000-0000-000000000302"
$runA = "20261124-210123-1a2b3c4d"
# "Prodazhi" in Cyrillic, built from code points so this file stays ASCII.
$cyrillic = -join ([char[]](0x041F, 0x0440, 0x043E, 0x0434, 0x0430, 0x0436, 0x0438, 0x0020, 0x0418))
$workerStopped = "The refresh worker stopped before the run finished. See refresh-runs\{0}\errors.log."
$legacyWarning = "A refresh started before the update is still running; it is not shown in the panel. Restart the panel after it ends."

$self = Get-Process -Id $PID
$selfStart = $self.StartTime.ToString("o")
$child = [System.Diagnostics.Process]::Start((New-Object System.Diagnostics.ProcessStartInfo -Property @{ FileName = "cmd.exe"; Arguments = "/c exit 0"; UseShellExecute = $false; CreateNoWindow = $true }))
Assert ($child.WaitForExit(30000)) "The short-lived child should exit"
$childPid = $child.Id
$childStart = $child.StartTime.ToString("o")

function New-TestDetail {
    param([string]$Id, [string]$WorkspaceId, [string]$Name, [string]$WorkspaceName = "Contoso DEV", [string]$Status = "Pending")
    return [ordered]@{ id = $Id; workspaceId = $WorkspaceId; name = $Name; workspaceName = $WorkspaceName; status = $Status; error = "" }
}

function New-TestStatus {
    param([bool]$Running = $true, [string]$Result = "Running", [object[]]$Dataflows = @(), [object[]]$Models = @(), [string]$StartTime = (Get-Date).ToString("o"), [string]$ErrorText = "")
    return [ordered]@{
        running = $Running; result = $Result; startTime = $StartTime; endTime = ""; durationSeconds = 0; logs = @()
        dataflowStatus = "Pending"; datasetStatus = "Pending"; dataflowDetails = @($Dataflows); semanticModelDetails = @($Models)
        emailStatus = "Skipped"; emailWarning = ""; error = $ErrorText
    }
}

function Write-TestStatus {
    # As the runner writes it: compressed JSON, UTF-8 with a BOM.
    param([string]$Folder, [object]$Status)
    [System.IO.File]::WriteAllText((Join-Path $Folder "status.json"), ($Status | ConvertTo-Json -Depth 10 -Compress), (New-Object System.Text.UTF8Encoding $true))
}

function New-TestRun {
    param(
        [string]$RunsDir, [string]$Id, [string]$Name = "Run", [AllowNull()]$ProcessId, [string]$StartTime = "",
        [string[]]$DataflowKeys = @(), [string[]]$ModelKeys = @(), [AllowNull()][object]$Status, [switch]$NoRecord
    )
    $folder = Join-Path $RunsDir $Id
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    if (-not $NoRecord) {
        Write-RefreshRunJson -Path (Join-Path $folder "worker.json") -Value ([ordered]@{
            id = $Id; name = $Name; createdAt = (Get-Date).ToString("o"); pid = $ProcessId; startTime = $StartTime
            dataflowKeys = @($DataflowKeys); modelKeys = @($ModelKeys)
        })
    }
    if ($null -ne $Status) { Write-TestStatus $folder $Status }
    return $folder
}

$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("refresh runs tests " + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $sandbox | Out-Null
try {
    # 1. Run IDs: unique, in the pattern, and nothing else passes the check.
    $seen = @{}
    for ($i = 0; $i -lt 1000; $i++) {
        $id = New-RefreshRunId
        Assert ($id -cmatch '^\d{8}-\d{6}-[0-9a-f]{8}$') "A new run ID should match the pattern: $id"
        Assert (Test-RefreshRunId $id) "A new run ID should pass the check: $id"
        $seen[$id] = $true
    }
    Assert ($seen.Count -eq 1000) "1000 new run IDs should be unique"
    foreach ($bad in @("legacy", "..\x", "..", "20261124-210123-1A2B3C4D", "20261124-210123-1a2b3c4d\..", "..\20261124-210123-1a2b3c4d", "20261124-210123-1a2b3c4d`n", " 20261124-210123-1a2b3c4d", "", $null)) {
        Assert (-not (Test-RefreshRunId $bad)) "Test-RefreshRunId should reject '$bad'"
    }
    $checks++

    # 2. Run names.
    Assert ((Get-RefreshRunName "  Sales nightly  ") -eq "Sales nightly") "A run name is trimmed"
    Assert ((Get-RefreshRunName ("Sales" + [char]7 + "`t" + "night" + [char]0x1b + "ly`r`n")) -eq "Salesnightly") "Control characters are removed"
    Assert ((Get-RefreshRunName ("x" * 500)).Length -eq 80) "A run name has at most 80 characters"
    foreach ($empty in @("", "   ", [string][char]7, $null)) { Assert ((Get-RefreshRunName $empty) -eq "Refresh run") "An empty run name becomes 'Refresh run'" }
    Assert ((Get-RefreshRunName '<img src=x> "q"') -eq '<img src=x> "q"') "Markup stays text here; the page escapes it"
    Assert ((Get-RefreshRunName $cyrillic) -eq $cyrillic) "A Cyrillic run name is kept"
    $checks++

    # 3. Conflict keys from a checked request: lower case, dataflows in both forms.
    $request = Get-RefreshRequest ([pscustomobject]@{
        WorkspaceId = $ws.ToUpperInvariant()
        DataflowIds = @($d1.ToUpperInvariant(), $d2)
        Dataflows = @([pscustomobject]@{ WorkspaceId = $otherWs; DataflowId = $d3.ToUpperInvariant() })
        SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $mx.ToUpperInvariant() }, [pscustomobject]@{ WorkspaceId = $otherWs.ToUpperInvariant(); DatasetId = $my })
    })
    Assert $request.Ok "The key test request should be valid"
    $keys = Get-RefreshRequestKeys $request
    Assert ((@($keys.Dataflows) -join ";") -ceq "$ws|$d1;$ws|$d2;$otherWs|$d3") "Dataflow keys: $(@($keys.Dataflows) -join ';')"
    Assert ((@($keys.Models) -join ";") -ceq "$ws|$mx;$otherWs|$my") "Model keys: $(@($keys.Models) -join ';')"
    $modelOnly = Get-RefreshRequestKeys (Get-RefreshRequest ([pscustomobject]@{ SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $my }) }))
    Assert (@($modelOnly.Dataflows).Count -eq 0 -and @($modelOnly.Models).Count -eq 1) "A model-only request has no dataflow keys"
    $checks++

    # 4. Liveness.
    $liveDir = Join-Path $sandbox "live runs"
    $selfRun = New-TestRun $liveDir "20261124-100000-00000001" -ProcessId $PID -StartTime $selfStart
    Assert (Test-RefreshRunLive -RunFolder $selfRun) "A record of a running process is live"
    $deadRun = New-TestRun $liveDir "20261124-100000-00000002" -ProcessId $childPid -StartTime $childStart
    Assert (-not (Test-RefreshRunLive -RunFolder $deadRun)) "A record of an exited child is not live"
    $reusedRun = New-TestRun $liveDir "20261124-100000-00000003" -ProcessId $PID -StartTime "2000-01-01T00:00:00.0000000+00:00"
    Assert (-not (Test-RefreshRunLive -RunFolder $reusedRun)) "A reused process ID with another start time is not live"
    $noPidRun = New-TestRun $liveDir "20261124-100000-00000004" -ProcessId $null
    Assert (-not (Test-RefreshRunLive -RunFolder $noPidRun)) "A record without pid is not live"
    $noRecordRun = New-TestRun $liveDir "20261124-100000-00000005" -NoRecord
    Assert (-not (Test-RefreshRunLive -RunFolder $noRecordRun)) "A missing record is not live"
    $brokenRun = New-TestRun $liveDir "20261124-100000-00000006" -NoRecord
    [System.IO.File]::WriteAllText((Join-Path $brokenRun "worker.json"), '{"pid": 1')
    Assert (-not (Test-RefreshRunLive -RunFolder $brokenRun)) "An unreadable record is not live"
    # Test-RefreshWorkerAlive reads the record as ANSI and counts an unreadable one as alive,
    # so a Cyrillic run name must not make a dead run look live.
    $cyrillicRun = New-TestRun $liveDir "20261124-100000-00000007" -Name $cyrillic -ProcessId $childPid -StartTime $childStart
    $recordBytes = [System.IO.File]::ReadAllBytes((Join-Path $cyrillicRun "worker.json"))
    Assert (@($recordBytes | Where-Object { $_ -gt 0x7F }).Count -eq 0) "The run record is written as ASCII"
    Assert (-not ($recordBytes.Length -ge 3 -and $recordBytes[0] -eq 0xEF -and $recordBytes[1] -eq 0xBB)) "The run record has no BOM"
    Assert ((Read-RefreshRunJson (Join-Path $cyrillicRun "worker.json")).name -eq $cyrillic) "The run record keeps a Cyrillic name"
    Assert (-not (Test-RefreshRunLive -RunFolder $cyrillicRun)) "A dead run with a Cyrillic name is not live"
    $checks++

    # 5. Effective status: computed on read, never written.
    $effectDir = Join-Path $sandbox "effective"
    $deadRunning = New-TestRun $effectDir "20261124-110000-0000000a" -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus)
    $statusBefore = [System.IO.File]::ReadAllBytes((Join-Path $deadRunning "status.json"))
    $recordBefore = [System.IO.File]::ReadAllBytes((Join-Path $deadRunning "worker.json"))
    $effective = Get-RefreshRunStatus -RunFolder $deadRunning -Cache @{}
    Assert ($effective.running -eq $false -and $effective.result -eq "Failed") "A running status with a dead worker reads as failed"
    Assert ($effective.error -eq ($workerStopped -f "20261124-110000-0000000a")) "The worker-stopped text names the run's errors.log: $($effective.error)"
    Assert ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $deadRunning "status.json"))) -eq [Convert]::ToBase64String($statusBefore)) "Reading the status does not change status.json"
    Assert ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $deadRunning "worker.json"))) -eq [Convert]::ToBase64String($recordBefore)) "Reading the status does not change worker.json"
    Assert (@(Get-ChildItem -LiteralPath $deadRunning).Count -eq 2) "Reading the status adds no file"
    $deadDone = New-TestRun $effectDir "20261124-110000-0000000b" -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus -Running $false -Result "Succeeded")
    $doneEffective = Get-RefreshRunStatus -RunFolder $deadDone -Cache @{}
    Assert ($doneEffective.result -eq "Succeeded" -and -not $doneEffective.error) "A finished run with a dead worker stays Succeeded"
    $deadLate = New-TestRun $effectDir "20261124-110000-0000000c" -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus -Running $true -Result "Succeeded")
    $lateEffective = Get-RefreshRunStatus -RunFolder $deadLate -Cache @{}
    Assert ($lateEffective.running -eq $false -and $lateEffective.result -eq "Succeeded") "A final result is kept when the worker is gone"
    $liveRunning = New-TestRun $effectDir "20261124-110000-0000000d" -ProcessId $PID -StartTime $selfStart -Status (New-TestStatus)
    $liveEffective = Get-RefreshRunStatus -RunFolder $liveRunning -Cache @{}
    Assert ($liveEffective.running -eq $true -and $liveEffective.result -eq "Running" -and -not $liveEffective.error) "A live run's status passes through"
    Assert (@($liveEffective.PSObject.Properties.Name | Where-Object { $RefreshStatusFields -notcontains $_ }).Count -eq 0) "The effective status adds no field"
    $checks++

    # 6. Conflicts (worked example 4.4).
    $conflictDir = Join-Path $sandbox "conflicts"
    $startedLocal = (Get-Date).Date.AddHours(21).AddMinutes(1).AddSeconds(23)
    $statusA = New-TestStatus -StartTime $startedLocal.ToString("o") -Dataflows @(
        (New-TestDetail $d1 $ws "Sales Staging" -Status "Succeeded"), (New-TestDetail $d2 $ws "Shared Calendar" -Status "Running")
    ) -Models @((New-TestDetail $mx $ws "Sales Dashboard"))
    $folderA = New-TestRun $conflictDir $runA -Name "Sales nightly" -ProcessId $PID -StartTime $selfStart -DataflowKeys @("$ws|$d1", "$ws|$d2") -ModelKeys @("$ws|$mx") -Status $statusA
    $requestB = Get-RefreshRequest ([pscustomobject]@{ WorkspaceId = $ws; DataflowIds = @($d2); SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $my }) })
    $conflicts = @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestB) -RunsDir $conflictDir -Cache @{})
    Assert ($conflicts.Count -eq 1) "Run B conflicts with run A"
    $expected = "Not started. Dataflow 'Shared Calendar' is already in the active run 'Sales nightly' (started 21:01:23). Wait for that run to finish, or remove the shared items from this run."
    $message = Get-RefreshConflictMessage $conflicts
    Assert ($message -ceq $expected) "Conflict message: $message"
    $requestBX = Get-RefreshRequest ([pscustomobject]@{ WorkspaceId = $ws; DataflowIds = @($d2); SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $my }, [pscustomobject]@{ WorkspaceId = $ws; DatasetId = $mx }) })
    $message = Get-RefreshConflictMessage @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestBX) -RunsDir $conflictDir -Cache @{})
    Assert ($message -ceq "Not started. Dataflow 'Shared Calendar' and semantic model 'Sales Dashboard' are already in the active run 'Sales nightly' (started 21:01:23). Wait for that run to finish, or remove the shared items from this run.") "Two items: $message"
    $requestModelX = Get-RefreshRequest ([pscustomobject]@{ SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $mx }) })
    $message = Get-RefreshConflictMessage @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestModelX) -RunsDir $conflictDir -Cache @{})
    Assert ($message.StartsWith("Not started. Semantic model 'Sales Dashboard' is already in")) "A model alone: $message"
    $requestFree = Get-RefreshRequest ([pscustomobject]@{ WorkspaceId = $ws; DataflowIds = @($d3); SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $my }) })
    Assert (@(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestFree) -RunsDir $conflictDir -Cache @{}).Count -eq 0) "D3 and Y start while A runs"
    $requestOtherWs = Get-RefreshRequest ([pscustomobject]@{ Dataflows = @([pscustomobject]@{ WorkspaceId = $otherWs; DataflowId = $d2 }); SemanticModels = @([pscustomobject]@{ WorkspaceId = $ws; DatasetId = $my }) })
    Assert (@(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestOtherWs) -RunsDir $conflictDir -Cache @{}).Count -eq 0) "The same dataflow ID in another workspace does not conflict"
    # Before the runner has resolved names, the label is the ID.
    Write-TestStatus $folderA (New-TestStatus -StartTime $startedLocal.ToString("o"))
    $message = Get-RefreshConflictMessage @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestB) -RunsDir $conflictDir -Cache @{})
    Assert ($message.StartsWith("Not started. Dataflow '$d2' is already in the active run 'Sales nightly'")) "Without details the label is the ID: $message"
    # Half a status file and nothing cached: the live run still blocks, named by IDs.
    [System.IO.File]::WriteAllText((Join-Path $folderA "status.json"), '{"running":true,"result":"Runn')
    $halfConflicts = @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestB) -RunsDir $conflictDir -Cache @{})
    Assert ($halfConflicts.Count -eq 1) "A live run with a half-written status still conflicts"
    Assert ((Get-RefreshConflictMessage $halfConflicts).StartsWith("Not started. Dataflow '$d2' is already in the active run 'Sales nightly' (started ")) "Without a readable status the label is the ID"
    Write-TestStatus $folderA $statusA
    # A second live run that holds model Y: two sentences and the plural closing sentence.
    $statusF = New-TestStatus -StartTime $startedLocal.AddMinutes(5).ToString("o") -Models @((New-TestDetail $my $ws "Finance Dashboard"))
    New-TestRun $conflictDir "20261124-210623-5e6f7a8b" -Name "Finance" -ProcessId $PID -StartTime $selfStart -ModelKeys @("$ws|$my") -Status $statusF | Out-Null
    $message = Get-RefreshConflictMessage @(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestB) -RunsDir $conflictDir -Cache @{})
    Assert ($message -ceq "Not started. Semantic model 'Finance Dashboard' is already in the active run 'Finance' (started 21:06:23). Dataflow 'Shared Calendar' is already in the active run 'Sales nightly' (started 21:01:23). Wait for those runs to finish, or remove the shared items from this run.") "Two runs: $message"
    # Finished runs never conflict, whatever their keys.
    $finishedDir = Join-Path $sandbox "finished conflicts"
    New-TestRun $finishedDir $runA -Name "Sales nightly" -ProcessId $childPid -StartTime $childStart -DataflowKeys @("$ws|$d1", "$ws|$d2") -ModelKeys @("$ws|$mx") -Status $statusA | Out-Null
    Assert (@(Find-RefreshRunConflicts -RequestKeys (Get-RefreshRequestKeys $requestBX) -RunsDir $finishedDir -Cache @{}).Count -eq 0) "A finished run with the same keys does not conflict"
    $checks++

    # 7. Pruning (worked example 4.5).
    $pruneDir = Join-Path $sandbox "prune"
    $finishedIds = @(1..23 | ForEach-Object { "20261124-11{0:d2}00-{1:x8}" -f $_, $_ })
    foreach ($id in $finishedIds) { New-TestRun $pruneDir $id -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus -Running $false -Result "Succeeded") | Out-Null }
    $l1 = "20261124-100000-0000aaaa"
    $l2 = "20261124-120000-0000bbbb"
    foreach ($id in @($l1, $l2)) { New-TestRun $pruneDir $id -ProcessId $PID -StartTime $selfStart -Status (New-TestStatus) | Out-Null }
    New-Item -ItemType Directory -Path (Join-Path $pruneDir "notes") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $pruneDir "notes\keep.txt"), "not a run")
    $removed = @(Remove-OldRefreshRuns -RunsDir $pruneDir -KeepFinished 20)
    Assert ((($removed | Sort-Object) -join ",") -eq (($finishedIds[0..2]) -join ",")) "Exactly F01 to F03 are deleted: $($removed -join ',')"
    $left = @(Get-ChildItem -LiteralPath $pruneDir -Directory | ForEach-Object { $_.Name } | Sort-Object)
    $expectedLeft = @(@($finishedIds[3..22]) + @($l1, $l2, "notes") | Sort-Object)
    Assert (($left -join ",") -eq ($expectedLeft -join ",")) "20 finished, 2 live and notes remain"
    Assert (Test-Path -LiteralPath (Join-Path $pruneDir "notes\keep.txt")) "A folder that is not a run is never touched"
    # A file in use: the folder is skipped without an error and removed at the next prune.
    $lockDir = Join-Path $sandbox "prune locked"
    $lockIds = @(1..21 | ForEach-Object { "20261124-13{0:d2}00-{1:x8}" -f $_, $_ })
    foreach ($id in $lockIds) { New-TestRun $lockDir $id -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus -Running $false -Result "Failed") | Out-Null }
    $lockedPath = Join-Path (Join-Path $lockDir $lockIds[0]) "errors.log"
    [System.IO.File]::WriteAllText($lockedPath, "stop reason")
    $lock = [System.IO.File]::Open($lockedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try {
        $removedLocked = @(Remove-OldRefreshRuns -RunsDir $lockDir -KeepFinished 20)
        Assert ($removedLocked.Count -eq 0) "A folder with a file in use is skipped"
        $keptFiles = @(Get-ChildItem -LiteralPath (Join-Path $lockDir $lockIds[0]) | ForEach-Object { $_.Name } | Sort-Object) -join ","
        Assert ($keptFiles -eq "errors.log,status.json,worker.json") "The skipped folder keeps all its files: $keptFiles"
    } finally { $lock.Close() }
    # A leftover of an earlier prune (renamed, then not deleted) is removed; other names stay.
    New-Item -ItemType Directory -Path (Join-Path $lockDir "_removing-20261124-120000-00000099") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $lockDir "_removing-20261124-120000-00000099\status.json"), "{}")
    New-Item -ItemType Directory -Path (Join-Path $lockDir "_removing-notes") | Out-Null
    $removedLater = @(Remove-OldRefreshRuns -RunsDir $lockDir -KeepFinished 20)
    Assert (($removedLater -join ",") -eq $lockIds[0]) "The skipped folder is removed at the next prune"
    Assert (-not (Test-Path -LiteralPath (Join-Path $lockDir $lockIds[0])) -and -not (Test-Path -LiteralPath (Join-Path $lockDir "_removing-$($lockIds[0])"))) "The removed folder is gone, renamed copy included"
    Assert (-not (Test-Path -LiteralPath (Join-Path $lockDir "_removing-20261124-120000-00000099"))) "A leftover of an earlier prune is removed"
    Assert (Test-Path -LiteralPath (Join-Path $lockDir "_removing-notes")) "A folder that only looks like a leftover stays"
    Assert (@(Remove-OldRefreshRuns -RunsDir (Join-Path $sandbox "no such folder")).Count -eq 0) "A missing runs folder prunes nothing"
    $checks++

    # 8. The run list.
    $listDir = Join-Path $sandbox "list"
    $listStatus = New-TestStatus -Dataflows @((New-TestDetail $d1 $ws "Sales Staging"), (New-TestDetail $d2 $ws "Shared Calendar")) -Models @((New-TestDetail $mx $ws "Sales Dashboard"))
    $listA = New-TestRun $listDir "20261124-140000-0000000a" -Name "Sales nightly" -ProcessId $PID -StartTime $selfStart -DataflowKeys @("$ws|$d1", "$ws|$d2") -ModelKeys @("$ws|$mx") -Status $listStatus
    New-TestRun $listDir "20261124-140100-0000000b" -Name "Keys only" -ProcessId $PID -StartTime $selfStart -DataflowKeys @("$ws|$d1", "$ws|$d2") -ModelKeys @("$ws|$mx", "$ws|$my", "$otherWs|$my") -Status (New-TestStatus) | Out-Null
    $cyrillicStatus = New-TestStatus -Running $false -Result "Succeeded" -Models @((New-TestDetail $my $ws $cyrillic -WorkspaceName $cyrillic))
    New-TestRun $listDir "20261124-140200-0000000c" -Name $cyrillic -ProcessId $childPid -StartTime $childStart -ModelKeys @("$ws|$my") -Status $cyrillicStatus | Out-Null
    New-TestRun $listDir "20261124-140300-0000000d" -NoRecord -Status (New-TestStatus) | Out-Null
    New-TestRun $listDir "20261124-140400-0000000e" -NoRecord | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $listDir "legacy") | Out-Null
    $cache = @{}
    $runs = @(Get-RefreshRuns -RunsDir $listDir -Cache $cache)
    Assert ((($runs | ForEach-Object { $_.id }) -join ",") -eq "20261124-140400-0000000e,20261124-140300-0000000d,20261124-140200-0000000c,20261124-140100-0000000b,20261124-140000-0000000a") "Runs are listed newest first, run IDs only"
    foreach ($run in $runs) {
        Assert ((@($run.Keys) -join ",") -eq ($RefreshRunListFields -join ",")) "A list entry has the contract fields: $(@($run.Keys) -join ',')"
        Assert ((@($run.status.Keys) -join ",") -eq ($RefreshRunListStatusFields -join ",")) "A list entry's status has the contract fields"
    }
    $entryA = $runs[4]
    Assert ($entryA.name -eq "Sales nightly" -and $entryA.live -eq $true) "Run A is live"
    Assert ($entryA.dataflowCount -eq 2 -and $entryA.modelCount -eq 1 -and $entryA.modelLabel -eq "Sales Dashboard - Contoso DEV") "Counts and label from the details"
    $entryKeys = $runs[3]
    Assert ($entryKeys.dataflowCount -eq 2 -and $entryKeys.modelCount -eq 3 -and $entryKeys.modelLabel -eq "$mx +2") "Counts from the keys when there are no details: $($entryKeys.modelLabel)"
    $single = ConvertTo-RefreshRunListEntry -RunId "20261124-140500-0000000f" -Record ([pscustomobject]@{ name = "One each"; dataflowKeys = @("$ws|$d1"); modelKeys = @("$ws|$my") }) -Status ([pscustomobject](New-TestStatus)) -Live $true
    Assert ($single.dataflowCount -eq 1 -and $single.modelCount -eq 1 -and $single.modelLabel -eq $my) "One key each, no details: $($single.dataflowCount), $($single.modelCount), '$($single.modelLabel)'"
    $entryCyrillic = $runs[2]
    Assert ($entryCyrillic.name -eq $cyrillic -and $entryCyrillic.modelLabel -eq "$cyrillic - $cyrillic") "Cyrillic names written with a BOM come back intact"
    Assert ($entryCyrillic.live -eq $false -and $entryCyrillic.status.result -eq "Succeeded") "A finished run is not live"
    Assert ($runs[1].name -eq "Unknown run" -and $runs[1].live -eq $false -and $runs[1].status.result -eq "Failed" -and $runs[1].status.error -eq ($workerStopped -f "20261124-140300-0000000d")) "A run without a record is an unknown, failed run"
    Assert ($runs[0].status.result -eq "Failed" -and $runs[0].status.error -eq "Run record missing") "A run without any file reads as 'Run record missing'"
    # Half a file keeps the cached entry; a changed write time refreshes it.
    $statusPath = Join-Path $listA "status.json"
    [System.IO.File]::WriteAllText($statusPath, '{"running":true,"result":"Runn')
    $half = @(Get-RefreshRuns -RunsDir $listDir -Cache $cache)[4]
    Assert ($half.status.result -eq "Running" -and $half.modelLabel -eq "Sales Dashboard - Contoso DEV") "A half-written status keeps the cached entry"
    Assert ((Get-RefreshRunStatus -RunFolder $listA -Cache $cache).result -eq "Running") "The status route also gets the cached copy"
    Assert ($null -eq (Get-RefreshRunStatus -RunFolder $listA -Cache @{})) "Without a cached copy a half-written status gives nothing"
    $listStatus.result = "Succeeded"
    $listStatus.running = $false
    Write-TestStatus $listA $listStatus
    (Get-Item -LiteralPath $statusPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(1)
    $fresh = @(Get-RefreshRuns -RunsDir $listDir -Cache $cache)[4]
    Assert ($fresh.status.result -eq "Succeeded" -and $fresh.status.running -eq $false) "A changed status file refreshes the entry"
    [System.IO.Directory]::Delete($listA, $true)
    Assert (@(Get-RefreshRuns -RunsDir $listDir -Cache $cache).Count -eq 4 -and -not $cache.ContainsKey("20261124-140000-0000000a")) "A deleted run leaves the list and the cache"
    Assert (@(Get-RefreshRuns -RunsDir (Join-Path $sandbox "no runs yet") -Cache @{}).Count -eq 0) "A missing runs folder lists nothing"
    $checks++

    # 9. Startup with the old server's single-run files (legacy files).
    $startDir = Join-Path $sandbox "startup"
    New-Item -ItemType Directory -Path $startDir | Out-Null
    $legacyStatus = Join-Path $startDir "refresh-status.json"
    $legacyWorker = Join-Path $startDir "refresh-worker.json"
    $startRuns = Join-Path $startDir "refresh-runs"
    function Write-Legacy {
        param([AllowNull()][object]$Status, [AllowNull()][object]$Record)
        Remove-Item -LiteralPath $legacyStatus, $legacyWorker -Force -ErrorAction SilentlyContinue
        if ($null -ne $Status) { [System.IO.File]::WriteAllText($legacyStatus, ($Status | ConvertTo-Json -Depth 10 -Compress), (New-Object System.Text.UTF8Encoding $true)) }
        if ($null -ne $Record) { $Record | ConvertTo-Json | Set-Content -LiteralPath $legacyWorker }
    }
    Write-Legacy (New-TestStatus) ([ordered]@{ pid = $PID; startTime = $selfStart })
    $statusBytes = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($legacyStatus))
    $workerBytes = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($legacyWorker))
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "LegacyRunLive" -and (@($startup.Warnings) -join "|") -ceq $legacyWarning -and @($startup.Notes).Count -eq 0) "A live legacy run gives the warning: $(@($startup.Warnings) -join '|')"
    Assert ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($legacyStatus)) -eq $statusBytes -and [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($legacyWorker)) -eq $workerBytes) "A live legacy run's files stay byte for byte"
    Assert (@(Get-RefreshRuns -RunsDir $startRuns -Cache @{}).Count -eq 0) "A live legacy run is not listed"
    Write-Legacy (New-TestStatus) ([ordered]@{ pid = $childPid; startTime = $childStart })
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "LegacyFilesRemoved" -and @($startup.Warnings).Count -eq 0 -and (@($startup.Notes) -join "|") -ceq "Removed the previous version's refresh status files (refresh-status.json, refresh-worker.json)." -and -not (Test-Path -LiteralPath $legacyStatus) -and -not (Test-Path -LiteralPath $legacyWorker)) "A dead legacy pair is deleted"
    Write-Legacy (New-TestStatus) $null
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "LegacyFilesRemoved" -and -not (Test-Path -LiteralPath $legacyStatus)) "A running legacy status without a record is deleted"
    Write-Legacy ([ordered]@{ running = $false; result = ""; logs = @(); dataflowStatus = ""; datasetStatus = ""; dataflowDetails = @(); semanticModelDetails = @(); emailStatus = ""; emailWarning = ""; error = "" }) $null
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "LegacyFilesRemoved" -and -not (Test-Path -LiteralPath $legacyStatus)) "The old idle object is deleted"
    [System.IO.File]::WriteAllText($legacyStatus, '{"running": tr')
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "LegacyFilesRemoved" -and -not (Test-Path -LiteralPath $legacyStatus)) "An unreadable legacy status is deleted"
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns
    Assert ($startup.Outcome -eq "NoLegacyRun" -and @($startup.Warnings).Count -eq 0 -and @($startup.Notes).Count -eq 0) "No legacy files, no console line"
    Assert (-not (Test-Path -LiteralPath $startRuns)) "Startup creates no run folder"
    # An old file that cannot be deleted is reported, not hidden; pruning reports its count.
    Write-Legacy ([ordered]@{ running = $false }) $null
    $held = [System.IO.File]::Open($legacyStatus, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
    try { $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $startRuns } finally { $held.Close() }
    Assert ($startup.Outcome -eq "LegacyFilesKept" -and (@($startup.Warnings) -join "|").StartsWith("Could not delete refresh-status.json of the previous version: ")) "A file that cannot be deleted gives a warning: $(@($startup.Warnings) -join '|')"
    Remove-Item -LiteralPath $legacyStatus -Force
    $pruneStart = Join-Path $startDir "prune runs"
    foreach ($n in 1..3) { New-TestRun $pruneStart ("20261124-15{0:d2}00-{1:x8}" -f $n, $n) -ProcessId $childPid -StartTime $childStart -Status (New-TestStatus -Running $false -Result "Succeeded") | Out-Null }
    $startup = Initialize-RefreshRuns -LegacyStatusFile $legacyStatus -LegacyWorkerFile $legacyWorker -RunsDir $pruneStart -KeepFinished 1
    Assert ($startup.Pruned -eq 2 -and (@($startup.Notes) -join "|") -ceq "Removed 2 old finished refresh run(s); the newest 1 are kept.") "Pruning at startup is reported: $(@($startup.Notes) -join '|')"
    $checks++
} finally {
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Refresh runs tests OK ($checks checks)"
