# Compares two downloaded definitions of a report, a semantic model or a Gen1 dataflow and
# says what differs, grouped for people: by page and visual, by table and model object, by
# dataflow query. Used by Compare (runtime\Invoke-CompareRun.ps1). The comparison functions
# read local folders only; the service calls (getDefinition through the download engine,
# and the dataflow reads) go through the engine's sender, so tests can replace it. Every
# call only reads: nothing is published, deployed, refreshed or edited.
#
# What counts as no difference: JSON key order, whitespace and number spelling (1 and 1.0),
# a BOM, line endings, trailing spaces, the order of properties inside one TMDL object,
# .platform, and the datasetReference of definition.pbir. A difference made only of GUIDs is
# reported, but flagged "IDs only".
#
# Windows PowerShell 5.1. Keep this file ASCII-only.

. (Join-Path $PSScriptRoot "deploy-core.ps1")

$script:CompareGuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$script:CompareDetailLimit = 20000
$script:CompareTextExtensions = @(".json", ".pbir", ".pbism", ".tmdl", ".txt", ".md", ".csv", ".xml", ".m", ".pq", ".dax", ".svg")
$script:ComparePowerBiRoot = "https://api.powerbi.com/v1.0/myorg"
$script:CompareTmdlObjects = @(
    "table", "column", "measure", "partition", "hierarchy", "level", "calculationGroup", "calculationItem",
    "relationship", "role", "tablePermission", "member", "expression", "perspective", "perspectiveTable",
    "perspectiveColumn", "perspectiveMeasure", "perspectiveHierarchy", "cultureInfo", "model", "database",
    "dataSource", "queryGroup", "function", "calendar", "variation"
)
$script:CompareTmdlGroups = @{
    relationship = "Relationships"; expression = "Shared expressions"; role = "Roles"; perspective = "Perspectives"
    cultureInfo = "Cultures"; dataSource = "Data sources"; queryGroup = "Model"; model = "Model"; database = "Model"
    function = "Functions"; calendar = "Calendars"
}
$script:CompareKindLabels = @{
    table = "Table"; column = "Column"; measure = "Measure"; partition = "Partition"; hierarchy = "Hierarchy"; level = "Level"
    calculationGroup = "Calculation group"; calculationItem = "Calculation item"; relationship = "Relationship"; role = "Role"
    tablePermission = "Table permission"; member = "Member"; expression = "Expression"; perspective = "Perspective"
    perspectiveTable = "Perspective table"; perspectiveColumn = "Perspective column"; perspectiveMeasure = "Perspective measure"
    perspectiveHierarchy = "Perspective hierarchy"; cultureInfo = "Culture"; model = "Model"; database = "Database"
    dataSource = "Data source"; queryGroup = "Query group"; function = "Function"; calendar = "Calendar"; variation = "Variation"
}

