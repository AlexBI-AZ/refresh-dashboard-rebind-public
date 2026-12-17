# Offline tests for Compare (runtime\definition-compare.ps1 and the compare worker).
# Definitions are written to disposable folders in %TEMP%; Fabric and Power BI are an
# in-memory fake. Nothing signs in and nothing leaves this process.
#
# Run: powershell -ExecutionPolicy Bypass -File _compare-tests.ps1

$ErrorActionPreference = "Stop"
$script:checks = 0
function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAILED: $Message" }
    $script:checks++
}

. (Join-Path $PSScriptRoot "runtime\definition-compare.ps1")

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("compare-tests-" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($root) | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Files {
    # Writes a map of relative path -> text under a new folder. A value starting with the
    # marker "BOM:" is written with a UTF-8 BOM.
    param([string]$Folder, [hashtable]$Files)
    foreach ($path in $Files.Keys) {
        $full = Join-Path $Folder ($path.Replace('/', '\'))
        [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($full)) | Out-Null
        $text = [string]$Files[$path]
        $bytes = if ($text.StartsWith("BOM:")) { [byte[]](0xEF, 0xBB, 0xBF) + $utf8.GetBytes($text.Substring(4)) } else { $utf8.GetBytes($text) }
        [System.IO.File]::WriteAllBytes($full, $bytes)
    }
    return $Folder
}
function New-Side([string]$Name, [hashtable]$Files) { return Write-Files (Join-Path $root $Name) $Files }
function Find-Row($Section, [string]$Group, [string]$LabelLike) {
    $found = @($Section.groups | Where-Object { $_.name -eq $Group }) | Select-Object -First 1
    if ($null -eq $found) { return $null }
    return @(@($found.rows) + @($found.idsOnly) | Where-Object { $_.label -like $LabelLike }) | Select-Object -First 1
}
function Get-AllRows($Section) { return @($Section.groups | ForEach-Object { @($_.rows) + @($_.idsOnly) }) }

$G1 = "00000000-0000-0000-0000-00000000f001"
$G2 = "00000000-0000-0000-0000-00000000f002"

try {
    # ------------------------------------------------------------------ text helpers
    Assert ((ConvertTo-CompareNormalText ([string][char]0xFEFF + "a  `r`nb`t`rc ")) -ceq "a`nb`nc") "normalise removes BOM, CR and trailing blanks"
    Assert ((ConvertTo-CompareNormalText "  x  y") -ceq "  x  y") "normalise keeps inner and leading spaces"
    Assert ((ConvertTo-CompareCanonicalJson (ConvertFrom-PbipJson '{"b":1.0,"a":[1,2e0,"x"]}')) -ceq (ConvertTo-CompareCanonicalJson (ConvertFrom-PbipJson '{ "a" : [ 1.00, 2, "x" ], "b" : 1 }'))) "canonical JSON ignores key order, spacing and number spelling"
    Assert ((ConvertTo-CompareCanonicalJson (ConvertFrom-PbipJson '{"a":"1"}')) -cne (ConvertTo-CompareCanonicalJson (ConvertFrom-PbipJson '{"a":1}'))) "a string is not a number"
    Assert ((Get-CompareMasked "x $G1 y") -ceq "x <id> y") "GUIDs are masked"

    # ------------------------------------------------------------------ report
    $pagesA = '{"pageOrder":["p1","p2"],"activePageName":"p1"}'
    $visual = '{"$schema":"s","name":"v1","position":{"x":10,"y":20,"z":0,"width":300,"height":200},"visual":{"visualType":"clusteredBarChart","query":{"queryState":{"Category":{"projections":[{"field":{"Column":{"Entity":"Sales","Property":"Region"}}}]}}},"visualContainerObjects":{"title":[{"properties":{"text":{"expr":{"Literal":{"Value":"''Sales by region''"}}}}}]}}}'
    $visualReformatted = "BOM:{`r`n  ""visual"" : { ""query"":{""queryState"":{""Category"":{""projections"":[{""field"":{""Column"":{""Property"":""Region"",""Entity"":""Sales""}}}]}}}, ""visualContainerObjects"":{""title"":[{""properties"":{""text"":{""expr"":{""Literal"":{""Value"":""'Sales by region'""}}}}}]}, ""visualType"":""clusteredBarChart"" },`r`n  ""position"" : {""height"":200.0,""width"":300,""z"":0,""y"":20,""x"":10.0},`r`n  ""name"":""v1"", ""`$schema"":""s""`r`n}`r`n"
    $visualMoved = $visual.Replace('"x":10', '"x":50')
    $visualField = $visual.Replace('"Property":"Region"', '"Property":"Country"')
    $visualIds = '{"name":"v2","position":{"x":1},"visual":{"visualType":"card","query":{"q":"' + $G1 + '"}}}'
    $reportA = New-Side "repA" @{
        ".platform" = '{"config":{"logicalId":"' + $G1 + '"}}'
        "definition.pbir" = '{"version":"4.0","datasetReference":{"byConnection":{"connectionString":"semanticmodelid=' + $G1 + '"}}}'
        "definition/report.json" = '{"themeCollection":{"baseTheme":{"name":"CY24"}},"settings":{"a":true}}'
        "definition/pages/pages.json" = $pagesA
        "definition/pages/p1/page.json" = '{"name":"p1","displayName":"Overview","width":1280,"height":720}'
        "definition/pages/p1/visuals/v1/visual.json" = $visual
        "definition/pages/p1/visuals/v2/visual.json" = $visualIds
        "definition/pages/p1/visuals/v3/visual.json" = $visual.Replace('"name":"v1"', '"name":"v3"')
        "definition/pages/p1/visuals/v4/visual.json" = $visual.Replace('"name":"v1"', '"name":"v4"')
        "definition/pages/p2/page.json" = '{"name":"p2","displayName":"Old page","width":1280,"height":720}'
        "definition/pages/p2/visuals/a/visual.json" = '{"name":"a","visual":{"visualType":"card"}}'
        "definition/pages/p2/visuals/b/visual.json" = '{"name":"b","visual":{"visualType":"card"}}'
        "definition/bookmarks/bm1.bookmark.json" = '{"displayName":"Default view","explorationState":{"x":1}}'
        "StaticResources/RegisteredResources/logo.png" = "PNG-A"
    }
    $reportB = New-Side "repB" @{
        ".platform" = '{"config":{"logicalId":"' + $G2 + '"}}'
        "definition.pbir" = '{"datasetReference":{"byConnection":{"connectionString":"semanticmodelid=' + $G2 + '"}},"version":"4.0"}'
        "definition/report.json" = "{`r`n  ""settings"": {""a"": true},`r`n  ""themeCollection"": {""baseTheme"": {""name"": ""CY24""}}`r`n}"
        "definition/pages/pages.json" = '{"pageOrder":["p3","p1"],"activePageName":"p1"}'
        "definition/pages/p1/page.json" = '{"name":"p1","displayName":"Summary","width":1280,"height":720.0}'
        "definition/pages/p1/visuals/v1/visual.json" = $visualReformatted
        "definition/pages/p1/visuals/v2/visual.json" = $visualIds.Replace($G1, $G2)
        "definition/pages/p1/visuals/v3/visual.json" = $visualMoved.Replace('"name":"v1"', '"name":"v3"')
        "definition/pages/p1/visuals/v4/visual.json" = $visualField.Replace('"name":"v1"', '"name":"v4"')
        "definition/pages/p3/page.json" = '{"name":"p3","displayName":"New page","width":1280,"height":720}'
        "definition/pages/p3/visuals/c/visual.json" = '{"name":"c","visual":{"visualType":"card"}}'
        "definition/bookmarks/bm1.bookmark.json" = '{"displayName":"Default view","explorationState":{"x":2}}'
        "StaticResources/RegisteredResources/logo.png" = "PNG-B"
    }
    $report = Compare-ReportFolders $reportA $reportB
    $rows = Get-AllRows $report
    Assert ($null -eq (@($rows | Where-Object { $_.label -like "*(v1)" }) | Select-Object -First 1)) "a visual that differs only in formatting, BOM and CRLF is not listed"
    Assert ($null -eq (@($rows | Where-Object { $_.label -in @("Report definition", "Report settings") }) | Select-Object -First 1)) ".platform, datasetReference and reformatted report.json are not listed"
    $moved = Find-Row $report "Page 'Summary'" "*(v3)"
    Assert ($moved -and $moved.change -eq "Changed" -and (@($moved.what) -join ",") -eq "moved or resized") "a moved visual says only 'moved or resized'"
    Assert ($moved.label -eq "clusteredBarChart 'Sales by region' (v3)") "a visual is labelled by type and title (got $($moved.label))"
    $field = Find-Row $report "Page 'Summary'" "*(v4)"
    Assert ($field -and (@($field.what) -contains "fields") -and -not (@($field.what) -contains "moved or resized")) "a changed field says 'fields'"
    $ids = Find-Row $report "Page 'Summary'" "*(v2)"
    Assert ($ids -and $ids.idsOnly) "a visual that differs only in GUIDs is 'IDs only'"
    $summary = @($report.groups | Where-Object { $_.name -eq "Page 'Summary'" })[0]
    Assert (@($summary.idsOnly).Count -eq 1 -and @($summary.rows).Count -eq 3) "IDs-only rows are kept apart from real changes"
    $renamed = Find-Row $report "Page 'Summary'" "Page settings"
    Assert ($renamed -and (@($renamed.what) -join ",") -eq "name") "a renamed page is grouped under its new name and says 'name' (got $(@($renamed.what) -join ','))"
    $added = Find-Row $report "Page 'New page'" "Page settings"
    Assert ($added -and $added.change -eq "Only in B" -and (@($added.what) -join ",") -eq "whole page, 1 visuals") "a page only in B is one row with its visual count"
    $removed = Find-Row $report "Page 'Old page'" "Page settings"
    Assert ($removed -and $removed.change -eq "Only in A" -and (@($removed.what) -join ",") -eq "whole page, 2 visuals") "a page only in A is one row"
    Assert (@($rows | Where-Object { $_.label -in @("card (a)", "card (b)", "card (c)") }).Count -eq 0) "the visuals of a whole page are not listed one by one"
    $groupNames = @($report.groups | ForEach-Object { $_.name })
    Assert ($groupNames[0] -eq "Page 'New page'" -and $groupNames[1] -eq "Page 'Summary'") "groups follow B's page order (got $($groupNames -join ' | '))"
    Assert ($null -ne (Find-Row $report "Bookmarks" "Bookmark 'Default view'")) "a changed bookmark is listed by name"
    Assert ($null -ne (Find-Row $report "Report" "Resource RegisteredResources/logo.png")) "a changed binary resource is listed"
    Assert ($report.counts.onlyInA -eq 1 -and $report.counts.onlyInB -eq 1 -and $report.counts.idsOnly -eq 1) "counts (got $($report.counts | ConvertTo-Json -Compress))"

    # ------------------------------------------------------------------ semantic model (TMDL)
    $salesA = @"
table Sales
	lineageTag: $G1

	/// Revenue in euro
	measure 'Total Amount' =
			SUMX (
			    Sales,
			    Sales[Qty] * Sales[Price]
			)
		formatString: #,0
		displayFolder: KPI
		lineageTag: aaaa

	measure Margin = [Total Amount] - [Cost]
		formatString: 0.0%

	column Region
		dataType: string
		lineageTag: bbbb
		summarizeBy: none
		sourceColumn: Region

		annotation SummarizationSetBy = Automatic

	partition Sales = m
		mode: import
		source =
				let
				    Source = PowerPlatform.Dataflows(null),
				    W = Source{[workspaceId="$G1"]}[Data]
				in
				    W

"@
    $salesB = @"
table Sales
	lineageTag: $G1

	/// Revenue in euro
	measure 'Total Amount' =
			SUMX (
			    Sales,
			    Sales[Qty] * Sales[NetPrice]
			)
		displayFolder: KPI
		lineageTag: aaaa
		formatString: #,0

	measure Margin = [Total Amount] - [Cost]
		formatString: 0.00%

	column Region
		dataType: string
		lineageTag: bbbb
		summarizeBy: none
		sourceColumn: Region

		annotation SummarizationSetBy = Automatic

	column 'O''Brien Flag'
		dataType: boolean
		sourceColumn: Flag

	partition Sales = m
		mode: import
		source =
				let
				    Source = PowerPlatform.Dataflows(null),
				    W = Source{[workspaceId="$G2"]}[Data]
				in
				    W

"@
    $relA = "relationship $G1`n`tfromColumn: Sales.Region`n`ttoColumn: Geo.Region`n`nrelationship 00000000-0000-0000-0000-00000000f003`n`tisActive: false`n`tfromColumn: Sales.Date`n`ttoColumn: Calendar.Date`n"
    $relB = "relationship $G2`n`ttoColumn: Geo.Region`n`tfromColumn: Sales.Region`n"
    $modelA = New-Side "modA" @{
        ".platform" = '{"config":{"logicalId":"' + $G1 + '"}}'
        "definition.pbism" = '{"version":"4.0","settings":{}}'
        "definition/model.tmdl" = "model Model`n`tculture: en-US`n`tdiscourageImplicitMeasures`n`tdataAccessOptions`n`t`tlegacyRedirects`n`t`treturnErrorValuesAsNull`n`nref table Sales`n"
        "definition/tables/Sales.tmdl" = $salesA
        "definition/tables/Old.tmdl" = "table Old`n`tcolumn A`n`t`tdataType: string`n`tcolumn B`n`t`tdataType: string`n"
        "definition/relationships.tmdl" = $relA
        "definition/roles/Reader.tmdl" = "role Reader`n`tmodelPermission: read`n`n`ttablePermission Sales = [Region] = ""North""`n"
        "definition/expressions.tmdl" = "expression Server = ""dev-sql"" meta [IsParameterQuery=true, Type=""Text""]`n`tlineageTag: cccc`n`tfutureKeyword: one`n"
    }
    $modelB = New-Side "modB" @{
        ".platform" = '{"config":{"logicalId":"' + $G2 + '"}}'
        "definition.pbism" = '{"settings":{},"version":"4.0"}'
        "definition/model.tmdl" = "BOM:model Model`r`n`tdiscourageImplicitMeasures`r`n`tculture: en-US  `r`n`tdataAccessOptions`r`n`t`tlegacyRedirects`r`n`t`treturnErrorValuesAsNull`r`n`r`nref table Sales`r`n"
        "definition/tables/Sales.tmdl" = $salesB
        "definition/relationships.tmdl" = $relB
        "definition/roles/Reader.tmdl" = "role Reader`n`tmodelPermission: read`n`n`ttablePermission Sales = [Region] = ""South""`n"
        "definition/expressions.tmdl" = "expression Server = ""dev-sql"" meta [IsParameterQuery=true, Type=""Text""]`n`tlineageTag: cccc`n`tfutureKeyword: two`n"
    }
    $model = Compare-ModelFolders $modelA $modelB
    $rows = Get-AllRows $model
    Assert ($null -eq (@($model.groups | Where-Object { $_.name -eq "Model" }) | Select-Object -First 1)) "model.tmdl with BOM, CRLF, trailing spaces and reordered properties, and a reformatted .pbism, are not listed"
    $total = Find-Row $model "Table Sales" "Measure 'Total Amount'"
    Assert ($total -and (@($total.what) -join ",") -eq "expression") "a multi-line measure change says 'expression' only, ignoring property order (got $(@($total.what) -join ','))"
    $detail = @($total.details)[0]
    Assert ($detail.a.Contains("Sales[Price]") -and $detail.b.Contains("Sales[NetPrice]") -and $detail.a.StartsWith("SUMX (")) "both versions of the expression are kept, without the TMDL indentation"
    $margin = Find-Row $model "Table Sales" "Measure Margin"
    Assert ($margin -and (@($margin.what) -join ",") -eq "formatString" -and @($margin.details)[0].a -eq "0.0%" -and @($margin.details)[0].b -eq "0.00%") "a format string change is named and shown"
    $obrien = Find-Row $model "Table Sales" "Column 'O''Brien Flag'"
    Assert ($obrien -and $obrien.change -eq "Only in B") "a column added in B, with a quoted name, is listed"
    Assert ($null -eq (Find-Row $model "Table Sales" "Column Region")) "an unchanged column is not listed"
    $partition = Find-Row $model "Table Sales" "Partition Sales"
    Assert ($partition -and $partition.idsOnly -and (@($partition.what) -join ",") -eq "source") "a partition that differs only in GUIDs is 'IDs only'"
    $old = Find-Row $model "Table Old" "Table Old"
    Assert ($old -and $old.change -eq "Only in A" -and (@($old.what) -join ",") -eq "whole table, 2 objects") "a table only in A is one row (got $(@($old.what) -join ','))"
    Assert ($null -eq (Find-Row $model "Relationships" "Relationship Sales.Region to Geo.Region")) "relationships pair by columns, not by their IDs"
    $rel = Find-Row $model "Relationships" "Relationship Sales.Date to Calendar.Date"
    Assert ($rel -and $rel.change -eq "Only in A") "a removed relationship is listed by its columns"
    $role = Find-Row $model "Roles" "Table permission Sales"
    Assert ($role -and (@($role.what) -join ",") -eq "expression") "a changed role filter is listed"
    $param = Find-Row $model "Shared expressions" "Expression Server"
    Assert ($param -and (@($param.what) -join ",") -eq "futureKeyword") "an unknown TMDL property is still compared"

    $descB = New-Side "modDesc" @{ "definition/tables/Sales.tmdl" = $salesA.Replace("/// Revenue in euro", "/// Revenue in dollars"); "definition/model.tmdl" = "model Model`n`tculture: en-US`n`tdiscourageImplicitMeasures`n`tdataAccessOptions`n`t`tlegacyRedirects`n`t`treturnErrorValuesAsNull`n`nref table Sales`n" }
    $descA = New-Side "modDescA" @{ "definition/tables/Sales.tmdl" = $salesA; "definition/model.tmdl" = "model Model`n`tculture: en-US`n`tdiscourageImplicitMeasures`n`tdataAccessOptions`n`t`tlegacyRedirects`n`t`treturnErrorValuesAsNull`n`nref table Sales`n" }
    $desc = Compare-ModelFolders $descA $descB
    $d = Find-Row $desc "Table Sales" "Measure 'Total Amount'"
    Assert ($d -and (@($d.what) -join ",") -eq "description" -and @(Get-AllRows $desc).Count -eq 1) "a description change is the only difference"

    $calc = @{}
    Read-CompareTmdlFile -Text "table T`n`tcalculationGroup`n`t`tprecedence: 1`n`n`t`tcalculationItem MAT =`n`t`t`t`tIF (`n`t`t`t`t    1`n`t`t`t`t)`n`n`t`tcalculationItem YTD = 2`n`t`t`tformatStringDefinition = ""0""`n" -File "t.tmdl" -Entries $calc
    Assert ($calc.Contains("table T / calculationGroup / calculationItem MAT") -and $calc["table T / calculationGroup / calculationItem MAT"].Props["expression"] -eq "IF (`n    1`n)") "calculation items are read with their expressions"
    Assert ($calc["table T / calculationGroup / calculationItem YTD"].Props["formatStringDefinition"] -eq '"0"') "an inline property of a calculation item is read"
    $fenced = @{}
    Read-CompareTmdlFile -Text "table T`n`tmeasure M = ```````n`t`t`tVAR x = 1`n`n`t`t`tRETURN x`n`t`t```````n`t`tformatString: 0`n" -File "f.tmdl" -Entries $fenced
    Assert ($fenced["table T / measure M"].Props["expression"] -eq "VAR x = 1`n`nRETURN x" -and $fenced["table T / measure M"].Props["formatString"] -eq "0") "a fenced expression with a blank line is read whole"

    # ------------------------------------------------------------------ dataflows (Gen1 model.json)
    function New-DataflowJson([string]$Document, [string]$QueryId, [string]$Columns, [string]$Server, [string]$Modified, [string]$Location) {
        $doc = (New-Object System.Web.Script.Serialization.JavaScriptSerializer).Serialize($Document)
        return '{"name":"Dictionaries","version":"1.0","culture":"en-US","modifiedTime":"' + $Modified + '","pbi:mashup":{"fastCombine":false,"allowNativeQueries":true,"queriesMetadata":{"Orders":{"queryId":"' + $QueryId + '","queryName":"Orders","loadEnabled":true},"Lookup":{"queryId":"' + $G1 + '","queryName":"Lookup","loadEnabled":true}},"document":' + $doc + ',"connectionOverrides":[{"path":"' + $Server + ';DM","kind":"SQL"}]},"annotations":[{"name":"pbi:QueryGroups","value":"[]"}],"entities":[{"$type":"LocalEntity","name":"Orders","attributes":[' + $Columns + '],"partitions":[{"name":"P","refreshTime":"' + $Modified + '","location":"' + $Location + '"}]}]}'
    }
    $docA = "section Section1;`r`nshared Orders = let`n  Source = Sql.Database(""srv"", ""DM"", [Query = ""SELECT 1; -- shared x = 2;""]),`n  /* shared y = 3; */ Kept = Source`nin`n  Kept;`r`nshared Lookup = 1;`r`nshared #""Old query"" = 2;`r`n"
    $docB = "section Section1;`r`nshared Orders = let`n  Source = Sql.Database(""srv"", ""DM"", [Query = ""SELECT 2; -- shared x = 2;""]),`n  /* shared y = 3; */ Kept = Source`nin`n  Kept;`r`nshared Lookup = 1;`r`nshared #""New; query"" = 3;`r`n"
    $colsA = '{"name":"Id","dataType":"int64"}'
    $colsB = '{"name":"Id","dataType":"int64"},{"name":"Region","dataType":"string"}'
    $dfA = New-DataflowJson $docA $G1 $colsA "TST01" "01/12/2026 10:00:00" "https://a/x.csv"
    $dfB = New-DataflowJson $docB $G2 $colsB "PRD01" "02/12/2026 11:00:00" "https://b/y.csv"
    $split = Split-CompareMashupDocument $docA
    Assert (@($split.Keys) -join "|" -eq "Orders|Lookup|Old query") "the M document splits into its queries, ignoring ; and 'shared' in strings and comments (got $(@($split.Keys) -join '|'))"
    $df = Compare-DataflowDefinitions $dfA $dfB "Dictionaries"
    $orders = @($df | Where-Object { $_.label -eq "Query 'Orders'" })[0]
    Assert ($orders -and (@($orders.what) -join ",") -eq "expression,queryId" -and -not $orders.idsOnly) "a changed query lists its M and its query ID (got $(@($orders.what) -join ','))"
    Assert (@($orders.details | Where-Object { $_.part -eq "expression" })[0].b -like "*SELECT 2*") "the new M code is kept for display"
    Assert (@($df | Where-Object { $_.label -eq "Query 'Old query'" -and $_.change -eq "Only in A" }).Count -eq 1) "a removed query is listed"
    Assert (@($df | Where-Object { $_.label -eq "Query 'New; query'" -and $_.change -eq "Only in B" }).Count -eq 1) "an added query with a quoted name is listed"
    Assert (@($df | Where-Object { $_.label -eq "Query 'Lookup'" }).Count -eq 0) "an unchanged query is not listed"
    $cols = @($df | Where-Object { $_.label -eq "Columns of 'Orders'" })[0]
    Assert ($cols -and (@($cols.what) -join ",") -eq "columns") "a column added to an entity is listed, while refresh times and file locations are ignored (got $(@($cols.what) -join ','))"
    $settings = @($df | Where-Object { $_.label -eq "Dataflow settings and connections" })[0]
    Assert ($settings -and (@($settings.what) -join ",") -eq "connectionOverrides") "a different connection is listed, modifiedTime is ignored"
    $idsOnlyDf = Compare-DataflowDefinitions (New-DataflowJson $docA $G1 $colsA "S" "t1" "l1") (New-DataflowJson $docA $G2 $colsA "S" "t2" "l2") "D"
    Assert (@($idsOnlyDf).Count -eq 1 -and @($idsOnlyDf)[0].idsOnly) "a query whose only change is its query ID is 'IDs only'"
    $oneSide = Compare-DataflowDefinitions $dfA $null "Only A"
    Assert (@($oneSide | Where-Object { $_.change -ne "Only in A" }).Count -eq 0 -and @($oneSide).Count -gt 0) "a dataflow on one side only gives rows 'Only in A'"

    Write-Host "Engine checks passed: $script:checks"

    # ------------------------------------------------------------------ request checks
    $WA = "00000000-0000-0000-0000-000000000a01"; $WB = "00000000-0000-0000-0000-000000000a02"; $WS = "00000000-0000-0000-0000-000000000a03"
    $RA = "00000000-0000-0000-0000-000000000b01"; $RB = "00000000-0000-0000-0000-000000000b02"
    $MA = "00000000-0000-0000-0000-000000000c01"; $MB = "00000000-0000-0000-0000-000000000c02"
    $DA = "00000000-0000-0000-0000-000000000d01"; $DB = "00000000-0000-0000-0000-000000000d02"; $DX = "00000000-0000-0000-0000-000000000d03"
    $body = { param([hashtable]$Extra) $v = @{ itemType = "Report"; workspaceA = $WA; itemA = $RA; workspaceB = $WB; itemB = $RB; includeReport = $true; includeModel = $true; includeDataflows = $true }; foreach ($k in $Extra.Keys) { $v[$k] = $Extra[$k] }; [pscustomobject]$v }
    $ok = Get-CompareRequest (& $body @{})
    Assert ($ok.Ok -and $ok.IncludeReport -and $ok.IncludeModel -and $ok.IncludeDataflows -and $ok.WorkspaceA -eq $WA) "a full report request is accepted"
    Assert (-not (Get-CompareRequest (& $body @{ itemB = $RA; workspaceB = $WA })).Ok) "the same item on both sides is refused"
    Assert (-not (Get-CompareRequest (& $body @{ workspaceB = "x" })).Ok) "a bad workspace ID is refused"
    Assert (-not (Get-CompareRequest (& $body @{ itemType = "Dashboard" })).Ok) "an unknown item type is refused"
    Assert (-not (Get-CompareRequest (& $body @{ includeReport = $false; includeModel = $false; includeDataflows = $false })).Ok) "nothing to compare is refused"
    $modelOnly = Get-CompareRequest (& $body @{ itemType = "SemanticModel"; itemA = $MA; itemB = $MB; includeReport = $true; includeDataflows = $false })
    Assert ($modelOnly.Ok -and -not $modelOnly.IncludeReport -and $modelOnly.IncludeModel -and -not $modelOnly.IncludeDataflows) "a semantic model never brings a report"
    $dfOnly = Get-CompareRequest (& $body @{ itemType = "Dataflow"; itemA = $DA; itemB = $DB; includeModel = $true })
    Assert ($dfOnly.Ok -and -not $dfOnly.IncludeReport -and -not $dfOnly.IncludeModel -and $dfOnly.IncludeDataflows) "a dataflow is compared alone"

    # ------------------------------------------------------------------ the worker, with a fake service
    $FABRIC = "eyJfabric.eyJfake.sig"
    $POWERBI = "eyJpowerbi.eyJfake.sig"
    function ConvertTo-Parts([hashtable]$Files) {
        $parts = foreach ($path in $Files.Keys) { @{ path = $path; payload = [Convert]::ToBase64String($utf8.GetBytes([string]$Files[$path])); payloadType = "InlineBase64" } }
        return (ConvertTo-Json -InputObject @{ definition = @{ parts = @($parts) } } -Depth 6 -Compress)
    }
    function New-ModelFiles([string]$Workspace, [string]$Dataflow, [string]$Format, [string]$Extra = "") {
        $files = @{
            ".platform" = '{"config":{"logicalId":"' + [Guid]::NewGuid() + '"}}'
            "definition.pbism" = '{"version":"4.0"}'
            "definition/tables/Sales.tmdl" = "table Sales`n`tmeasure Total = SUM(Sales[Amount])`n`t`tformatString: $Format`n`n`tpartition Sales = m`n`t`tmode: import`n`t`tsource =`n`t`t`t`tlet`n`t`t`t`t    W = Source{[workspaceId=""$Workspace""]}[Data],`n`t`t`t`t    D = W{[dataflowId=""$Dataflow""]}[Data]`n`t`t`t`tin`n`t`t`t`t    D`n"
        }
        if ($Extra) { $files["definition/tables/Extra.tmdl"] = "table Extra`n`tpartition Extra = m`n`t`tsource =`n`t`t`t`tlet W = Source{[workspaceId=""$Workspace""]}[Data], D = W{[dataflowId=""$Extra""]}[Data] in D`n" }
        return $files
    }
    $reportFilesA = @{ ".platform" = '{}'; "definition.pbir" = '{"version":"4.0"}'; "definition/pages/pages.json" = '{"pageOrder":["p1"]}'; "definition/pages/p1/page.json" = '{"name":"p1","displayName":"Main"}'; "definition/pages/p1/visuals/v1/visual.json" = '{"name":"v1","position":{"x":1},"visual":{"visualType":"card"}}' }
    $reportFilesB = @{ ".platform" = '{}'; "definition.pbir" = '{"version":"4.0"}'; "definition/pages/pages.json" = '{"pageOrder":["p1"]}'; "definition/pages/p1/page.json" = '{"name":"p1","displayName":"Main"}'; "definition/pages/p1/visuals/v1/visual.json" = '{"name":"v1","position":{"x":9},"visual":{"visualType":"card"}}' }
    $dfDoc = "section Section1;`r`nshared Orders = 1;`r`n"
    $dfJsonA = New-DataflowJson $dfDoc $G1 '{"name":"Id","dataType":"int64"}' "TST01" "t1" "l1"
    $dfJsonB = New-DataflowJson ($dfDoc.Replace("= 1", "= 2")) $G2 '{"name":"Id","dataType":"int64"}' "TST01" "t2" "l2"

    $script:fake = @{}
    $script:sent = New-Object System.Collections.ArrayList
    function Reset-CompareFake {
        $script:sent.Clear()
        $script:fake = @{
            "POST /workspaces/$WA/reports/$RA/getDefinition" = @{ Status = 200; Text = (ConvertTo-Parts $reportFilesA) }
            "POST /workspaces/$WB/reports/$RB/getDefinition" = @{ Status = 200; Text = (ConvertTo-Parts $reportFilesB) }
            "POST /workspaces/$WA/semanticModels/$MA/getDefinition" = @{ Status = 200; Text = (ConvertTo-Parts (New-ModelFiles $WA $DA "0")) }
            "POST /workspaces/$WB/semanticModels/$MB/getDefinition" = @{ Status = 200; Text = (ConvertTo-Parts (New-ModelFiles $WB $DB "0.0" $DX)) }
            "GET /groups/$WA/dataflows" = @{ Status = 200; Text = '{"value":[{"objectId":"' + $DA + '","name":"Dictionaries"}]}' }
            "GET /groups/$WB/dataflows" = @{ Status = 200; Text = '{"value":[{"objectId":"' + $DB + '","name":"Dictionaries"},{"objectId":"' + $DX + '","name":"Extra flow"}]}' }
            "GET /groups/$WA/dataflows/$DA" = @{ Status = 200; Text = $dfJsonA }
            "GET /groups/$WB/dataflows/$DB" = @{ Status = 200; Text = $dfJsonB }
        }
    }
    $script:PbipSend = {
        param([string]$Method, [string]$Uri, [string]$Token)
        [void]$script:sent.Add("$Method $Uri")
        $expected = if ($Uri -like "https://api.fabric.microsoft.com/*") { $FABRIC } else { $POWERBI }
        if ($Token -ne $expected) { return @{ Status = 401; Text = ""; Headers = @{}; Error = "wrong token for this host" } }
        $path = $Uri -replace '^https://[^/]+/v1(\.0/myorg)?', '' -replace '\?.*$', ''
        $reply = $script:fake["$Method $path"]
        if ($null -eq $reply) { return @{ Status = 404; Text = ""; Headers = @{}; Error = "fake: no route for $Method $path" } }
        return @{ Status = $reply.Status; Text = [string]$reply.Text; Headers = @{}; Error = $(if ($reply.Status -ge 400) { "Forbidden" } else { "" }) }
    }
    $script:PbipSleep = { param([int]$Seconds) }

    $state = Join-Path $root "state"
    [System.IO.Directory]::CreateDirectory($state) | Out-Null
    $paths = @{ StatusFile = (Join-Path $state "compare-status.json"); ResultFile = (Join-Path $state "compare-result.json"); LockFile = (Join-Path $state "compare.lock"); WorkRoot = (Join-Path $root "work") }
    function Invoke-TestCompare([hashtable]$Payload, [string]$Fabric = $FABRIC, [string]$PowerBi = $POWERBI) {
        $op = [Guid]::NewGuid().ToString("N")
        $payloadPath = Join-Path $state "$op.payload.json"
        [System.IO.File]::WriteAllText($payloadPath, (ConvertTo-Json -InputObject $Payload -Depth 6), $utf8)
        $code = Invoke-CompareWorker -OperationId $op -PayloadPath $payloadPath -StatusFile $paths.StatusFile -ResultFile $paths.ResultFile -LockFile $paths.LockFile -WorkRoot $paths.WorkRoot -FabricToken $Fabric -PowerBiToken $PowerBi
        $status = ConvertFrom-Json ([System.IO.File]::ReadAllText($paths.StatusFile))
        $resultText = if ([System.IO.File]::Exists($paths.ResultFile)) { [System.IO.File]::ReadAllText($paths.ResultFile) } else { "" }
        $result = if ($resultText) { ConvertFrom-Json $resultText } else { $null }
        return @{ Code = $code; Op = $op; Status = $status; Result = $result; Text = $resultText; PayloadLeft = [System.IO.File]::Exists($payloadPath) }
    }
    function New-PayloadSide([string]$Workspace, [string]$Item, [string]$Name, [string]$Model, [string]$ModelName) {
        return [ordered]@{ WorkspaceId = $Workspace; WorkspaceName = "WS $Workspace".Substring(0, 8); ItemId = $Item; ItemName = $Name; ModelId = $Model; ModelWorkspaceId = $Workspace; ModelName = $ModelName }
    }
    $fullPayload = [ordered]@{ ItemType = "Report"; A = (New-PayloadSide $WA $RA "Sales" $MA "Sales"); B = (New-PayloadSide $WB $RB "Sales" $MB "Sales"); IncludeReport = $true; IncludeModel = $true; IncludeDataflows = $true }

    Reset-CompareFake
    $run = Invoke-TestCompare $fullPayload
    $sections = @($run.Result.sections)
    Assert ($run.Code -eq 0 -and $run.Status.phase -eq "done" -and -not $run.Status.running) "a full comparison finishes (phase $($run.Status.phase): $($run.Status.error))"
    Assert ((@($sections | ForEach-Object { "$($_.id)=$($_.status)" }) -join ",") -eq "report=compared,model=compared,dataflows=compared") "report, model and dataflows are compared (got $(@($sections | ForEach-Object { "$($_.id)=$($_.status) $($_.message)" }) -join '; '))"
    Assert ($run.Result.operationId -eq $run.Op -and -not $run.PayloadLeft) "the result names its run and the payload file is gone"
    $reportRow = @($sections[0].groups[0].rows)[0]
    Assert ($sections[0].groups[0].name -eq "Page 'Main'" -and (@($reportRow.what) -join ",") -eq "moved or resized") "the report section lists the moved visual"
    $measure = @(@($sections[1].groups | Where-Object { $_.name -eq "Table Sales" })[0].rows | Where-Object { $_.label -eq "Measure Total" })[0]
    Assert ($measure -and (@($measure.what) -join ",") -eq "formatString") "the model section lists the format string change"
    $partitionIds = @(@($sections[1].groups | Where-Object { $_.name -eq "Table Sales" })[0].idsOnly | Where-Object { $_.label -eq "Partition Sales" })
    Assert ($partitionIds.Count -eq 1) "the rebound partition is 'IDs only'"
    $dfGroups = @($sections[2].groups | ForEach-Object { $_.name })
    Assert (($dfGroups -join "|") -eq "Dataflow 'Dictionaries'|Dataflow 'Extra flow'") "dataflows are paired by name, and one found only in B is listed (got $($dfGroups -join '|'))"
    $orders = @(@($sections[2].groups[0].rows) | Where-Object { $_.label -eq "Query 'Orders'" })
    Assert ($orders.Count -eq 1) "the changed dataflow query is listed"
    $extra = @($sections[2].groups[1].rows)[0]
    Assert ($extra.change -eq "Only in B" -and (@($extra.what) -join ",") -eq "whole dataflow") "a dataflow read only by model B is one row"
    Assert (-not [System.IO.Directory]::Exists((Join-Path $paths.WorkRoot $run.Op))) "the downloaded definitions are deleted after a comparison"
    Assert (-not ([System.IO.File]::ReadAllText($paths.StatusFile)).Contains("eyJ") -and -not $run.Text.Contains("eyJ")) "no token text in the status or the result"
    Assert (@($script:sent | Where-Object { $_ -notmatch '^POST https://api\.fabric\.microsoft\.com/v1/workspaces/[^/]+/(reports|semanticModels)/[^/]+/getDefinition' -and $_ -notmatch '^GET ' }).Count -eq 0) "only getDefinition and GET requests are sent"
    Assert (@($script:sent | Where-Object { $_ -like "GET *dataflows/$DX" }).Count -eq 0) "a dataflow on one side only is not downloaded"
    Assert (@($run.Status.summary).Count -eq 3) "the status carries a summary per section"

    $text = Get-CompareResultText -Paths $paths -OperationId $run.Op
    Assert ($text.StatusCode -eq 200 -and $text.Text.Contains($run.Op)) "the result is served for its own run"
    Assert ((Get-CompareResultText -Paths $paths -OperationId ("0" * 32)).StatusCode -eq 404) "another run's result is not served"
    Assert ((Get-CompareResultText -Paths $paths -OperationId "..\x").StatusCode -eq 400) "a malformed run ID is refused"

    # Model B cannot be downloaded: the report is still compared, the model and dataflow
    # sections explain why, and the run still finishes.
    Reset-CompareFake
    $script:fake["POST /workspaces/$WB/semanticModels/$MB/getDefinition"] = @{ Status = 403; Text = "" }
    $run = Invoke-TestCompare $fullPayload
    $sections = @($run.Result.sections)
    Assert ($run.Status.phase -eq "done" -and $sections[0].status -eq "compared" -and $sections[1].status -eq "failed" -and $sections[2].status -eq "failed") "a 403 on model B leaves the report result (got $($run.Status.phase); $(@($sections | ForEach-Object { $_.status }) -join ','))"
    Assert ($sections[1].message -like "*Contributor*") "the model section says Contributor is needed"
    Assert (-not [System.IO.Directory]::Exists((Join-Path $paths.WorkRoot $run.Op))) "the temporary folder is deleted after a partial failure"

    # Report B cannot be downloaded and nothing else was asked: the run fails.
    Reset-CompareFake
    $script:fake["POST /workspaces/$WB/reports/$RB/getDefinition"] = @{ Status = 403; Text = "" }
    $reportOnly = [ordered]@{ ItemType = "Report"; A = $fullPayload.A; B = $fullPayload.B; IncludeReport = $true; IncludeModel = $false; IncludeDataflows = $false }
    $run = Invoke-TestCompare $reportOnly
    Assert ($run.Status.phase -eq "failed" -and $run.Status.error -like "*Contributor*") "a 403 on the only section fails the run with the reason"
    Assert (@($run.Result.sections)[0].status -eq "failed") "the failed run still has a result that explains it"
    Assert (-not [System.IO.Directory]::Exists((Join-Path $paths.WorkRoot $run.Op))) "the temporary folder is deleted after a failure"
    Assert (@($script:sent | Where-Object { $_ -like "*semanticModels*" }).Count -eq 0) "an unchosen model is not downloaded"

    # Both reports use one shared model.
    Reset-CompareFake
    $shared = [ordered]@{ ItemType = "Report"; A = $fullPayload.A; B = (New-PayloadSide $WB $RB "Sales" $MA "Sales"); IncludeReport = $true; IncludeModel = $true; IncludeDataflows = $true }
    $shared.B.ModelWorkspaceId = $WA
    $run = Invoke-TestCompare $shared
    $sections = @($run.Result.sections)
    Assert ($run.Status.phase -eq "done" -and $sections[1].status -eq "skipped" -and $sections[2].status -eq "skipped") "a shared model is not compared, and neither are its dataflows"
    Assert (@($script:sent | Where-Object { $_ -like "*semanticModels*" }).Count -eq 0) "a shared model is not downloaded"

    # A dataflow on its own needs no Fabric token.
    Reset-CompareFake
    $dfPayload = [ordered]@{ ItemType = "Dataflow"; A = (New-PayloadSide $WA $DA "Dictionaries" "" ""); B = (New-PayloadSide $WB $DB "Dictionaries" "" ""); IncludeReport = $false; IncludeModel = $false; IncludeDataflows = $true }
    $run = Invoke-TestCompare $dfPayload -Fabric ""
    $sections = @($run.Result.sections)
    Assert ($run.Status.phase -eq "done" -and $sections.Count -eq 1 -and $sections[0].id -eq "dataflows" -and @($sections[0].groups[0].rows | Where-Object { $_.label -eq "Query 'Orders'" }).Count -eq 1) "two dataflows are compared directly"
    Assert (@($script:sent | Where-Object { $_ -like "*fabric*" }).Count -eq 0) "a dataflow comparison makes no Fabric call"

    # The server starts a dataflow comparison with no Fabric token (found in the live check).
    $stub = Join-Path $state "stub-runner.ps1"
    $marker = Join-Path $state "stub-marker.txt"
    $stubText = @(
        'param([string]$OperationId, [string]$PayloadPath, [string]$StatusFile, [string]$ResultFile, [string]$LockFile, [string]$ErrorLogPath = "", [string]$WorkRoot = "")'
        '$f = [Environment]::GetEnvironmentVariable("POWERBI_COMPARE_FABRIC_TOKEN", "Process")'
        '$p = [Environment]::GetEnvironmentVariable("POWERBI_COMPARE_POWERBI_TOKEN", "Process")'
        ('[System.IO.File]::WriteAllText(' + "'" + $marker + "'" + ', ("fabric=" + [bool]$f + " powerbi=" + [bool]$p))')
        '[System.IO.File]::WriteAllText($StatusFile, (''{"operationId":"'' + $OperationId + ''","phase":"starting","running":true,"logs":[]}''))'
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($stub, $stubText, (New-Object System.Text.UTF8Encoding $false))
    $startPaths = @{ StatusFile = (Join-Path $state "start-status.json"); ResultFile = $paths.ResultFile; LockFile = (Join-Path $state "start.lock"); RunnerPath = $stub; PayloadDir = $state; WorkRoot = $paths.WorkRoot }
    $started = Start-CompareOperation -Payload $dfPayload -FabricToken "" -PowerBiToken $POWERBI -Paths $startPaths -TimeoutSeconds 20
    Assert ($started.StatusCode -eq 200 -and $started.Body.ok) "a dataflow comparison starts without a Fabric token: $($started.Body.error)"
    $markerText = if ([System.IO.File]::Exists($marker)) { [System.IO.File]::ReadAllText($marker) } else { "" }
    Assert ($markerText -eq "fabric=False powerbi=True") "the worker gets the Power BI token and no Fabric token ($markerText)"

    # Another comparison holds the lock.
    $held = Enter-RebindLock -Path $paths.LockFile -OperationId "other" -Kind "compare"
    try {
        $op = [Guid]::NewGuid().ToString("N")
        $payloadPath = Join-Path $state "$op.payload.json"
        [System.IO.File]::WriteAllText($payloadPath, "{}", $utf8)
        $code = Invoke-CompareWorker -OperationId $op -PayloadPath $payloadPath -StatusFile $paths.StatusFile -ResultFile $paths.ResultFile -LockFile $paths.LockFile -WorkRoot $paths.WorkRoot -FabricToken $FABRIC -PowerBiToken $POWERBI
        Assert ($code -eq 3 -and -not [System.IO.File]::Exists($payloadPath)) "a second comparison stops at once while one runs"
    } finally { $held.Dispose() }

    # A record left running by a worker that is gone becomes "interrupted".
    Write-RebindJsonAtomic -Path $paths.StatusFile -Value ([ordered]@{ operationId = "x"; phase = "downloading"; running = $true; error = ""; logs = @() })
    $status = Get-CompareStatusResponse -Paths $paths
    Assert ($status.Body.running -eq $false -and $status.Body.phase -eq "failed" -and $status.Body.interrupted -eq $true) "an abandoned comparison is marked interrupted"

    Write-Host "All compare checks passed: $script:checks"
} finally {
    try { Remove-PbipFolder $root } catch { }
}
