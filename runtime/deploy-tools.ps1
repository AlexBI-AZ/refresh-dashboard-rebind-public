# Installs what the Deploy tab needs, for the current Windows user only and without admin
# rights: a Python 3.9 to 3.14 (when none is installed) and the panel's own environment
# %LOCALAPPDATA%\PowerBIControlPanel\deploy-venv with the fabric-cicd version pinned in
# runtime\deploy-requirements.txt.
#
# Python comes from winget first (package Python.Python.3.13, user scope) and, when winget is
# missing or fails, from the python.org installer, which is checked for a valid Python
# Software Foundation signature before it runs. The panel does not need Python on PATH: it
# finds its environment by the fixed path above.
#
# setup.ps1 and runtime\Install-DeployTools.ps1 dot-source this file. Each step is its own
# function so setup can report it in a dry run and the tests can replace it.
#
# Windows PowerShell 5.1. Keep this file ASCII-only.

. (Join-Path $PSScriptRoot "deploy-core.ps1")

$script:DeployPythonMinor = @{ Min = 9; Max = 14 }
$script:DeployPythonWingetId = "Python.Python.3.13"
$script:DeployPythonOrgVersion = "3.13.17"
$script:DeployPythonSigner = "Python Software Foundation"

function Get-DeployEnvironmentPaths {
    $root = [System.IO.Path]::Combine([Environment]::GetFolderPath("LocalApplicationData"), "PowerBIControlPanel", "deploy-venv")
    return [pscustomobject]@{
        Root = $root
        Python = [System.IO.Path]::Combine($root, "Scripts", "python.exe")
        Requirements = Join-Path $PSScriptRoot "deploy-requirements.txt"
    }
}

function Get-DeployBasePythonCandidates {
    # Every place a usable Python may be, in order: the py launcher, python.exe on PATH (not
    # the Microsoft Store alias, which opens the Store), the per-user and machine registrations
    # every python.org and winget install writes (PEP 514), and the default per-user folders.
    $candidates = New-Object System.Collections.ArrayList
    $launcher = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($launcher) { [void]$candidates.Add([pscustomobject]@{ Path = $launcher.Source; Prefix = "-3 " }) }
    foreach ($command in @(Get-Command python.exe -CommandType Application -All -ErrorAction SilentlyContinue)) {
        if ($command.Source -notmatch '\\WindowsApps\\') { [void]$candidates.Add([pscustomobject]@{ Path = $command.Source; Prefix = "" }) }
    }
    foreach ($hive in @("HKCU:\Software\Python\PythonCore", "HKLM:\Software\Python\PythonCore", "HKLM:\Software\WOW6432Node\Python\PythonCore")) {
        foreach ($key in @(Get-ChildItem -LiteralPath $hive -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending)) {
            $install = Get-ItemProperty -LiteralPath (Join-Path $key.PSPath "InstallPath") -ErrorAction SilentlyContinue
            if (-not $install) { continue }
            $exe = [string]$install.ExecutablePath
            if (-not $exe -and $install.'(default)') { $exe = Join-Path ([string]$install.'(default)') "python.exe" }
            if ($exe) { [void]$candidates.Add([pscustomobject]@{ Path = $exe; Prefix = "" }) }
        }
    }
    $programs = Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Programs\Python"
    foreach ($folder in @(Get-ChildItem -LiteralPath $programs -Directory -Filter "Python3*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        [void]$candidates.Add([pscustomobject]@{ Path = (Join-Path $folder.FullName "python.exe"); Prefix = "" })
    }
    $seen = @{}
    return @($candidates | Where-Object {
        $key = ($_.Prefix + "|" + $_.Path).ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return $false }
        $seen[$key] = $true
        return [System.IO.File]::Exists($_.Path)
    })
}

function Find-DeployBasePython {
    # The first Python 3.9 to 3.14 that runs, or $null. Read-only.
    foreach ($candidate in @(Get-DeployBasePythonCandidates)) {
        try {
            $run = Invoke-DeployProcess -FilePath $candidate.Path -Arguments ($candidate.Prefix + "-c ""import sys; print('%d.%d.%d' % sys.version_info[:3])""") -TimeoutSeconds 30
        } catch { continue }
        $version = ([string]$run.StdOut).Trim()
        if ($run.ExitCode -ne 0 -or $version -notmatch '^(\d+)\.(\d+)\.\d+$') { continue }
        if ([int]$Matches[1] -eq 3 -and [int]$Matches[2] -ge $script:DeployPythonMinor.Min -and [int]$Matches[2] -le $script:DeployPythonMinor.Max) {
            return [pscustomobject]@{ Path = $candidate.Path; Prefix = $candidate.Prefix; Version = $version }
        }
    }
    return $null
}