# ============================================================
# Text and JSON normalisation
# ============================================================
# The loops below run over every line of tens of MB of definitions, which is too slow as
# PowerShell functions, so they are compiled once per process.
if (-not ("PbiCompare.Text" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

namespace PbiCompare {
    public static class Text {
        // No BOM, LF line endings, no spaces or tabs at the end of any line.
        public static string Normalize(string value) {
            if (value == null) return "";
            if (value.Length > 0 && value[0] == '\uFEFF') value = value.Substring(1);
            StringBuilder builder = new StringBuilder(value.Length);
            int pending = 0;
            for (int i = 0; i < value.Length; i++) {
                char c = value[i];
                if (c == '\r') {
                    if (i + 1 < value.Length && value[i + 1] == '\n') continue;
                    c = '\n';
                }
                if (c == ' ' || c == '\t') { pending++; continue; }
                if (c == '\n') { pending = 0; builder.Append('\n'); continue; }
                if (pending > 0) { builder.Append(value, i - pending, pending); pending = 0; }
                builder.Append(c);
            }
            return builder.ToString();
        }

        // Leading tabs, with four spaces counted as one tab.
        public static int Indent(string line) {
            int level = 0, spaces = 0;
            foreach (char c in line) {
                if (c == '\t') { level++; spaces = 0; }
                else if (c == ' ') { spaces++; if (spaces == 4) { level++; spaces = 0; } }
                else break;
            }
            return level;
        }

        public static string StripIndent(string line, int levels) {
            int index = 0, removed = 0;
            while (removed < levels && index < line.Length) {
                if (line[index] == '\t') { index++; removed++; }
                else if (index + 4 <= line.Length && string.CompareOrdinal(line, index, "    ", 0, 4) == 0) { index += 4; removed++; }
                else break;
            }
            return line.Substring(index);
        }

        // JSON with keys in ordinal order and every number written one way, so two
        // documents that differ only in formatting give the same text.
        public static string Canonical(object value) {
            StringBuilder builder = new StringBuilder();
            Write(builder, value);
            return builder.ToString();
        }

        static void Write(StringBuilder b, object value) {
            if (value == null) { b.Append("null"); return; }
            string s = value as string;
            if (s != null) { Quote(b, s); return; }
            if (value is bool) { b.Append((bool)value ? "true" : "false"); return; }
            IDictionary map = value as IDictionary;
            if (map != null) {
                List<string> keys = new List<string>();
                foreach (object key in map.Keys) keys.Add(Convert.ToString(key, CultureInfo.InvariantCulture));
                keys.Sort(StringComparer.Ordinal);
                b.Append('{');
                for (int i = 0; i < keys.Count; i++) {
                    if (i > 0) b.Append(',');
                    Quote(b, keys[i]);
                    b.Append(':');
                    Write(b, map[keys[i]]);
                }
                b.Append('}');
                return;
            }
            if (value is int || value is long || value is decimal || value is double || value is float || value is short || value is byte) {
                b.Append(Convert.ToDouble(value, CultureInfo.InvariantCulture).ToString("R", CultureInfo.InvariantCulture));
                return;
            }
            IEnumerable list = value as IEnumerable;
            if (list != null) {
                b.Append('[');
                bool first = true;
                foreach (object entry in list) {
                    if (!first) b.Append(',');
                    first = false;
                    Write(b, entry);
                }
                b.Append(']');
                return;
            }
            Quote(b, Convert.ToString(value, CultureInfo.InvariantCulture));
        }

        static void Quote(StringBuilder b, string s) {
            b.Append('"');
            foreach (char c in s) {
                switch (c) {
                    case '"': b.Append("\\\""); break;
                    case '\\': b.Append("\\\\"); break;
                    case '\n': b.Append("\\n"); break;
                    case '\r': b.Append("\\r"); break;
                    case '\t': b.Append("\\t"); break;
                    default:
                        if (c < ' ') b.Append("\\u").Append(((int)c).ToString("x4"));
                        else b.Append(c);
                        break;
                }
            }
            b.Append('"');
        }
    }
}
"@
}

function ConvertTo-CompareText {
    # Bytes to text with no BOM, LF line endings and no trailing spaces or tabs on any line.
    param([AllowNull()][byte[]]$Bytes)

    if ($null -eq $Bytes) { return "" }
    return [PbiCompare.Text]::Normalize((New-Object System.Text.UTF8Encoding($false)).GetString($Bytes))
}

function ConvertTo-CompareNormalText {
    param([AllowNull()][string]$Text)
    return [PbiCompare.Text]::Normalize([string]$Text)
}

function ConvertTo-CompareCanonicalJson {
    # JSON with sorted keys and numbers in one spelling (1 and 1.0 are the same).
    param([AllowNull()][object]$Value)
    return [PbiCompare.Text]::Canonical($Value)
}
function Get-CompareMasked {
    # The text with every GUID replaced, to tell a change made only of IDs.
    param([AllowNull()][string]$Text)
    return [regex]::Replace([string]$Text, $script:CompareGuidPattern, "<id>")
}

function Get-CompareMapValue {
    # A nested value of a deserialized dictionary; $null when any step is missing.
    param([AllowNull()][object]$Map, [string[]]$Path)

    # Indexes directly: a function or if-statement result would unroll a one-item array.
    $value = $Map
    foreach ($step in $Path) {
        if ($value -is [System.Collections.IDictionary]) {
            $present = if ($value.PSObject.Methods["ContainsKey"]) { $value.ContainsKey($step) } else { $value.Contains($step) }
            if (-not $present) { return $null }
            $value = $value[$step]
        } elseif ($value -is [System.Collections.IList] -and $step -match '^\d+$' -and [int]$step -lt $value.Count) {
            $value = $value[[int]$step]
        } else {
            return $null
        }
        if ($null -eq $value) { return $null }
    }
    return ,$value
}

function Read-CompareJson {
    param([AllowNull()][string]$Text)
    try { return ConvertFrom-PbipJson $Text } catch { return $null }
}

# ============================================================
# Report index
# ============================================================
function Test-CompareTextPath {
    param([string]$Path)
    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    return $script:CompareTextExtensions -contains $extension -or $Path -eq ".platform"
}

function Get-CompareFolderFiles {
    # Files under a downloaded item folder, keyed by their forward-slash relative path.
    param([Parameter(Mandatory = $true)][string]$Folder)

    $files = [ordered]@{}
    if (-not [System.IO.Directory]::Exists($Folder)) { return $files }
    $root = [System.IO.Path]::GetFullPath($Folder).TrimEnd('\')
    foreach ($full in @([System.IO.Directory]::GetFiles($root, "*", [System.IO.SearchOption]::AllDirectories) | Sort-Object)) {
        $relative = $full.Substring($root.Length + 1).Replace('\', '/')
        if ($relative -like ".pbi/*") { continue }
        $files[$relative] = $full
    }
    return $files
}

function New-CompareEntry {
    param([string]$Key, [string]$Kind, [string]$Parser, [string]$Raw, [string]$Group = "", [hashtable]$Extra = @{})

    $entry = @{ Key = $Key; Kind = $Kind; Parser = $Parser; Raw = $Raw; Group = $Group; Parts = $null; Label = ""; Data = $null }
    foreach ($name in $Extra.Keys) { $entry[$name] = $Extra[$name] }
    return $entry
}

function Get-ReportDefinitionIndex {
    # One entry per page, visual, bookmark and report-level file of a downloaded report.
    # Parsing is deferred: entries whose normalised text is equal on both sides are never
    # parsed. Returns @{ Entries; PageNames; PageOrder }.
    param([Parameter(Mandatory = $true)][string]$Folder)

    $entries = [ordered]@{}
    $pageNames = @{}
    $pageOrder = @()
    foreach ($pair in (Get-CompareFolderFiles $Folder).GetEnumerator()) {
        $path = $pair.Key
        if ($path -eq ".platform" -or $path -like "*.pbir.service") { continue }
        $bytes = [System.IO.File]::ReadAllBytes($pair.Value)
        if (-not (Test-CompareTextPath $path)) {
            $entries[$path] = New-CompareEntry -Key $path -Kind "Resource" -Parser "binary" -Raw (Get-RebindHash $bytes) -Group "Report"
            continue
        }
        $raw = ConvertTo-CompareText $bytes
        if ($path -match '^definition/pages/([^/]+)/page\.json$') {
            $pageId = $Matches[1]
            $page = Read-CompareJson $raw
            $name = [string](Get-PbipValue $page "displayName")
            $pageNames[$pageId] = if ($name) { $name } else { $pageId }
            $entries[$path] = New-CompareEntry -Key $path -Kind "Page" -Parser "page" -Raw $raw -Group $pageId -Extra @{ PageId = $pageId }
        } elseif ($path -match '^definition/pages/([^/]+)/visuals/([^/]+)/visual\.json$') {
            $entries[$path] = New-CompareEntry -Key $path -Kind "Visual" -Parser "visual" -Raw $raw -Group $Matches[1] -Extra @{ PageId = $Matches[1]; VisualId = $Matches[2] }
        } elseif ($path -match '^definition/pages/([^/]+)/') {
            $entries[$path] = New-CompareEntry -Key $path -Kind "Page file" -Parser "json" -Raw $raw -Group $Matches[1] -Extra @{ PageId = $Matches[1] }
        } elseif ($path -match '^definition/bookmarks/(.+)\.bookmark\.json$') {
            $entries[$path] = New-CompareEntry -Key $path -Kind "Bookmark" -Parser "json" -Raw $raw -Group "Bookmarks"
        } else {
            if ($path -eq "definition/pages/pages.json") {
                $order = Get-PbipValue (Read-CompareJson $raw) "pageOrder"
                if ($order) { $pageOrder = @($order | ForEach-Object { [string]$_ }) }
            }
            $kind = switch ($path) {
                "definition.pbir" { "Report definition" }
                "definition/report.json" { "Report settings" }
                "definition/pages/pages.json" { "Page order" }
                "definition/bookmarks/bookmarks.json" { "Bookmark order" }
                "definition/version.json" { "Definition version" }
                "definition/reportExtensions.json" { "Report-level measures" }
                default { if ($path -like "StaticResources/*") { "Resource" } else { "File" } }
            }
            $group = if ($path -like "definition/bookmarks/*") { "Bookmarks" } else { "Report" }
            $entries[$path] = New-CompareEntry -Key $path -Kind $kind -Parser "json" -Raw $raw -Group $group
        }
    }
    return @{ Entries = $entries; PageNames = $pageNames; PageOrder = $pageOrder }
}

function Get-CompareVisualParts {
    # A visual's JSON split into the parts people talk about.
    param([AllowNull()][object]$Json)

    $parts = [ordered]@{}
    if ($null -eq $Json) { return $parts }
    $visual = Get-PbipValue $Json "visual"
    $rest = [ordered]@{}
    foreach ($key in $Json.Keys) {
        switch ([string]$key) {
            "position" { $parts["moved or resized"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "filterConfig" { $parts["filters"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "isHidden" { $parts["visibility"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "visual" { }
            '$schema' { }
            default { $rest[[string]$key] = $Json[$key] }
        }
    }
    if ($visual -is [System.Collections.IDictionary]) {
        $formatting = [ordered]@{}
        foreach ($key in $visual.Keys) {
            switch ([string]$key) {
                "query" { $parts["fields"] = ConvertTo-CompareCanonicalJson $visual[$key] }
                "visualType" { $parts["visual type"] = ConvertTo-CompareCanonicalJson $visual[$key] }
                "objects" { $formatting["objects"] = $visual[$key] }
                "visualContainerObjects" { $formatting["visualContainerObjects"] = $visual[$key] }
                default { $rest["visual." + [string]$key] = $visual[$key] }
            }
        }
        if ($formatting.Count) { $parts["formatting"] = ConvertTo-CompareCanonicalJson $formatting }
    }
    if ($rest.Count) { $parts["other"] = ConvertTo-CompareCanonicalJson $rest }
    return $parts
}

function Get-ComparePageParts {
    param([AllowNull()][object]$Json)

    $parts = [ordered]@{}
    if ($null -eq $Json) { return $parts }
    $size = [ordered]@{}
    $rest = [ordered]@{}
    foreach ($key in $Json.Keys) {
        switch ([string]$key) {
            "displayName" { $parts["name"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "width" { $size["width"] = $Json[$key] }
            "height" { $size["height"] = $Json[$key] }
            "displayOption" { $size["displayOption"] = $Json[$key] }
            "filterConfig" { $parts["filters"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "objects" { $parts["formatting"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "visibility" { $parts["visibility"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "visualInteractions" { $parts["interactions"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            "pageBinding" { $parts["drillthrough or tooltip"] = ConvertTo-CompareCanonicalJson $Json[$key] }
            '$schema' { }
            default { $rest[[string]$key] = $Json[$key] }
        }
    }
    if ($size.Count) { $parts["size"] = ConvertTo-CompareCanonicalJson $size }
    if ($rest.Count) { $parts["other"] = ConvertTo-CompareCanonicalJson $rest }
    return $parts
}

function Get-CompareJsonParts {
    # One part per top-level key. A file that is not JSON is one part, "content".
    param([string]$Raw, [string]$Key)

    $parts = [ordered]@{}
    $json = Read-CompareJson $Raw
    if ($json -is [System.Collections.IDictionary]) {
        foreach ($name in @($json.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            if ($name -eq '$schema') { continue }
            if ($Key -eq "definition.pbir" -and $name -eq "datasetReference") { continue }
            $parts[$name] = ConvertTo-CompareCanonicalJson $json[$name]
        }
    } elseif ($null -ne $json) {
        $parts["content"] = ConvertTo-CompareCanonicalJson $json
    } else {
        $parts["content"] = $Raw
    }
    return $parts
}

function Get-CompareEntryParts {
    param([Parameter(Mandatory = $true)][hashtable]$Entry)

    if ($null -ne $Entry.Parts) { return $Entry.Parts }
    switch ($Entry.Parser) {
        "visual" { $Entry.Data = Read-CompareJson $Entry.Raw; $Entry.Parts = Get-CompareVisualParts $Entry.Data }
        "page" { $Entry.Data = Read-CompareJson $Entry.Raw; $Entry.Parts = Get-ComparePageParts $Entry.Data }
        "json" { $Entry.Parts = Get-CompareJsonParts $Entry.Raw $Entry.Key }
        default { $Entry.Parts = [ordered]@{ content = $Entry.Raw } }
    }
    return $Entry.Parts
}

function Get-CompareReportLabel {
    param([Parameter(Mandatory = $true)][hashtable]$Entry)

    switch ($Entry.Kind) {
        "Visual" {
            if ($null -eq $Entry.Data) { $Entry.Data = Read-CompareJson $Entry.Raw }
            $json = $Entry.Data
            $type = [string](Get-CompareMapValue $json @("visual", "visualType"))
            $title = [string](Get-CompareMapValue $json @("visual", "visualContainerObjects", "title", "0", "properties", "text", "expr", "Literal", "Value"))
            if (-not $title) { $title = [string](Get-CompareMapValue $json @("visualGroup", "displayName")) }
            if (-not $type) { $type = if (Get-PbipValue $json "visualGroup") { "Group" } else { "Visual" } }
            if ($title.Length -ge 2 -and $title.StartsWith("'") -and $title.EndsWith("'")) { $title = $title.Substring(1, $title.Length - 2).Replace("''", "'") }
            $label = $type
            if ($title) { $label += " '$title'" }
            return "$label ($($Entry.VisualId))"
        }
        "Page" { return "Page settings" }
        "Bookmark" {
            $name = [string](Get-PbipValue (Read-CompareJson $Entry.Raw) "displayName")
            if ($name) { return "Bookmark '$name'" }
            return "Bookmark $([System.IO.Path]::GetFileName($Entry.Key))"
        }
        "Resource" { return "Resource $($Entry.Key -replace '^StaticResources/', '')" }
        "File" { return "File $($Entry.Key)" }
        "Page file" { return "File $($Entry.Key -replace '^definition/pages/[^/]+/', '')" }
        default { return $Entry.Kind }
    }
}

# ============================================================
# Semantic model index (TMDL)
# ============================================================
function Get-CompareIndent {
    param([string]$Line)
    return [PbiCompare.Text]::Indent($Line)
}

function Remove-CompareIndent {
    # Removes up to Levels leading tabs (or groups of four spaces) from a line.
    param([string]$Line, [int]$Levels)
    return [PbiCompare.Text]::StripIndent($Line, $Levels)
}
function Split-CompareTmdlDeclaration {
    # "measure 'Total Amount' = SUM(...)" -> Name 'Total Amount', Value "SUM(...)", HasEquals.
    param([string]$Rest)

    $name = ""
    $index = 0
    $text = $Rest.TrimStart()
    if ($text.StartsWith("'")) {
        $index = 1
        while ($index -lt $text.Length) {
            if ($text[$index] -eq "'") {
                if ($index + 1 -lt $text.Length -and $text[$index + 1] -eq "'") { $index += 2; continue }
                break
            }
            $index++
        }
        $name = $text.Substring(0, [Math]::Min($text.Length, $index + 1))
        $tail = if ($index + 1 -lt $text.Length) { $text.Substring($index + 1) } else { "" }
    } else {
        $equals = $text.IndexOf(" =")
        if ($text.EndsWith("=") -and $equals -lt 0) { $equals = $text.Length - 1 }
        if ($equals -ge 0) { $name = $text.Substring(0, $equals).Trim(); $tail = $text.Substring($equals) } else { $name = $text.Trim(); $tail = "" }
    }
    $tail = $tail.Trim()
    $hasEquals = $tail.StartsWith("=")
    $value = if ($hasEquals) { $tail.Substring(1).Trim() } else { "" }
    return @{ Name = $name; Value = $value; HasEquals = $hasEquals }
}

function Read-CompareTmdlBlock {
    # Lines after index Start that belong to a value: blank lines and lines indented at
    # least MinIndent. A value that opens with ``` runs to the closing ```. Returns Text and
    # the index of the next line to read.
    param([string[]]$Lines, [int]$Start, [int]$MinIndent, [bool]$Fenced)

    $collected = New-Object System.Collections.ArrayList
    $index = $Start
    if ($Fenced) {
        while ($index -lt $Lines.Count) {
            $line = $Lines[$index]
            $index++
            if ($line.Trim() -eq '```') { break }
            [void]$collected.Add([PbiCompare.Text]::StripIndent($line, $MinIndent))
        }
    } else {
        while ($index -lt $Lines.Count) {
            $line = $Lines[$index]
            if ($line.Trim() -and [PbiCompare.Text]::Indent($line) -lt $MinIndent) { break }
            [void]$collected.Add([PbiCompare.Text]::StripIndent($line, $MinIndent))
            $index++
        }
    }
    while ($collected.Count -and -not ([string]$collected[$collected.Count - 1]).Trim()) { $collected.RemoveAt($collected.Count - 1) }
    return @{ Text = ($collected -join "`n"); Next = $index }
}

function Add-CompareTmdlProperty {
    param([hashtable]$Entry, [string]$Name, [string]$Value)

    $key = $Name
    $number = 2
    while ($Entry.Props.Contains($key)) { $key = "$Name #$number"; $number++ }
    $Entry.Props[$key] = $Value
}

function Read-CompareTmdlFile {
    # Splits one TMDL file into objects. Each object gets its own entry with its properties;
    # child objects are separate entries whose keys start with the parent's key.
    param([Parameter(Mandatory = $true)][string]$Text, [Parameter(Mandatory = $true)][string]$File, [System.Collections.IDictionary]$Entries)

    $lines = (ConvertTo-CompareNormalText $Text).Split("`n")
    $stack = New-Object System.Collections.ArrayList
    $description = New-Object System.Collections.ArrayList
    $fileEntry = $null
    $index = 0
    while ($index -lt $lines.Count) {
        $line = $lines[$index]
        if (-not $line.Trim()) { $index++; continue }
        $indent = [PbiCompare.Text]::Indent($line)
        $content = $line.Trim()
        while ($stack.Count -and $stack[$stack.Count - 1].Indent -ge $indent) { $stack.RemoveAt($stack.Count - 1) }
        $parent = if ($stack.Count) { $stack[$stack.Count - 1].Entry } else { $null }

        if ($content.StartsWith("///")) {
            [void]$description.Add($content.Substring(3).Trim())
            $index++
            continue
        }

        $space = $content.IndexOf(' ')
        $word = if ($space -ge 0) { $content.Substring(0, $space) } else { $content }
        if ($word.EndsWith(":")) { $word = "" }
        if ($script:CompareTmdlObjects -ccontains $word) {
            $rest = if ($space -ge 0) { $content.Substring($space + 1) } else { "" }
            $declaration = Split-CompareTmdlDeclaration $rest
            $ownKey = if ($declaration.Name) { "$word $($declaration.Name)" } else { $word }
            $key = if ($parent) { "$($parent.Key) / $ownKey" } else { $ownKey }
            $topKind = if ($parent) { $parent.TopKind } else { $word }
            $topName = if ($parent) { $parent.TopName } else { $declaration.Name }
            $entry = @{ Key = $key; Kind = $word; Name = $declaration.Name; File = $File; TopKind = $topKind; TopName = $topName; Props = [ordered]@{}; Parser = "tmdl" }
            if ($description.Count) { $entry.Props["description"] = ($description -join "`n"); $description.Clear() }
            $index++
            if ($declaration.HasEquals) {
                if ($word -eq "partition" -and $declaration.Value) {
                    $entry.Props["type"] = $declaration.Value
                } elseif ($declaration.Value -eq '```' -or $declaration.Value.StartsWith('```')) {
                    $block = Read-CompareTmdlBlock $lines $index ($indent + 2) $true
                    $entry.Props["expression"] = $block.Text
                    $index = $block.Next
                } elseif ($declaration.Value) {
                    $entry.Props["expression"] = $declaration.Value
                } else {
                    $block = Read-CompareTmdlBlock $lines $index ($indent + 2) $false
                    $entry.Props["expression"] = $block.Text
                    $index = $block.Next
                }
            }
            $unique = $key
            $number = 2
            while ($Entries.Contains($unique)) { $unique = "$key #$number"; $number++ }
            $entry.Key = $unique
            $Entries[$unique] = $entry
            [void]$stack.Add(@{ Indent = $indent; Entry = $entry })
            continue
        }

        # A property: "name: value", "name = value", "annotation X = value", a flag, or a
        # block whose deeper lines are its value.
        $colon = $content.IndexOf(':')
        $equals = $content.IndexOf(' =')
        if ($content.EndsWith("=") -and $equals -lt 0) { $equals = $content.Length - 1 }
        $cut = -1
        if ($colon -ge 0 -and ($equals -lt 0 -or $colon -lt $equals)) { $cut = $colon; $width = 1 }
        elseif ($equals -ge 0) { $cut = $equals; $width = if ($content[$equals] -eq '=') { 1 } else { 2 } }
        if ($cut -ge 0) { $name = $content.Substring(0, $cut).Trim(); $value = $content.Substring($cut + $width).Trim() } else { $name = $content; $value = "" }
        if ($name -ceq "changedProperty") { $name = "changedProperty $value"; $value = "" }
        $index++
        if ($value.StartsWith('```')) {
            $block = Read-CompareTmdlBlock $lines $index ($indent + 2) $true
            $value = $block.Text
            $index = $block.Next
        } else {
            $block = Read-CompareTmdlBlock $lines $index ($indent + 1) $false
            if ($block.Text) { $value = ($value + "`n" + $block.Text).Trim("`n") }
            $index = $block.Next
        }
        if ($description.Count) { $description.Clear() }
        $owner = $parent
        if ($null -eq $owner) {
            if ($null -eq $fileEntry) {
                $fileEntry = @{ Key = "file $File"; Kind = "file"; Name = $File; File = $File; TopKind = "file"; TopName = $File; Props = [ordered]@{}; Parser = "tmdl" }
                $Entries[$fileEntry.Key] = $fileEntry
            }
            $owner = $fileEntry
        }
        Add-CompareTmdlProperty $owner $name $value
    }
}

function Get-ModelDefinitionIndex {
    # Entries for every TMDL object of a downloaded semantic model, plus its JSON files.
    # Relationships are keyed by their columns, so two copies that gave a relationship
    # different IDs still pair up. Returns @{ Entries }.
    param([Parameter(Mandatory = $true)][string]$Folder)

    $tmdl = [ordered]@{}
    $entries = [ordered]@{}
    foreach ($pair in (Get-CompareFolderFiles $Folder).GetEnumerator()) {
        $path = $pair.Key
        if ($path -eq ".platform") { continue }
        $bytes = [System.IO.File]::ReadAllBytes($pair.Value)
        if ($path -like "*.tmdl") {
            Read-CompareTmdlFile -Text (ConvertTo-CompareText $bytes) -File $path -Entries $tmdl
        } elseif (Test-CompareTextPath $path) {
            $entries["file $path"] = New-CompareEntry -Key "file $path" -Kind "File" -Parser "json" -Raw (ConvertTo-CompareText $bytes) -Group "Model" -Extra @{ Path = $path }
        } else {
            $entries["file $path"] = New-CompareEntry -Key "file $path" -Kind "File" -Parser "binary" -Raw (Get-RebindHash $bytes) -Group "Model" -Extra @{ Path = $path }
        }
    }

    $relationshipKeys = @{}
    foreach ($object in $tmdl.Values) {
        $key = $object.Key
        if ($object.Kind -eq "relationship" -and $object.TopKind -eq "relationship") {
            $from = [string]$object.Props["fromColumn"]
            $to = [string]$object.Props["toColumn"]
            if ($from -and $to) {
                $key = "relationship $from -> $to"
                if ($relationshipKeys.ContainsKey($key)) { $key = "$key ($($object.Name))" }
                $relationshipKeys[$key] = $true
            }
        }
        $props = [ordered]@{}
        foreach ($name in @($object.Props.Keys | Sort-Object)) { $props[$name] = [string]$object.Props[$name] }
        $raw = ConvertTo-CompareCanonicalJson $props
        $group = if ($object.TopKind -eq "table") { "Table $($object.TopName)" }
            elseif ($script:CompareTmdlGroups.ContainsKey($object.TopKind)) { $script:CompareTmdlGroups[$object.TopKind] }
            elseif ($object.TopKind -eq "file") { "Model" }
            else { "Other" }
        $kindLabel = if ($script:CompareKindLabels.ContainsKey($object.Kind)) { $script:CompareKindLabels[$object.Kind] } elseif ($object.Kind -eq "file") { "Top-level lines in" } else { $object.Kind }
        $label = if ($object.Kind -eq "relationship" -and $object.Props["fromColumn"]) {
            "Relationship $($object.Props['fromColumn']) to $($object.Props['toColumn'])"
        } elseif ($object.Name) { "$kindLabel $($object.Name)" } else { $kindLabel }
        $parentPath = ""
        $segments = $object.Key.Split(@(" / "), [System.StringSplitOptions]::None)
        if ($object.TopKind -eq "table" -and $segments.Count -gt 2) { $parentPath = ($segments[1..($segments.Count - 2)] -join " / ") + " / " }
        $entries[$key] = New-CompareEntry -Key $key -Kind $object.Kind -Parser "props" -Raw $raw -Group $group -Extra @{ Label = ($parentPath + $label); PropsMap = $props }
        $entries[$key].Parts = $props
    }
    return @{ Entries = $entries }
}

# ============================================================
# Dataflow index (Gen1 model.json)
# ============================================================
function Split-CompareMashupDocument {
    # The members of an M section document: "section S; shared A = ...; shared B = ...;".
    # Splits on semicolons outside strings, quoted identifiers and comments. Returns an
    # ordered map of query name to its expression (and attribute record, when present).
    param([AllowNull()][string]$Document)

    $text = ConvertTo-CompareNormalText $Document
    $statements = New-Object System.Collections.ArrayList
    $start = 0
    $index = 0
    $length = $text.Length
    while ($index -lt $length) {
        $char = $text[$index]
        if ($char -eq '"') {
            $index++
            while ($index -lt $length) {
                if ($text[$index] -eq '"') {
                    if ($index + 1 -lt $length -and $text[$index + 1] -eq '"') { $index += 2; continue }
                    break
                }
                $index++
            }
            $index++
            continue
        }
        if ($char -eq '/' -and $index + 1 -lt $length -and $text[$index + 1] -eq '/') {
            $end = $text.IndexOf("`n", $index)
            $index = if ($end -lt 0) { $length } else { $end }
            continue
        }
        if ($char -eq '/' -and $index + 1 -lt $length -and $text[$index + 1] -eq '*') {
            $end = $text.IndexOf("*/", $index + 2)
            $index = if ($end -lt 0) { $length } else { $end + 2 }
            continue
        }
        if ($char -eq ';') {
            [void]$statements.Add($text.Substring($start, $index - $start))
            $start = $index + 1
        }
        $index++
    }
    if ($start -lt $length -and $text.Substring($start).Trim()) { [void]$statements.Add($text.Substring($start)) }

    $queries = [ordered]@{}
    foreach ($statement in $statements) {
        $body = $statement.Trim()
        if (-not $body -or $body -match '^section\s') { continue }
        $attributes = ""
        if ($body.StartsWith("[")) {
            $close = $body.IndexOf("]")
            if ($close -gt 0) { $attributes = $body.Substring(0, $close + 1); $body = $body.Substring($close + 1).Trim() }
        }
        if ($body -match '^shared\s+') { $body = $body.Substring($Matches[0].Length) }
        if ($body.StartsWith('#"')) {
            $close = 2
            while ($close -lt $body.Length) {
                if ($body[$close] -eq '"') {
                    if ($close + 1 -lt $body.Length -and $body[$close + 1] -eq '"') { $close += 2; continue }
                    break
                }
                $close++
            }
            $name = $body.Substring(2, [Math]::Max(0, $close - 2)).Replace('""', '"')
            $tail = if ($close + 1 -lt $body.Length) { $body.Substring($close + 1) } else { "" }
        } else {
            $equals = $body.IndexOf("=")
            if ($equals -lt 0) { continue }
            $name = $body.Substring(0, $equals).Trim()
            $tail = $body.Substring($equals)
        }
        $tail = $tail.Trim()
        if ($tail.StartsWith("=")) { $tail = $tail.Substring(1).Trim() }
        $unique = $name
        $number = 2
        while ($queries.Contains($unique)) { $unique = "$name #$number"; $number++ }
        $queries[$unique] = @{ Expression = $tail; Attributes = $attributes }
    }
    return $queries
}

function Get-DataflowDefinitionIndex {
    # Entries for one Gen1 dataflow's model.json text: each query (M code and load flag),
    # each entity's columns and refresh policy, and the dataflow settings. Refresh times,
    # data file locations and modifiedTime are left out: they change at every refresh.
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Json)

    $entries = [ordered]@{}
    $model = Read-CompareJson (ConvertTo-CompareNormalText $Json)
    if ($model -isnot [System.Collections.IDictionary]) { throw "The dataflow definition is not a JSON object." }
    $mashup = Get-PbipValue $model "pbi:mashup"
    $metadata = Get-PbipValue $mashup "queriesMetadata"

    foreach ($pair in (Split-CompareMashupDocument ([string](Get-PbipValue $mashup "document"))).GetEnumerator()) {
        $props = [ordered]@{ expression = (ConvertTo-CompareNormalText $pair.Value.Expression) }
        if ($pair.Value.Attributes) { $props["attributes"] = $pair.Value.Attributes }
        $meta = Get-PbipValue $metadata ($pair.Key -replace ' #\d+$', '')
        if ($meta -is [System.Collections.IDictionary]) {
            foreach ($name in @($meta.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
                if ($name -eq "queryName") { continue }
                $props[$name] = ConvertTo-CompareCanonicalJson $meta[$name]
            }
        }
        $key = "query $($pair.Key)"
        $entries[$key] = New-CompareEntry -Key $key -Kind "Query" -Parser "props" -Raw (ConvertTo-CompareCanonicalJson $props) -Group "" -Extra @{ Label = "Query '$($pair.Key)'" }
        $entries[$key].Parts = $props
    }

    foreach ($entity in @(Get-PbipValue $model "entities")) {
        if ($entity -isnot [System.Collections.IDictionary]) { continue }
        $name = [string](Get-PbipValue $entity "name")
        $props = [ordered]@{}
        $columns = @(foreach ($attribute in @(Get-PbipValue $entity "attributes")) {
            if ($attribute -is [System.Collections.IDictionary]) { "$([string](Get-PbipValue $attribute 'name')): $([string](Get-PbipValue $attribute 'dataType'))" }
        })
        $props["columns"] = $columns -join "`n"
        foreach ($key in @($entity.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            if ($key -in @("name", "attributes", "partitions")) { continue }
            $props[$key] = ConvertTo-CompareCanonicalJson $entity[$key]
        }
        $entryKey = "entity $name"
        $entries[$entryKey] = New-CompareEntry -Key $entryKey -Kind "Entity" -Parser "props" -Raw (ConvertTo-CompareCanonicalJson $props) -Group "" -Extra @{ Label = "Columns of '$name'" }
        $entries[$entryKey].Parts = $props
    }

    $settings = [ordered]@{}
    foreach ($key in @($model.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
        if ($key -in @("name", "modifiedTime", "entities", "pbi:mashup", "version")) { continue }
        $settings[$key] = ConvertTo-CompareCanonicalJson $model[$key]
    }
    if ($mashup -is [System.Collections.IDictionary]) {
        foreach ($key in @($mashup.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            if ($key -in @("document", "queriesMetadata")) { continue }
            $settings[$key] = ConvertTo-CompareCanonicalJson $mashup[$key]
        }
    }
    $entries["settings"] = New-CompareEntry -Key "settings" -Kind "Settings" -Parser "props" -Raw (ConvertTo-CompareCanonicalJson $settings) -Group "" -Extra @{ Label = "Dataflow settings and connections" }
    $entries["settings"].Parts = $settings
    return @{ Entries = $entries; Name = [string](Get-PbipValue $model "name") }
}

# ============================================================
# Comparison
# ============================================================
function Get-CompareDetail {
    # Both versions of a changed part, when short enough to show.
    param([string]$Part, [AllowNull()][string]$A, [AllowNull()][string]$B)

    $a = [string]$A
    $b = [string]$B
    if ($a.Length -gt $script:CompareDetailLimit -or $b.Length -gt $script:CompareDetailLimit) {
        return [ordered]@{ part = $Part; a = ""; b = ""; truncated = $true }
    }
    return [ordered]@{ part = $Part; a = $a; b = $b; truncated = $false }
}

function Compare-DefinitionIndex {
    # Rows for every entry that was added, removed or changed between side A and side B.
    # Labeler is a scriptblock that names an entry. WithDetails adds both versions of each
    # changed part (used for model and dataflow text, not for report JSON).
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$A,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$B,
        [scriptblock]$Labeler = { param($Entry) if ($Entry.Label) { $Entry.Label } else { $Entry.Key } },
        [switch]$WithDetails
    )

    $rows = New-Object System.Collections.ArrayList
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($key in $A.Keys) { $keys.Add([string]$key) }
    foreach ($key in $B.Keys) { if (-not $A.Contains($key)) { $keys.Add([string]$key) } }
    foreach ($key in $keys) {
        $left = if ($A.Contains($key)) { $A[$key] } else { $null }
        $right = if ($B.Contains($key)) { $B[$key] } else { $null }
        if ($left -and $right) {
            if ($left.Raw -ceq $right.Raw) { continue }
            $leftParts = Get-CompareEntryParts $left
            $rightParts = Get-CompareEntryParts $right
            $names = New-Object System.Collections.Generic.List[string]
            foreach ($name in $leftParts.Keys) { $names.Add([string]$name) }
            foreach ($name in $rightParts.Keys) { if (-not $leftParts.Contains($name)) { $names.Add([string]$name) } }
            $changed = New-Object System.Collections.ArrayList
            $idsOnly = $true
            $details = New-Object System.Collections.ArrayList
            foreach ($name in $names) {
                $x = if ($leftParts.Contains($name)) { [string]$leftParts[$name] } else { $null }
                $y = if ($rightParts.Contains($name)) { [string]$rightParts[$name] } else { $null }
                if ($null -ne $x -and $null -ne $y -and $x -ceq $y) { continue }
                [void]$changed.Add($name)
                if ($null -eq $x -or $null -eq $y -or (Get-CompareMasked $x) -cne (Get-CompareMasked $y)) { $idsOnly = $false }
                if ($WithDetails) { [void]$details.Add((Get-CompareDetail $name $x $y)) }
            }
            if ($changed.Count -eq 0) { continue }
            [void]$rows.Add([ordered]@{
                key = $key; group = $right.Group; kind = $right.Kind; label = (& $Labeler $right)
                change = "Changed"; what = @($changed); idsOnly = $idsOnly; details = @($details)
                pageId = [string]$right.PageId
            })
        } else {
            $entry = if ($left) { $left } else { $right }
            [void]$rows.Add([ordered]@{
                key = $key; group = $entry.Group; kind = $entry.Kind; label = (& $Labeler $entry)
                change = $(if ($left) { "Only in A" } else { "Only in B" }); what = @(); idsOnly = $false; details = @()
                pageId = [string]$entry.PageId
            })
        }
    }
    return ,$rows
}

function Merge-CompareWholeRows {
    # A page or table found on one side only is one row ("whole page, 12 visuals"), not one
    # row per visual or column inside it. IsParent picks the page or table rows; IsChild
    # says whether a row belongs to a given parent row.
    param([System.Collections.IList]$Rows, [scriptblock]$IsParent, [scriptblock]$IsChild, [string]$Noun, [string]$ChildNoun)

    $parents = @($Rows | Where-Object { $_.change -ne "Changed" -and (& $IsParent $_) })
    if ($parents.Count -eq 0) { return ,$Rows }
    $kept = New-Object System.Collections.ArrayList
    $children = @{}
    foreach ($row in $Rows) {
        $owner = $null
        if (-not (& $IsParent $row)) {
            foreach ($parent in $parents) { if ($row.change -eq $parent.change -and (& $IsChild $row $parent)) { $owner = $parent; break } }
        }
        if ($owner) { $children[$owner.key] = 1 + [int]$children[$owner.key]; continue }
        [void]$kept.Add($row)
    }
    foreach ($parent in $parents) {
        $count = [int]$children[$parent.key]
        $parent.what = @("whole $Noun" + $(if ($count) { ", $count $ChildNoun" } else { "" }))
    }
    return ,$kept
}

function New-CompareGroups {
    # Groups rows in display order; "IDs only" rows go to a separate list in each group.
    param([System.Collections.IList]$Rows, [string[]]$Order = @())

    $groups = [ordered]@{}
    foreach ($name in $Order) { if ($name -and -not $groups.Contains($name)) { $groups[$name] = $null } }
    foreach ($row in $Rows) {
        $name = [string]$row.group
        if (-not $groups.Contains($name) -or $null -eq $groups[$name]) {
            $groups[$name] = [ordered]@{ name = $name; rows = New-Object System.Collections.ArrayList; idsOnly = New-Object System.Collections.ArrayList }
        }
        $copy = [ordered]@{}
        foreach ($field in $row.Keys) { if ($field -notin @("group", "pageId", "key")) { $copy[$field] = $row[$field] } }
        if ($row.idsOnly) { [void]$groups[$name].idsOnly.Add($copy) } else { [void]$groups[$name].rows.Add($copy) }
    }
    return @($groups.Values | Where-Object { $null -ne $_ } | ForEach-Object {
        [ordered]@{ name = $_.name; rows = @($_.rows); idsOnly = @($_.idsOnly) }
    })
}

function Get-CompareCounts {
    param([System.Collections.IList]$Rows)

    $counts = [ordered]@{ onlyInA = 0; onlyInB = 0; changed = 0; idsOnly = 0 }
    foreach ($row in $Rows) {
        if ($row.idsOnly) { $counts.idsOnly++ }
        elseif ($row.change -eq "Only in A") { $counts.onlyInA++ }
        elseif ($row.change -eq "Only in B") { $counts.onlyInB++ }
        else { $counts.changed++ }
    }
    return $counts
}

function Compare-ReportFolders {
    # The Report section of a comparison: rows grouped by page (in B's page order, then A's)
    # and then report-level groups.
    param([Parameter(Mandatory = $true)][string]$A, [Parameter(Mandatory = $true)][string]$B)

    $left = Get-ReportDefinitionIndex $A
    $right = Get-ReportDefinitionIndex $B
    $pageNames = @{}
    foreach ($pair in $left.PageNames.GetEnumerator()) { $pageNames[$pair.Key] = $pair.Value }
    foreach ($pair in $right.PageNames.GetEnumerator()) { $pageNames[$pair.Key] = $pair.Value }
    $rows = Compare-DefinitionIndex -A $left.Entries -B $right.Entries -Labeler { param($Entry) Get-CompareReportLabel $Entry }
    foreach ($row in $rows) {
        if ($row.pageId) {
            $name = if ($pageNames.ContainsKey($row.pageId)) { $pageNames[$row.pageId] } else { $row.pageId }
            $row.group = "Page '$name'"
        }
    }
    $order = @(@($right.PageOrder) + @($left.PageOrder) | Select-Object -Unique | ForEach-Object {
        $name = if ($pageNames.ContainsKey($_)) { $pageNames[$_] } else { $_ }
        "Page '$name'"
    })
    $rows = Merge-CompareWholeRows $rows { param($r) $r.kind -eq "Page" } { param($r, $p) $r.pageId -and $r.pageId -eq $p.pageId } "page" "visuals"
    $order += @("Report", "Bookmarks")
    return [ordered]@{ counts = (Get-CompareCounts $rows); groups = @(New-CompareGroups $rows $order) }
}

function Compare-ModelFolders {
    # The Semantic model section: rows grouped by table, then relationships, shared
    # expressions, roles and the rest.
    param([Parameter(Mandatory = $true)][string]$A, [Parameter(Mandatory = $true)][string]$B)

    $left = Get-ModelDefinitionIndex $A
    $right = Get-ModelDefinitionIndex $B
    $rows = Compare-DefinitionIndex -A $left.Entries -B $right.Entries -WithDetails
    foreach ($row in $rows) { if ($row.kind -eq "File") { $row.details = @() } }
    $rows = Merge-CompareWholeRows $rows { param($r) $r.kind -eq "table" } { param($r, $p) $r.key.StartsWith($p.key + " / ") } "table" "objects"
    $tables = @($rows | ForEach-Object { [string]$_.group } | Where-Object { $_ -like "Table *" } | Sort-Object -Unique)
    $order = @("Model") + $tables + @("Relationships", "Shared expressions", "Roles", "Perspectives", "Functions", "Calendars", "Data sources", "Cultures", "Other")
    return [ordered]@{ counts = (Get-CompareCounts $rows); groups = @(New-CompareGroups $rows $order) }
}

function Compare-DataflowDefinitions {
    # One group for one pair of dataflows. Either side may be missing (a dataflow found on
    # one side only), which gives a single row.
    param([AllowNull()][object]$A, [AllowNull()][object]$B, [Parameter(Mandatory = $true)][string]$Group)

    $left = if ($null -ne $A) { (Get-DataflowDefinitionIndex ([string]$A)).Entries } else { [ordered]@{} }
    $right = if ($null -ne $B) { (Get-DataflowDefinitionIndex ([string]$B)).Entries } else { [ordered]@{} }
    $rows = Compare-DefinitionIndex -A $left -B $right -WithDetails
    foreach ($row in $rows) { $row.group = $Group }
    return ,$rows
}

# ============================================================
# Dataflow reads (Power BI REST, read-only)
# ============================================================
function Invoke-CompareGet {
    # One GET with 429 retry. Throws a readable error for any other failure.
    param([Parameter(Mandatory = $true)][string]$Uri, [Parameter(Mandatory = $true)][string]$Token, [string]$Label = "The request")

    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $reply = Send-PbipRequest -Method GET -Uri $Uri -Token $Token
        if ($reply.Status -eq 429) { & $script:PbipSleep (Get-PbipRetryAfter $reply.Headers 10); continue }
        if ($reply.Status -ge 200 -and $reply.Status -lt 300) { return [string]$reply.Text }
        $text = "$Label failed"
        if ($reply.Status) { $text += " (HTTP $($reply.Status))" }
        if ($reply.Error) { $text += ": $($reply.Error)" }
        throw "$text."
    }
    throw "$Label failed: the service kept asking to wait (HTTP 429)."
}

function Get-CompareDataflowList {
    # Name and ID of every dataflow in one workspace.
    param([Parameter(Mandatory = $true)][string]$WorkspaceId, [Parameter(Mandatory = $true)][string]$Token)

    $text = Invoke-CompareGet -Uri "$script:ComparePowerBiRoot/groups/$WorkspaceId/dataflows" -Token $Token -Label "Listing the dataflows of workspace $WorkspaceId"
    $data = ConvertFrom-PbipJson $text
    return @(foreach ($item in @(Get-PbipValue $data "value")) {
        if ($item -isnot [System.Collections.IDictionary]) { continue }
        $id = [string](Get-PbipValue $item "objectId")
        if (-not $id) { $id = [string](Get-PbipValue $item "id") }
        if (Test-RebindGuidText $id) { [pscustomobject]@{ id = $id.ToLowerInvariant(); name = [string](Get-PbipValue $item "name"); workspaceId = $WorkspaceId.ToLowerInvariant() } }
    })
}

function Get-CompareDataflowDefinition {
    # A Gen1 dataflow's model.json text.
    param([Parameter(Mandatory = $true)][string]$WorkspaceId, [Parameter(Mandatory = $true)][string]$DataflowId, [Parameter(Mandatory = $true)][string]$Token, [string]$Name = "")

    $label = if ($Name) { "Reading dataflow '$Name'" } else { "Reading dataflow $DataflowId" }
    return Invoke-CompareGet -Uri "$script:ComparePowerBiRoot/groups/$WorkspaceId/dataflows/$DataflowId" -Token $Token -Label $label
}

function Get-CompareModelDataflows {
    # The dataflows a downloaded semantic model reads, found the way Deploy finds them
    # (a dataflowId with the workspaceId before it). Returns id and workspaceId.
    param([Parameter(Mandatory = $true)][string]$ModelFolder)

    $full = [System.IO.Path]::GetFullPath($ModelFolder).TrimEnd('\')
    $project = [pscustomobject]@{ Root = [System.IO.Path]::GetDirectoryName($full); Items = @([pscustomobject]@{ folder = [System.IO.Path]::GetFileName($full) }) }
    $references = Get-DeployReferences -Project $project
    return @($references.Dataflows | Where-Object { (Test-RebindGuidText $_.id) -and (Test-RebindGuidText $_.workspaceId) })
}

# ============================================================
# Compare operation
# ============================================================
# server.ps1 checks the request and resolves names (Get-CompareRequest,
# Resolve-CompareItems), then Start-CompareOperation runs runtime\Invoke-CompareRun.ps1 in
# its own process. The worker owns compare.lock and compare-status.json for its whole run,
# so a comparison never waits for a download or a deploy. Nothing is kept: the downloaded
# definitions live in a temporary folder that the worker deletes, and the result is a
# single file that the next comparison replaces.

$script:CompareTypes = @("Report", "SemanticModel", "Dataflow")

function Get-CompareRequest {
    # Checks the page's request. Returns Ok, Error and the cleaned values. What is compared
    # depends on the item type: a report can bring its model and the model's dataflows, a
    # model its dataflows, a dataflow only itself.
    param([AllowNull()][object]$Body)

    $fail = { param([string]$Message) [pscustomobject]@{ Ok = $false; Error = $Message } }
    if ($null -eq $Body -or $Body -isnot [System.Management.Automation.PSCustomObject]) { return & $fail "The request must be a JSON object." }
    $type = ([string]$Body.itemType).Trim()
    if ($type -cnotin $script:CompareTypes) { return & $fail "Choose a report, semantic model or dataflow." }
    $values = @{}
    foreach ($name in @("workspaceA", "itemA", "workspaceB", "itemB")) {
        $value = ([string]$Body.$name).Trim()
        if (-not (Test-RebindGuidText $value)) {
            return & $fail $(if ($name -like "workspace*") { "Choose both workspaces." } else { "Choose the item in both workspaces." })
        }
        $values[$name] = $value.ToLowerInvariant()
    }
    if ($values.itemA -eq $values.itemB) { return & $fail "Choose two different items: this is the same item on both sides." }
    $report = $type -eq "Report" -and $Body.includeReport -ne $false
    $model = $type -eq "SemanticModel" -or ($type -eq "Report" -and $Body.includeModel -eq $true)
    if ($type -eq "SemanticModel") { $model = $Body.includeModel -ne $false }
    $dataflows = $type -eq "Dataflow" -or ($type -ne "Dataflow" -and $Body.includeDataflows -eq $true)
    if (-not ($report -or $model -or $dataflows)) { return & $fail "Choose at least one thing to compare." }
    return [pscustomobject]@{
        Ok = $true; Error = ""; ItemType = $type
        WorkspaceA = $values.workspaceA; ItemA = $values.itemA; WorkspaceB = $values.workspaceB; ItemB = $values.itemB
        IncludeReport = [bool]$report; IncludeModel = [bool]$model; IncludeDataflows = [bool]$dataflows
    }
}

function Resolve-CompareSide {
    # One side's names and, for a report, its semantic model. Returns $null when the item is
    # not in the workspace.
    param([string]$WorkspaceId, [string]$ItemId, [string]$Type)

    $items = Get-RefreshCatalogWorkspaceItems -WorkspaceId $WorkspaceId
    $workspaceName = ""
    try { $workspaceName = [string](Get-RefreshWorkspaceLabel $WorkspaceId) } catch { }
    if ($workspaceName -eq "Workspace name unavailable") { $workspaceName = "" }
    $list = switch ($Type) { "Report" { $items.reports } "SemanticModel" { $items.semanticModels } default { $items.dataflows } }
    $item = @($list | Where-Object { [string]$_.id -eq $ItemId }) | Select-Object -First 1
    if ($null -eq $item) { return $null }
    $side = [ordered]@{
        WorkspaceId = $WorkspaceId; WorkspaceName = $workspaceName; ItemId = $ItemId; ItemName = [string]$item.name
        ModelId = ""; ModelWorkspaceId = ""; ModelName = ""
    }
    if ($Type -eq "SemanticModel") {
        $side.ModelId = $ItemId; $side.ModelWorkspaceId = $WorkspaceId; $side.ModelName = [string]$item.name
    } elseif ($Type -eq "Report" -and (Test-RebindGuidText $item.datasetId)) {
        $side.ModelId = ([string]$item.datasetId).ToLowerInvariant()
        $side.ModelWorkspaceId = if (Test-RebindGuidText $item.datasetWorkspaceId) { ([string]$item.datasetWorkspaceId).ToLowerInvariant() } else { $WorkspaceId }
        $models = $items.semanticModels
        if ($side.ModelWorkspaceId -ne $WorkspaceId) {
            try { $models = (Get-RefreshCatalogWorkspaceItems -WorkspaceId $side.ModelWorkspaceId).semanticModels } catch { $models = @() }
        }
        $model = @($models | Where-Object { [string]$_.id -eq $side.ModelId }) | Select-Object -First 1
        if ($model) { $side.ModelName = [string]$model.name }
    }
    return $side
}

function Resolve-CompareItems {
    # Server side, with refresh-catalog.ps1 initialised. Returns Ok, StatusCode, Error and
    # Payload (the worker's input; it holds no token).
    param([Parameter(Mandatory = $true)][object]$Request)

    $kind = switch ($Request.ItemType) { "Report" { "report" } "SemanticModel" { "semantic model" } default { "dataflow" } }
    $a = Resolve-CompareSide $Request.WorkspaceA $Request.ItemA $Request.ItemType
    if ($null -eq $a) { return [pscustomobject]@{ Ok = $false; StatusCode = 404; Error = "The $kind was not found in workspace A. Choose it again."; Payload = $null } }
    $b = Resolve-CompareSide $Request.WorkspaceB $Request.ItemB $Request.ItemType
    if ($null -eq $b) { return [pscustomobject]@{ Ok = $false; StatusCode = 404; Error = "The $kind was not found in workspace B. Choose it again."; Payload = $null } }
    $payload = [ordered]@{
        ItemType = $Request.ItemType; A = $a; B = $b
        IncludeReport = $Request.IncludeReport; IncludeModel = $Request.IncludeModel; IncludeDataflows = $Request.IncludeDataflows
    }
    return [pscustomobject]@{ Ok = $true; StatusCode = 200; Error = ""; Payload = $payload }
}

function Start-CompareOperation {
    # Starts the worker and waits until it owns the status. Returns StatusCode and Body.
    # Both tokens travel only in the child's environment.
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Payload,
        # Empty when only dataflows are compared: they are read with the Power BI token.
        [AllowEmptyString()][string]$FabricToken = "",
        [Parameter(Mandatory = $true)][string]$PowerBiToken,
        [Parameter(Mandatory = $true)][hashtable]$Paths,
        [int]$TimeoutSeconds = 30
    )

    if (Test-RebindLockHeld -Path $Paths.LockFile) {
        return @{ StatusCode = 409; Body = @{ ok = $false; error = "A comparison is already running" } }
    }
    $operationId = [Guid]::NewGuid().ToString("N")
    $payloadDir = if ($Paths.PayloadDir) { [string]$Paths.PayloadDir } else { [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "PowerBIControlPanel-compare") }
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
        "-ResultFile $(ConvertTo-RebindProcessArgument $Paths.ResultFile)"
        "-LockFile $(ConvertTo-RebindProcessArgument $Paths.LockFile)"
    )
    if ($Paths.ErrorLogPath) { $arguments += "-ErrorLogPath $(ConvertTo-RebindProcessArgument $Paths.ErrorLogPath)" }
    if ($Paths.WorkRoot) { $arguments += "-WorkRoot $(ConvertTo-RebindProcessArgument $Paths.WorkRoot)" }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = $arguments -join " "
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables["POWERBI_COMPARE_FABRIC_TOKEN"] = $FabricToken
    $psi.EnvironmentVariables["POWERBI_COMPARE_POWERBI_TOKEN"] = $PowerBiToken
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
    } catch {
        try { [System.IO.File]::Delete($payloadPath) } catch { }
        return @{ StatusCode = 500; Body = @{ ok = $false; error = "The comparison could not be started: $(Get-RebindSafeText $_.Exception.Message 200)" } }
    } finally {
        $psi.EnvironmentVariables.Remove("POWERBI_COMPARE_FABRIC_TOKEN")
        $psi.EnvironmentVariables.Remove("POWERBI_COMPARE_POWERBI_TOKEN")
    }
    $wait = Wait-RebindWorkerOwnership -StatusFile $Paths.StatusFile -OperationId $operationId -Process $process -TimeoutSeconds $TimeoutSeconds
    if ($wait.Result -ne "Owned") { try { [System.IO.File]::Delete($payloadPath) } catch { } }
    switch ($wait.Result) {
        "Owned" { return @{ StatusCode = 200; Body = @{ ok = $true; operationId = $operationId } } }
        "Busy" { return @{ StatusCode = 409; Body = @{ ok = $false; error = "A comparison is already running" } } }
        "Exited" { return @{ StatusCode = 500; Body = @{ ok = $false; error = "The comparison stopped before it started (exit code $($wait.ExitCode)). See logs\compare-worker-errors.log." } } }
        default { return @{ StatusCode = 504; Body = @{ ok = $false; operationId = $operationId; error = "The comparison did not report within $TimeoutSeconds seconds. Check its status before starting again." } } }
    }
}

function New-CompareSection {
    param([string]$Id, [string]$Title, [object]$A, [object]$B)
    return [ordered]@{
        id = $Id; title = $Title; status = "compared"; message = ""; messages = New-Object System.Collections.ArrayList
        a = $A; b = $B
        counts = [ordered]@{ onlyInA = 0; onlyInB = 0; changed = 0; idsOnly = 0 }; groups = @()
    }
}

function Get-CompareSideLabel {
    param([object]$Side)
    $name = [string]$Side.ItemName
    if ($Side.WorkspaceName) { return "'$name' in '$($Side.WorkspaceName)'" }
    return "'$name'"
}

function Invoke-CompareWorker {
    # Returns 0 when the run finished (the status says whether it succeeded), 1 on an
    # unexpected error, 3 when another comparison holds the lock (nothing was done). The
    # temporary folder is deleted whatever happens.
    param(
        [Parameter(Mandatory = $true)][string]$OperationId,
        [Parameter(Mandatory = $true)][string]$PayloadPath,
        [Parameter(Mandatory = $true)][string]$StatusFile,
        [Parameter(Mandatory = $true)][string]$ResultFile,
        [Parameter(Mandatory = $true)][string]$LockFile,
        [string]$ErrorLogPath = "",
        [string]$WorkRoot = "",
        [string]$FabricToken = "",
        [string]$PowerBiToken = ""
    )

    $ErrorActionPreference = "Stop"
    $lock = Enter-RebindLock -Path $LockFile -OperationId $OperationId -Kind "compare" -Attempts 10
    if ($null -eq $lock) {
        Write-RebindErrorLog $ErrorLogPath "Compare $OperationId not started: another comparison holds the lock"
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        return 3
    }

    $state = [ordered]@{
        operationId = $OperationId
        kind = "compare"
        ownerPid = $PID
        phase = "starting"
        running = $true
        error = ""
        logs = New-Object System.Collections.ArrayList
        item = $null
        progress = ""
        summary = $null
        startedAt = (Get-Date).ToUniversalTime().ToString("o")
        finishedAt = ""
    }
    $writer = New-RebindStatusWriter -Path $StatusFile -State $state
    if (-not $WorkRoot) { $WorkRoot = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "PowerBIControlPanel-compare") }
    $work = [System.IO.Path]::Combine($WorkRoot, $OperationId)
    try {
        $payloadText = Read-RebindSharedText -Path $PayloadPath
        try { [System.IO.File]::Delete($PayloadPath) } catch { }
        $p = ConvertFrom-Json -InputObject $payloadText -ErrorAction Stop
        $type = [string]$p.ItemType
        $state.item = [ordered]@{
            type = $type
            a = [ordered]@{ name = [string]$p.A.ItemName; workspaceName = [string]$p.A.WorkspaceName }
            b = [ordered]@{ name = [string]$p.B.ItemName; workspaceName = [string]$p.B.WorkspaceName }
        }
        try { [System.IO.File]::Delete($ResultFile) } catch { }
        $kind = switch ($type) { "Report" { "report" } "SemanticModel" { "semantic model" } default { "dataflow" } }
        Add-RebindLog $writer "Compare $kind A ($(Get-CompareSideLabel $p.A)) with B ($(Get-CompareSideLabel $p.B)). Nothing is changed in either workspace."
        if ($type -ne "Dataflow" -and [string]::IsNullOrWhiteSpace($FabricToken)) { throw "No Fabric token was handed to the comparison. Sign in and try again." }
        if (($p.IncludeDataflows -or $type -eq "Dataflow") -and [string]::IsNullOrWhiteSpace($PowerBiToken)) { throw "No Power BI token was handed to the comparison. Sign in and try again." }

        if ([System.IO.Directory]::Exists($work)) { Remove-PbipFolder $work }
        [System.IO.Directory]::CreateDirectory($work) | Out-Null
        $state.phase = "downloading"
        Save-RebindStatus $writer
        $sections = New-Object System.Collections.ArrayList
        $sideInfo = { param($Side) [ordered]@{ name = [string]$Side.ItemName; workspaceName = [string]$Side.WorkspaceName } }

        # --- report
        if ($p.IncludeReport) {
            $section = New-CompareSection "report" "Report" (& $sideInfo $p.A) (& $sideInfo $p.B)
            [void]$sections.Add($section)
            try {
                foreach ($which in @("A", "B")) {
                    $side = $p.$which
                    $state.progress = "Downloading report $which"
                    Add-RebindLog $writer "Downloading report $which. A large report can take a few minutes."
                    $saved = Save-PbipItemDefinition -WorkspaceId ([string]$side.WorkspaceId) -ItemId ([string]$side.ItemId) -Type Report -Destination ([System.IO.Path]::Combine($work, $which, "report")) -Token $FabricToken -Name ([string]$side.ItemName)
                    Add-RebindLog $writer "  Report ${which}: $($saved.fileCount) files in $($saved.seconds) s."
                }
                $state.phase = "comparing"; $state.progress = "Comparing the reports"
                Save-RebindStatus $writer
                $compared = Compare-ReportFolders ([System.IO.Path]::Combine($work, "A", "report")) ([System.IO.Path]::Combine($work, "B", "report"))
                $section.counts = $compared.counts; $section.groups = $compared.groups
            } catch {
                $section.status = "failed"; $section.message = Get-RebindSafeText $_.Exception.Message 600
                Add-RebindLog $writer "WARNING: $($section.message)"
            }
        }

        # --- semantic model (also downloaded, without being compared, when only its
        # dataflows are wanted: the model says which dataflows it reads)
        $needModel = $p.IncludeModel -or ($p.IncludeDataflows -and $type -ne "Dataflow")
        $modelFolders = @{}
        $modelSection = $null
        if ($needModel) {
            $modelA = [ordered]@{ name = [string]$p.A.ModelName; workspaceName = $(if ([string]$p.A.ModelWorkspaceId -eq [string]$p.A.WorkspaceId) { [string]$p.A.WorkspaceName } else { "another workspace" }) }
            $modelB = [ordered]@{ name = [string]$p.B.ModelName; workspaceName = $(if ([string]$p.B.ModelWorkspaceId -eq [string]$p.B.WorkspaceId) { [string]$p.B.WorkspaceName } else { "another workspace" }) }
            $modelSection = New-CompareSection "model" "Semantic model" $modelA $modelB
            if ($p.IncludeModel) { [void]$sections.Add($modelSection) }
            try {
                foreach ($which in @("A", "B")) {
                    if (-not (Test-RebindGuidText $p.$which.ModelId)) { throw "The semantic model of report $which could not be identified." }
                }
                if ([string]$p.A.ModelId -eq [string]$p.B.ModelId) { throw "SAME_MODEL" }
                $state.phase = "downloading"
                foreach ($which in @("A", "B")) {
                    $side = $p.$which
                    $name = if ($side.ModelName) { [string]$side.ModelName } else { [string]$side.ModelId }
                    $state.progress = "Downloading semantic model $which"
                    Add-RebindLog $writer "Downloading semantic model $which ('$name')."
                    $folder = [System.IO.Path]::Combine($work, $which, "model")
                    $saved = Save-PbipItemDefinition -WorkspaceId ([string]$side.ModelWorkspaceId) -ItemId ([string]$side.ModelId) -Type SemanticModel -Destination $folder -Token $FabricToken -Name $name
                    $modelFolders[$which] = $folder
                    Add-RebindLog $writer "  Semantic model ${which}: $($saved.fileCount) files in $($saved.seconds) s."
                }
                if ($p.IncludeModel) {
                    $state.phase = "comparing"; $state.progress = "Comparing the semantic models"
                    Save-RebindStatus $writer
                    $compared = Compare-ModelFolders $modelFolders["A"] $modelFolders["B"]
                    $modelSection.counts = $compared.counts; $modelSection.groups = $compared.groups
                }
            } catch {
                if ($_.Exception.Message -eq "SAME_MODEL") {
                    $modelSection.status = "skipped"
                    $modelSection.message = "Both sides use the same semantic model, so there is nothing to compare."
                } else {
                    $modelSection.status = "failed"
                    $modelSection.message = Get-RebindSafeText $_.Exception.Message 600
                }
                Add-RebindLog $writer "NOTE: $($modelSection.message)"
            }
        }

        # --- dataflows
        if ($p.IncludeDataflows -or $type -eq "Dataflow") {
            $section = New-CompareSection "dataflows" "Dataflows" $null $null
            [void]$sections.Add($section)
            if ($type -ne "Dataflow" -and $modelSection.status -eq "skipped") {
                $section.status = "skipped"
                $section.message = "Both sides use the same semantic model, so they read the same dataflows."
            } else { try {
                $pairs = New-Object System.Collections.ArrayList
                if ($type -eq "Dataflow") {
                    [void]$pairs.Add([ordered]@{
                        name = [string]$p.A.ItemName
                        A = [pscustomobject]@{ id = [string]$p.A.ItemId; workspaceId = [string]$p.A.WorkspaceId; name = [string]$p.A.ItemName }
                        B = [pscustomobject]@{ id = [string]$p.B.ItemId; workspaceId = [string]$p.B.WorkspaceId; name = [string]$p.B.ItemName }
                    })
                } elseif ($modelSection.status -eq "failed") {
                    throw "The dataflows are found through the semantic models, which could not be downloaded: $($modelSection.message)"
                } else {
                    $lists = @{}
                    $found = @{}
                    foreach ($which in @("A", "B")) {
                        $state.progress = "Finding the dataflows of semantic model $which"
                        $named = New-Object System.Collections.ArrayList
                        foreach ($reference in @(Get-CompareModelDataflows $modelFolders[$which])) {
                            $workspaceKey = [string]$reference.workspaceId
                            if (-not $lists.ContainsKey($workspaceKey)) {
                                try { $lists[$workspaceKey] = @(Get-CompareDataflowList -WorkspaceId $workspaceKey -Token $PowerBiToken) } catch {
                                    $lists[$workspaceKey] = @()
                                    [void]$section.messages.Add("The dataflows of workspace $workspaceKey could not be listed: $(Get-RebindSafeText $_.Exception.Message 300)")
                                }
                            }
                            $match = @($lists[$workspaceKey] | Where-Object { $_.id -eq ([string]$reference.id).ToLowerInvariant() }) | Select-Object -First 1
                            $name = if ($match) { [string]$match.name } else { [string]$reference.id }
                            [void]$named.Add([pscustomobject]@{ id = ([string]$reference.id).ToLowerInvariant(); workspaceId = $workspaceKey; name = $name; known = [bool]$match })
                        }
                        $found[$which] = $named
                        Add-RebindLog $writer "Semantic model $which reads $($named.Count) dataflow(s)."
                    }
                    $usedB = @{}
                    foreach ($left in $found["A"]) {
                        $right = @($found["B"] | Where-Object { -not $usedB.ContainsKey($_.id) -and $_.known -and $left.known -and $_.name -ieq $left.name }) | Select-Object -First 1
                        if ($right) { $usedB[$right.id] = $true }
                        [void]$pairs.Add([ordered]@{ name = $left.name; A = $left; B = $right })
                    }
                    foreach ($right in $found["B"]) {
                        if (-not $usedB.ContainsKey($right.id)) { [void]$pairs.Add([ordered]@{ name = $right.name; A = $null; B = $right }) }
                    }
                }

                $rows = New-Object System.Collections.ArrayList
                $order = New-Object System.Collections.ArrayList
                $index = 0
                foreach ($pair in $pairs) {
                    $index++
                    $group = "Dataflow '$($pair.name)'"
                    [void]$order.Add($group)
                    if ($null -eq $pair.A -or $null -eq $pair.B) {
                        $change = if ($pair.A) { "Only in A" } else { "Only in B" }
                        [void]$rows.Add([ordered]@{ key = "dataflow $($pair.name)"; group = $group; kind = "Dataflow"; label = "Dataflow '$($pair.name)'"; change = $change; what = @("whole dataflow"); idsOnly = $false; details = @(); pageId = "" })
                        continue
                    }
                    if ($pair.A.id -eq $pair.B.id) {
                        [void]$section.messages.Add("Both sides read the same dataflow '$($pair.name)'.")
                        continue
                    }
                    $texts = @{}
                    try {
                        foreach ($which in @("A", "B")) {
                            $state.progress = "Reading dataflow $index of $($pairs.Count) ($which)"
                            Save-RebindStatus $writer
                            Add-RebindLog $writer "Reading dataflow '$($pair.name)' $which."
                            $texts[$which] = Get-CompareDataflowDefinition -WorkspaceId $pair.$which.workspaceId -DataflowId $pair.$which.id -Token $PowerBiToken -Name $pair.name
                        }
                        $state.phase = "comparing"
                        foreach ($row in (Compare-DataflowDefinitions $texts["A"] $texts["B"] $group)) { [void]$rows.Add($row) }
                    } catch {
                        [void]$section.messages.Add("Dataflow '$($pair.name)': $(Get-RebindSafeText $_.Exception.Message 400)")
                    }
                }
                if ($pairs.Count -eq 0) { [void]$section.messages.Add("Neither semantic model reads a dataflow.") }
                $section.counts = Get-CompareCounts $rows
                $section.groups = @(New-CompareGroups $rows @($order))
            } catch {
                $section.status = "failed"; $section.message = Get-RebindSafeText $_.Exception.Message 600
                Add-RebindLog $writer "NOTE: $($section.message)"
            } }
        }
        foreach ($section in $sections) { $section.messages = @($section.messages) }

        $result = [ordered]@{
            operationId = $OperationId
            itemType = $type
            a = (& $sideInfo $p.A)
            b = (& $sideInfo $p.B)
            finishedAt = (Get-Date).ToUniversalTime().ToString("o")
            sections = @($sections)
        }
        Write-RebindJsonAtomic -Path $ResultFile -Json (ConvertTo-Json -InputObject $result -Depth 14 -Compress)
        $state.summary = @(foreach ($section in $sections) {
            [ordered]@{ id = $section.id; title = $section.title; status = $section.status; counts = $section.counts }
        })
        $compared = @($sections | Where-Object { $_.status -eq "compared" })
        if ($sections.Count -and $compared.Count -eq 0 -and @($sections | Where-Object { $_.status -eq "failed" }).Count) {
            throw (@($sections | Where-Object { $_.status -eq "failed" } | ForEach-Object { $_.message }) -join " ")
        }
        $state.progress = ""
        Add-RebindLog $writer "=== COMPARED ==="
        foreach ($section in $sections) {
            if ($section.status -ne "compared") { Add-RebindLog $writer "$($section.title): $($section.status). $($section.message)"; continue }
            $c = $section.counts
            Add-RebindLog $writer "$($section.title): $($c.changed) changed, $($c.onlyInA) only in A, $($c.onlyInB) only in B, $($c.idsOnly) that differ only in IDs."
        }
        Add-RebindLog $writer "Nothing was saved: the downloaded definitions were deleted."
        Set-RebindPhase $writer "done"
        return 0
    } catch {
        $message = Get-RebindSafeText $_.Exception.Message 1000
        Write-RebindErrorLog $ErrorLogPath "Compare $OperationId failed: $message"
        try {
            $state.error = $message
            $state.progress = ""
            Add-RebindLog $writer "=== FAILED ==="
            Add-RebindLog $writer $message
            Set-RebindPhase $writer "failed"
        } catch { }
        return 0
    } finally {
        $state.finishedAt = (Get-Date).ToUniversalTime().ToString("o")
        if ([System.IO.Directory]::Exists($work)) {
            try { Remove-PbipFolder $work } catch {
                try { Add-RebindLog $writer "WARNING: the temporary folder could not be deleted: $work" } catch { }
            }
        }
        try { Save-RebindStatus $writer } catch { }
        $lock.Dispose()
    }
}

function Initialize-CompareStatus {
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
            Set-CompareInterruptedState -StatusFile $Paths.StatusFile -State $status.State
            return "Interrupted"
        }
        return "Kept"
    } finally {
        $lock.Dispose()
    }
}

function Set-CompareInterruptedState {
    param([Parameter(Mandatory = $true)][string]$StatusFile, [Parameter(Mandatory = $true)][object]$State)

    Set-RebindStateValue $State "running" $false
    Set-RebindStateValue $State "phase" "failed"
    Set-RebindStateValue $State "interrupted" $true
    Set-RebindStateValue $State "error" "The comparison stopped before it finished. Start it again."
    Write-RebindJsonAtomic -Path $StatusFile -Value $State
}

function Get-CompareStatusResponse {
    # Status for the page. A record marked running whose worker is gone is converted to
    # "interrupted" once, under the lock.
    param([Parameter(Mandatory = $true)][hashtable]$Paths)

    $status = Read-RebindStatus -Path $Paths.StatusFile
    if (-not $status.Exists) { return @{ StatusCode = 200; Body = @{ operationId = ""; phase = "idle"; running = $false; error = ""; logs = @() } } }
    if (-not $status.Readable) { return @{ StatusCode = 503; Body = @{ ok = $false; phase = "unknown"; error = "The comparison status could not be read" } } }
    $state = $status.State
    if ($state.running -eq $true) {
        $lock = Enter-RebindLock -Path $Paths.LockFile -OperationId "status" -Kind "server"
        if ($null -ne $lock) {
            try {
                $again = Read-RebindStatus -Path $Paths.StatusFile
                if ($again.Readable -and $again.State -and $again.State.running -eq $true -and [string]$again.State.operationId -eq [string]$state.operationId) {
                    Set-CompareInterruptedState -StatusFile $Paths.StatusFile -State $again.State
                }
                if ($again.Readable -and $again.State) { $state = $again.State }
            } finally {
                $lock.Dispose()
            }
        }
    }
    return @{ StatusCode = 200; Body = $state }
}

function Get-CompareResultText {
    # The result of the given finished run as JSON text, or an error. The path is fixed by
    # the server; the request only names the operation, which must match the status.
    param([Parameter(Mandatory = $true)][hashtable]$Paths, [AllowNull()][string]$OperationId)

    $id = ([string]$OperationId).Trim()
    if ($id -notmatch '^[0-9a-f]{32}$') { return @{ StatusCode = 400; Error = "Unknown comparison." } }
    $status = Read-RebindStatus -Path $Paths.StatusFile
    if (-not $status.Readable -or [string]$status.State.operationId -ne $id) { return @{ StatusCode = 404; Error = "This comparison is no longer available. Run it again." } }
    if ($status.State.running -eq $true) { return @{ StatusCode = 409; Error = "The comparison is still running." } }
    if (-not [System.IO.File]::Exists($Paths.ResultFile)) { return @{ StatusCode = 404; Error = "This comparison has no result. Run it again." } }
    $text = Read-RebindSharedText -Path $Paths.ResultFile
    if ($text -notmatch ('"operationId":"' + $id + '"')) { return @{ StatusCode = 404; Error = "This comparison is no longer available. Run it again." } }
    return @{ StatusCode = 200; Text = $text }
}