function Install-DeployPythonWithWinget {
    # Python for the current user through winget. Returns $true when winget ran and reported
    # success; the caller looks for the new Python either way. winget prints to the console.
    $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $winget) { throw "winget is not available on this PC." }
    $arguments = @("install", "--id", $script:DeployPythonWingetId, "--exact", "--source", "winget", "--scope", "user",
        "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity")
    & $winget.Source @arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "winget ended with exit code $LASTEXITCODE." }
    return $true
}

function Get-DeployPythonOrgInstallerUrl {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $suffix = switch -Regex ([string]$arch) { '^ARM64$' { "-arm64" } '^AMD64$' { "-amd64" } default { "" } }
    $version = $script:DeployPythonOrgVersion
    return "https://www.python.org/ftp/python/$version/python-$version$suffix.exe"
}

function Test-DeployPythonInstallerSignature {
    # Throws unless the file carries a valid Authenticode signature of the Python Software
    # Foundation. Nothing unsigned or signed by anyone else is ever started.
    param([Parameter(Mandatory = $true)][string]$Path)

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne "Valid") { throw "The downloaded Python installer has no valid signature ($($signature.Status))." }
    $subject = [string]$signature.SignerCertificate.Subject
    if ($subject -notmatch [regex]::Escape($script:DeployPythonSigner)) { throw "The downloaded Python installer is signed by '$subject', not by the $($script:DeployPythonSigner)." }
}

function Install-DeployPythonFromPythonOrg {
    # Downloads the python.org installer, checks its signature, and installs Python for the
    # current user without shortcuts, file associations or PATH changes. The installer file
    # is removed afterwards.
    $url = Get-DeployPythonOrgInstallerUrl
    $folder = Join-Path ([System.IO.Path]::GetTempPath()) ("PowerBIControlPanel-python-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $installer = Join-Path $folder ([System.IO.Path]::GetFileName($url))
    try {
        $ProgressPreference = "SilentlyContinue"
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $proxy = [System.Net.WebRequest]::DefaultWebProxy
        if ($proxy) { $proxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials }
        Invoke-WebRequest -Uri $url -OutFile $installer -UseBasicParsing -ErrorAction Stop
        Test-DeployPythonInstallerSignature -Path $installer
        $options = "/quiet InstallAllUsers=0 PrependPath=0 Include_launcher=0 Include_test=0 Include_doc=0 Shortcuts=0 AssociateFiles=0"
        $process = Start-Process -FilePath $installer -ArgumentList $options -Wait -PassThru -WindowStyle Hidden
        if ($process.ExitCode -ne 0 -and $process.ExitCode -ne 3010) { throw "The Python installer ended with exit code $($process.ExitCode)." }
        return $true
    } finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-DeployEnvironment {
    # python -m venv into the panel's folder.
    param([Parameter(Mandatory = $true)][object]$BasePython)

    $paths = Get-DeployEnvironmentPaths
    $run = Invoke-DeployProcess -FilePath $BasePython.Path -Arguments ($BasePython.Prefix + "-m venv " + (ConvertTo-RebindProcessArgument $paths.Root)) -TimeoutSeconds 300
    if ($run.ExitCode -ne 0) { throw "The Python environment could not be created: $(([string]$run.StdErr).Trim())" }
}

function Install-DeployFabricCicd {
    # pip install -r runtime\deploy-requirements.txt into the panel's environment.
    $paths = Get-DeployEnvironmentPaths
    $run = Invoke-DeployProcess -FilePath $paths.Python -Arguments ("-m pip install --disable-pip-version-check --quiet -r " + (ConvertTo-RebindProcessArgument $paths.Requirements)) -TimeoutSeconds 900
    if ($run.ExitCode -ne 0) {
        $detail = ([string]$run.StdErr + " " + [string]$run.StdOut).Trim()
        if ($detail.Length -gt 600) { $detail = $detail.Substring($detail.Length - 600) }
        throw "pip could not install fabric-cicd: $detail"
    }
}

function Test-DeployEnvironmentRuns {
    # $true when the environment's python.exe starts. An environment whose base Python was
    # uninstalled still has python.exe but cannot start it.
    $paths = Get-DeployEnvironmentPaths
    if (-not [System.IO.File]::Exists($paths.Python)) { return $false }
    try {
        $run = Invoke-DeployProcess -FilePath $paths.Python -Arguments "-c ""import sys""" -TimeoutSeconds 60
        return ($run.ExitCode -eq 0)
    } catch { return $false }
}

function Remove-DeployEnvironment {
    $paths = Get-DeployEnvironmentPaths
    if (Test-Path -LiteralPath $paths.Root) { Remove-Item -LiteralPath $paths.Root -Recurse -Force -ErrorAction Stop }
}

function Invoke-DeployToolsInstall {
    # Makes Deploy ready: keeps a working setup, otherwise installs Python when none is found
    # (winget, then python.org), creates the panel's environment and installs fabric-cicd.
    #   -Change { param($Description, $Action) ... }  runs (or, in a dry run, only reports)
    #                                                 one change; setup passes its own.
    #   -Note   { param($Text) ... }                  prints a progress or warning line.
    # Returns Status (OK, WARN or FAIL) and Message; nothing here prints by itself.
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Change,
        [scriptblock]$Note = { param($Text) },
        [switch]$DryRun
    )

    $paths = Get-DeployEnvironmentPaths
    $info = Get-DeployPythonInfo
    if ($info.available -and ($info.source -ne "panel environment" -or -not $info.warning)) {
        $message = "Python $($info.pythonVersion) ($($info.source)) has fabric-cicd $($info.fabricCicdVersion)"
        if ($info.warning) { return [pscustomobject]@{ Status = "WARN"; Message = "$message. $($info.warning)" } }
        return [pscustomobject]@{ Status = "OK"; Message = $message }
    }

    $environmentRuns = Test-DeployEnvironmentRuns
    if (-not $environmentRuns) {
        if (Test-Path -LiteralPath $paths.Root) {
            & $Change "remove the Deploy environment that no longer starts ($($paths.Root))" { Remove-DeployEnvironment } | Out-Null
        }
        $base = Find-DeployBasePython
        if ($null -eq $base) {
            $reasons = New-Object System.Collections.Generic.List[string]
            if (-not $DryRun) { & $Note "No Python 3.$($script:DeployPythonMinor.Min) to 3.$($script:DeployPythonMinor.Max) was found. Installing Python for the current user (no admin rights needed); this takes a few minutes." }
            try {
                & $Change "install Python 3.13 for the current user with winget ($($script:DeployPythonWingetId))" { Install-DeployPythonWithWinget } | Out-Null
                if (-not $DryRun) { $base = Find-DeployBasePython }
                if (-not $DryRun -and $null -eq $base) { $reasons.Add("winget finished, but no Python 3.9 to 3.14 was found afterwards") }
            } catch {
                $reasons.Add("winget: $(Get-RebindSafeText $_.Exception.Message 200)")
            }
            if (-not $DryRun -and $null -eq $base) {
                & $Note "winget did not install Python ($($reasons[$reasons.Count - 1])). Trying the python.org installer."
                try {
                    & $Change "install Python $($script:DeployPythonOrgVersion) for the current user from python.org" { Install-DeployPythonFromPythonOrg } | Out-Null
                    $base = Find-DeployBasePython
                    if ($null -eq $base) { $reasons.Add("the python.org installer finished, but no Python 3.9 to 3.14 was found afterwards") }
                } catch {
                    $reasons.Add("python.org: $(Get-RebindSafeText $_.Exception.Message 200)")
                }
            }
            if ($DryRun) {
                & $Change "if winget fails, install Python $($script:DeployPythonOrgVersion) for the current user from python.org" { } | Out-Null
                $base = [pscustomobject]@{ Path = ""; Prefix = ""; Version = "3.13" }
            }
            if ($null -eq $base) {
                return [pscustomobject]@{ Status = "FAIL"; Message = "Python could not be installed ($($reasons -join '; ')). Install Python 3.13 for your user from https://www.python.org/downloads/windows/, then run setup again. Refresh and Rebind work without it." }
            }
        }
        try {
            $basePython = $base
            & $Change "create the Deploy Python environment $($paths.Root) with Python $($base.Version)" { New-DeployEnvironment -BasePython $basePython } | Out-Null
        } catch {
            return [pscustomobject]@{ Status = "FAIL"; Message = (Get-RebindSafeText $_.Exception.Message 400) }
        }
    }

    try {
        if (-not $DryRun) { & $Note "Installing fabric-cicd $($script:DeployFabricCicdVersion) from PyPI; this takes about a minute." }
        & $Change "install fabric-cicd $($script:DeployFabricCicdVersion) into the Deploy environment" { Install-DeployFabricCicd } | Out-Null
    } catch {
        return [pscustomobject]@{ Status = "FAIL"; Message = "$(Get-RebindSafeText $_.Exception.Message 700) Check the internet connection or a proxy, then run setup again." }
    }
    if ($DryRun) { return [pscustomobject]@{ Status = "OK"; Message = "dry run" } }

    $info = Get-DeployPythonInfo
    if (-not $info.available) {
        return [pscustomobject]@{ Status = "FAIL"; Message = "Installed, but the check still fails: $($info.error)" }
    }
    $message = "Python $($info.pythonVersion) ($($info.source)) has fabric-cicd $($info.fabricCicdVersion)"
    if ($info.warning) { return [pscustomobject]@{ Status = "WARN"; Message = "$message. $($info.warning)" } }
    return [pscustomobject]@{ Status = "OK"; Message = $message }
}
