<#
.SYNOPSIS
Installs OBS Game Replay Automation into an installed copy of OBS Studio.

.DESCRIPTION
Detects the standard Windows OBS Studio installation, installs the Lua script
and sidecar config, installs the release updater, prompts for the replay output
folder, and migrates the configured Game Capture source to the safe direct-hook
default while OBS is closed. A fresh install also adds the script to the current
OBS scene collection unless -SkipScriptRegistration is supplied. Existing
config settings are preserved during upgrades unless -OverwriteConfig is supplied.
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$ObsRoot,
    [string]$ScriptsDir,
    [string]$OutputRoot,
    [string]$ObsConfigRoot,
    [string]$SettingsDir,
    [string]$SetupAppDir,
    [switch]$OverwriteConfig,
    [switch]$EnableUpdateChecks,
    [switch]$DisableUpdateChecks,
    [switch]$NoStartMenuShortcut,
    [switch]$NonInteractive,
    [switch]$SkipScriptRegistration,
    [string]$ScriptRegistrationResultFile
)

# A child Windows PowerShell process may inherit PowerShell 7's module paths
# from the updater. Resolve this host's bundled commands before inherited ones.
$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') + [IO.Path]::PathSeparator + $env:PSModulePath
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'installation.ps1')

function ConvertTo-AbsolutePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [string]$Label
    )

    $value = [Environment]::ExpandEnvironmentVariables($Path.Trim())
    if ($value.Length -ge 2 -and $value[0] -eq '"' -and $value[$value.Length - 1] -eq '"') {
        $value = $value.Substring(1, $value.Length - 2).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "$Label cannot be empty."
    }
    if ($value -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+)') {
        throw "$Label must be an absolute path: $value"
    }

    return [System.IO.Path]::GetFullPath($value)
}

function Get-ScriptsDirFromObsRoot {
    param([Parameter(Mandatory = $true)][string]$Root)

    $installRoot = ConvertTo-AbsolutePath -Path $Root -Label "OBS install folder"
    # Keep existing script references/config/updater shortcuts valid on upgrade.
    $legacy = Join-Path $installRoot 'data\obs-plugins\frontend-tools\scripts'
    if (Test-Path -LiteralPath (Join-Path $legacy 'game-replay-auto.lua') -PathType Leaf) {
        return $legacy
    }
    # Lua scripts load by absolute path, independently of OBS's native plugin
    # loader. Do not depend on frontend-tools moving into core in OBS 33+.
    return (Join-Path $installRoot 'data\scripts\obs-game-replay-automation')
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ProgramFilesRoots {
    $roots = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in @(
        $env:ProgramFiles,
        [Environment]::GetEnvironmentVariable("ProgramFiles(x86)")
    )) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            $roots.Add([System.IO.Path]::GetFullPath($candidate)) | Out-Null
        }
    }
    return $roots
}

function Test-IsProgramFilesPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    foreach ($root in Get-ProgramFilesRoots) {
        $fullRoot = $root.TrimEnd('\')
        if ([string]::Equals($fullPath, $fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
        if ($fullPath.StartsWith($fullRoot + "\", [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Add-ObsRootCandidate {
    param(
        [System.Collections.Generic.List[string]]$Candidates,
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }

    try {
        $fullPath = ConvertTo-AbsolutePath -Path $Path -Label "OBS install folder"
    } catch {
        return
    }

    $obsExecutable = Join-Path $fullPath "bin\64bit\obs64.exe"
    if (-not (Test-Path -LiteralPath $obsExecutable -PathType Leaf)) {
        return
    }

    foreach ($candidate in $Candidates) {
        if ([string]::Equals($candidate, $fullPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            return
        }
    }
    $Candidates.Add($fullPath) | Out-Null
}

function Get-OptionalPropertyValue {
    param(
        [Parameter(Mandatory = $true)]
        [object]$InputObject,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Get-InstalledObsRoots {
    $candidates = [System.Collections.Generic.List[string]]::new()
    $uninstallLocations = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )

    foreach ($location in $uninstallLocations) {
        $entries = Get-ItemProperty -Path $location -ErrorAction SilentlyContinue |
            Where-Object { (Get-OptionalPropertyValue -InputObject $_ -Name "DisplayName") -eq "OBS Studio" }
        foreach ($entry in $entries) {
            $installLocation = Get-OptionalPropertyValue -InputObject $entry -Name "InstallLocation"
            $displayIcon = Get-OptionalPropertyValue -InputObject $entry -Name "DisplayIcon"
            $uninstallString = Get-OptionalPropertyValue -InputObject $entry -Name "UninstallString"
            Add-ObsRootCandidate -Candidates $candidates -Path $installLocation

            if (-not [string]::IsNullOrWhiteSpace($displayIcon)) {
                $iconPath = ([string]$displayIcon).Trim().Trim('"')
                $iconPath = ($iconPath -split ",")[0].Trim().Trim('"')
                if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
                    $rootFromIcon = [System.IO.Path]::GetFullPath((Join-Path (Split-Path $iconPath -Parent) "..\.."))
                    Add-ObsRootCandidate -Candidates $candidates -Path $rootFromIcon
                }
            }

            if (-not [string]::IsNullOrWhiteSpace($uninstallString)) {
                $uninstallPath = ([string]$uninstallString).Trim()
                if ($uninstallPath -match '^"([^"]+)"') {
                    $uninstallPath = $Matches[1]
                } else {
                    $uninstallPath = ($uninstallPath -split "\s+")[0]
                }
                if (Test-Path -LiteralPath $uninstallPath -PathType Leaf) {
                    Add-ObsRootCandidate -Candidates $candidates -Path (Split-Path $uninstallPath -Parent)
                }
            }
        }
    }

    foreach ($programFilesRoot in Get-ProgramFilesRoots) {
        Add-ObsRootCandidate -Candidates $candidates -Path (Join-Path $programFilesRoot "obs-studio")
    }
    return $candidates
}

function Get-InstallTarget {
    if (-not [string]::IsNullOrWhiteSpace($ScriptsDir)) {
        return (ConvertTo-AbsolutePath -Path $ScriptsDir -Label "OBS scripts folder")
    }
    if (-not [string]::IsNullOrWhiteSpace($ObsRoot)) {
        $explicitRoot = ConvertTo-AbsolutePath -Path $ObsRoot -Label "OBS install folder"
        if (-not (Test-Path -LiteralPath (Join-Path $explicitRoot "bin\64bit\obs64.exe") -PathType Leaf)) {
            throw "OBS Studio was not found in: $explicitRoot"
        }
        return (Get-ScriptsDirFromObsRoot -Root $explicitRoot)
    }

    $installedRoots = @(Get-InstalledObsRoots)
    if ($installedRoots.Count -eq 1) {
        return (Get-ScriptsDirFromObsRoot -Root $installedRoots[0])
    }
    if ($installedRoots.Count -gt 1) {
        if ($NonInteractive) {
            return (Get-ScriptsDirFromObsRoot -Root $installedRoots[0])
        }

        Write-Host "Multiple installed copies of OBS Studio were found:"
        for ($index = 0; $index -lt $installedRoots.Count; $index++) {
            Write-Host ("  {0}. {1}" -f ($index + 1), $installedRoots[$index])
        }
        do {
            $choice = Read-Host "Choose the OBS installation"
            $selectedIndex = 0
            $validChoice = [int]::TryParse($choice, [ref]$selectedIndex) -and
                $selectedIndex -ge 1 -and
                $selectedIndex -le $installedRoots.Count
            if (-not $validChoice) {
                Write-Warning "Enter a number from 1 to $($installedRoots.Count)."
            }
        } until ($validChoice)
        return (Get-ScriptsDirFromObsRoot -Root $installedRoots[$selectedIndex - 1])
    }

    if ($NonInteractive) {
        throw "No installed copy of OBS Studio was detected. Supply -ObsRoot or -ScriptsDir."
    }

    $defaultObsRoot = Join-Path $env:ProgramFiles "obs-studio"
    Write-Host "No installed copy of OBS Studio was detected automatically."
    $enteredRoot = Read-Host "OBS Studio install folder [$defaultObsRoot]"
    if ([string]::IsNullOrWhiteSpace($enteredRoot)) {
        $enteredRoot = $defaultObsRoot
    }
    $enteredRoot = ConvertTo-AbsolutePath -Path $enteredRoot -Label "OBS install folder"
    if (-not (Test-Path -LiteralPath (Join-Path $enteredRoot "bin\64bit\obs64.exe") -PathType Leaf)) {
        throw "OBS Studio was not found in: $enteredRoot"
    }
    return (Get-ScriptsDirFromObsRoot -Root $enteredRoot)
}

function ConvertTo-PowerShellLiteral {
    param([Parameter(Mandatory = $true)][string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

function Restart-Elevated {
    param([Parameter(Mandatory = $true)][string]$ResolvedScriptsDir)

    $hostExecutable = (Get-Process -Id $PID).Path
    if ([string]::IsNullOrWhiteSpace($hostExecutable)) {
        $hostExecutable = "powershell.exe"
    }

    $commandParts = @(
        "&",
        (ConvertTo-PowerShellLiteral -Value $PSCommandPath),
        "-ScriptsDir", (ConvertTo-PowerShellLiteral -Value $ResolvedScriptsDir)
    )
    if (-not [string]::IsNullOrWhiteSpace($OutputRoot)) {
        $commandParts += @("-OutputRoot", (ConvertTo-PowerShellLiteral -Value $OutputRoot))
    }
    if (-not [string]::IsNullOrWhiteSpace($ObsConfigRoot)) {
        $commandParts += @("-ObsConfigRoot", (ConvertTo-PowerShellLiteral -Value $ObsConfigRoot))
    }
    foreach ($entry in @(@('SettingsDir', $SettingsDir), @('SetupAppDir', $SetupAppDir))) {
        if (-not [string]::IsNullOrWhiteSpace($entry[1])) {
            $commandParts += @('-' + $entry[0], (ConvertTo-PowerShellLiteral -Value $entry[1]))
        }
    }
    if ($OverwriteConfig) {
        $commandParts += "-OverwriteConfig"
    }
    if ($EnableUpdateChecks) {
        $commandParts += "-EnableUpdateChecks"
    }
    if ($DisableUpdateChecks) {
        $commandParts += "-DisableUpdateChecks"
    }
    if ($NoStartMenuShortcut) {
        $commandParts += "-NoStartMenuShortcut"
    }
    if ($NonInteractive) {
        $commandParts += "-NonInteractive"
    }
    if ($SkipScriptRegistration) {
        $commandParts += "-SkipScriptRegistration"
    }
    if (-not [string]::IsNullOrWhiteSpace($ScriptRegistrationResultFile)) {
        $commandParts += @("-ScriptRegistrationResultFile", (ConvertTo-PowerShellLiteral -Value $ScriptRegistrationResultFile))
    }

    $encodedCommand = [Convert]::ToBase64String(
        [System.Text.Encoding]::Unicode.GetBytes(($commandParts -join " "))
    )
    $arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encodedCommand"

    Write-Host "Administrator permission is required to install into OBS Studio."
    $process = Start-Process -FilePath $hostExecutable -Verb RunAs -ArgumentList $arguments -Wait -PassThru
    exit $process.ExitCode
}

function Get-DefaultOutputRoot {
    $videos = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyVideos)
    if ([string]::IsNullOrWhiteSpace($videos)) {
        $videos = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
    }
    return (Join-Path $videos "OBS Replays")
}

function Get-ConfiguredOutputRoot {
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return $null
    }
    $content = [System.IO.File]::ReadAllText($ConfigPath)
    $matches = [regex]::Matches($content, '(?im)^\s*root_folder\s*=\s*(.*?)\s*$')
    if ($matches.Count -ne 1) {
        return $null
    }
    try {
        return (ConvertTo-AbsolutePath -Path $matches[0].Groups[1].Value -Label "Configured replay output folder")
    } catch {
        return $null
    }
}

function Assert-WritableFolder {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [string]$Label
    )

    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    $probe = Join-Path $Path (".obs-game-replay-setup-{0}.tmp" -f [guid]::NewGuid().ToString("N"))
    try {
        [System.IO.File]::WriteAllText($probe, "write test", [System.Text.UTF8Encoding]::new($false))
    } catch {
        $message = "$Label is not writable from this elevated session: $Path" +
            [Environment]::NewLine + $_.Exception.Message
        throw $message
    } finally {
        if (Test-Path -LiteralPath $probe -PathType Leaf) {
            Remove-Item -LiteralPath $probe -Force
        }
    }
}

function Select-OutputRoot {
    param([string]$ExistingConfigPath)

    if (-not [string]::IsNullOrWhiteSpace($OutputRoot)) {
        $selected = ConvertTo-AbsolutePath -Path $OutputRoot -Label "Replay output folder"
        Assert-WritableFolder -Path $selected -Label "Replay output folder"
        return $selected
    }

    $defaultRoot = Get-ConfiguredOutputRoot -ConfigPath $ExistingConfigPath
    if ([string]::IsNullOrWhiteSpace($defaultRoot)) {
        $defaultRoot = Get-DefaultOutputRoot
    }
    if ($NonInteractive) {
        $selected = ConvertTo-AbsolutePath -Path $defaultRoot -Label "Replay output folder"
        Assert-WritableFolder -Path $selected -Label "Replay output folder"
        return $selected
    }

    Write-Host ""
    Write-Host "Choose where OBS replay clips should be saved."
    Write-Host "A folder for each detected game will be created inside this location."
    do {
        $entered = Read-Host "Replay output folder [$defaultRoot]"
        if ([string]::IsNullOrWhiteSpace($entered)) {
            $entered = $defaultRoot
        }
        try {
            $selected = ConvertTo-AbsolutePath -Path $entered -Label "Replay output folder"
            Assert-WritableFolder -Path $selected -Label "Replay output folder"
            $valid = $true
        } catch {
            Write-Warning $_.Exception.Message
            $valid = $false
        }
    } until ($valid)
    return $selected
}

function New-ConfigBackup {
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    $backupPath = "$ConfigPath.bak"
    if (Test-Path -LiteralPath $backupPath) {
        $backupBase = "{0}.bak.{1}" -f $ConfigPath, (Get-Date -Format "yyyyMMdd-HHmmss")
        $backupPath = $backupBase
        $suffix = 1
        while (Test-Path -LiteralPath $backupPath) {
            $backupPath = "$backupBase.$suffix"
            $suffix++
        }
    }
    Copy-Item -LiteralPath $ConfigPath -Destination $backupPath -Force
    return $backupPath
}

function Get-ResolvedObsConfigRoot {
    if (-not [string]::IsNullOrWhiteSpace($ObsConfigRoot)) {
        return (ConvertTo-AbsolutePath -Path $ObsConfigRoot -Label "OBS configuration folder")
    }
    return (Join-Path $env:APPDATA "obs-studio")
}

function Get-ConfiguredGameCaptureSourceName {
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    $content = [System.IO.File]::ReadAllText($ConfigPath)
    $matches = [regex]::Matches($content, '(?im)^\s*game_capture_source\s*=\s*(.*?)\s*$')
    if ($matches.Count -gt 1) {
        throw "Config contains more than one game_capture_source line: $ConfigPath"
    }
    if ($matches.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($matches[0].Groups[1].Value)) {
        return $matches[0].Groups[1].Value.Trim()
    }
    return "Game Capture"
}

function Set-SafeGameCaptureHookDefaults {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigRoot,
        [Parameter(Mandatory = $true)]
        [string]$GameCaptureSourceName
    )

    $sceneDirectory = Join-Path $ConfigRoot "basic\scenes"
    $backupPaths = [System.Collections.Generic.List[string]]::new()
    $filesUpdated = 0
    $sourcesUpdated = 0
    if (-not (Test-Path -LiteralPath $sceneDirectory -PathType Container)) {
        return [pscustomobject]@{
            SceneDirectory = $sceneDirectory
            FilesUpdated = 0
            SourcesUpdated = 0
            BackupPaths = @()
        }
    }

    foreach ($scenePath in Get-ChildItem -LiteralPath $sceneDirectory -Filter "*.json" -File) {
        try {
            $collection = [System.IO.File]::ReadAllText($scenePath.FullName) | ConvertFrom-Json
        } catch {
            Write-Warning "Skipping unreadable OBS scene collection '$($scenePath.FullName)': $($_.Exception.Message)"
            continue
        }

        $matchingSources = @((Get-OptionalPropertyValue -InputObject $collection -Name 'sources') | Where-Object {
            $null -ne $_ -and (Get-OptionalPropertyValue -InputObject $_ -Name 'name') -eq $GameCaptureSourceName -and
            ((Get-OptionalPropertyValue -InputObject $_ -Name 'id') -eq "game_capture" -or
                (Get-OptionalPropertyValue -InputObject $_ -Name 'unversioned_id') -eq "game_capture")
        })
        $changedInFile = 0
        foreach ($source in $matchingSources) {
            $sourceChanged = $false
            if ($null -eq (Get-OptionalPropertyValue -InputObject $source -Name 'settings')) {
                $source | Add-Member -MemberType NoteProperty -Name "settings" -Value ([pscustomobject]@{}) -Force
            }
            $hookProperty = $source.settings.PSObject.Properties["anti_cheat_hook"]
            if ($null -eq $hookProperty) {
                $source.settings | Add-Member -MemberType NoteProperty -Name "anti_cheat_hook" -Value $false
                $sourceChanged = $true
            } elseif ([bool]$hookProperty.Value) {
                $hookProperty.Value = $false
                $sourceChanged = $true
            }
            $windowProperty = $source.settings.PSObject.Properties["window"]
            if ($null -eq $windowProperty) {
                $source.settings | Add-Member -MemberType NoteProperty -Name 'window' -Value ''
                $sourceChanged = $true
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$windowProperty.Value)) {
                $windowProperty.Value = ""
                $sourceChanged = $true
            }
            if ($sourceChanged) {
                $changedInFile++
            }
        }
        if ($changedInFile -eq 0) {
            continue
        }

        $backupPath = New-ConfigBackup -ConfigPath $scenePath.FullName
        $backupPaths.Add($backupPath) | Out-Null
        try {
            $updatedJson = $collection | ConvertTo-Json -Depth 100
            [System.IO.File]::WriteAllText(
                $scenePath.FullName,
                $updatedJson + [Environment]::NewLine,
                [System.Text.UTF8Encoding]::new($false)
            )
            $verifiedCollection = [System.IO.File]::ReadAllText($scenePath.FullName) | ConvertFrom-Json
            $unsafeSources = @($verifiedCollection.sources | Where-Object {
                $_.name -eq $GameCaptureSourceName -and
                ((Get-OptionalPropertyValue -InputObject $_ -Name 'id') -eq "game_capture" -or
                    (Get-OptionalPropertyValue -InputObject $_ -Name 'unversioned_id') -eq "game_capture") -and
                ($_.settings.anti_cheat_hook -ne $false -or
                    -not [string]::IsNullOrWhiteSpace([string]$_.settings.window))
            })
            if ($unsafeSources.Count -ne 0) {
                throw "The written scene collection did not retain the safe hook policy and cleared target."
            }
        } catch {
            Copy-Item -LiteralPath $backupPath -Destination $scenePath.FullName -Force
            throw "Could not safely migrate OBS scene collection '$($scenePath.FullName)'; the backup was restored. $($_.Exception.Message)"
        }

        $filesUpdated++
        $sourcesUpdated += $changedInFile
    }

    return [pscustomobject]@{
        SceneDirectory = $sceneDirectory
        FilesUpdated = $filesUpdated
        SourcesUpdated = $sourcesUpdated
        BackupPaths = $backupPaths.ToArray()
    }
}

function Get-ObsLocationOverride {
    param([Parameter(Mandatory = $true)][string]$ConfigRoot)

    # OBS 31+ can move user settings and scene collections with [Locations]
    # in global.ini. OBS uses a location only when it exists. Setup edits only
    # the default layout, so any active override disables registration.
    $globalIni = Join-Path $ConfigRoot 'global.ini'
    if (-not (Test-Path -LiteralPath $globalIni -PathType Leaf)) { return $null }
    $defaultParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $ConfigRoot)).TrimEnd('\')
    $section = ''
    foreach ($line in [System.IO.File]::ReadAllLines($globalIni)) {
        $trimmed = $line.TrimStart([char]0xFEFF).Trim()
        if ($trimmed -match '^\[(.+)\]$') { $section = $matches[1]; continue }
        if ($section -ne 'Locations' -or $trimmed -notmatch '^(Configuration|SceneCollections)=(.*)$') { continue }
        $value = ConvertFrom-ObsIniValue $matches[2].Trim()
        if ($value -eq '') { continue }
        try { $location = [System.IO.Path]::GetFullPath($value.Replace('/', '\')).TrimEnd('\') } catch { continue }
        if ($location -ine $defaultParent -and (Test-Path -LiteralPath $location -PathType Container)) { return $location }
    }
    return $null
}

function ConvertFrom-ObsIniValue([string]$Value) {
    # OBS escapes only backslash, CR and LF in INI values (libobs config-file.c).
    $builder = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $char = $Value[$i]
        if ($char -eq [char]92 -and $i + 1 -lt $Value.Length) {
            $next = [string]$Value[$i + 1]
            if ($next -ceq [string][char]92) { [void]$builder.Append([char]92); $i++; continue }
            if ($next -ceq 'r') { [void]$builder.Append([char]13); $i++; continue }
            if ($next -ceq 'n') { [void]$builder.Append([char]10); $i++; continue }
        }
        [void]$builder.Append($char)
    }
    return $builder.ToString()
}

function ConvertFrom-JsonStringToken([string]$Token) {
    # Decodes one JSON string token without PowerShell's type conversion
    # (PowerShell 7 turns date-like strings into dates).
    $builder = [System.Text.StringBuilder]::new()
    for ($i = 1; $i -lt $Token.Length - 1; $i++) {
        $char = $Token[$i]
        if ($char -ne [char]92) { [void]$builder.Append($char); continue }
        $i++
        switch -CaseSensitive ([string]$Token[$i]) {
            'n' { [void]$builder.Append([char]10) }
            'r' { [void]$builder.Append([char]13) }
            't' { [void]$builder.Append([char]9) }
            'b' { [void]$builder.Append([char]8) }
            'f' { [void]$builder.Append([char]12) }
            'u' { [void]$builder.Append([char][Convert]::ToInt32($Token.Substring($i + 1, 4), 16)); $i += 4 }
            default { [void]$builder.Append($Token[$i]) }
        }
    }
    return $builder.ToString()
}

function Get-SceneCollectionName([string]$Path) {
    # OBS identifies a collection by its internal "name", or by its file name
    # when that is empty. Returns $null when the file cannot be read.
    try {
        $text = [System.IO.File]::ReadAllText($Path)
        $root = Skip-JsonWhitespace $text 0
        if ($root -ge $text.Length -or $text[$root] -ne '{') { return $null }
        $member = @((Get-JsonObjectMembers $text $root 'name').Members | Where-Object { $_.Key -ceq 'name' })
        if ($member.Count -ge 1 -and $text[$member[0].Start] -eq '"') {
            $value = ConvertFrom-JsonStringToken $text.Substring($member[0].Start, $member[0].End - $member[0].Start)
            if ($value -ne '') { return $value }
        }
        return [System.IO.Path]::GetFileNameWithoutExtension($Path)
    } catch { return $null }
}

function Get-CurrentSceneCollectionPath {
    param([Parameter(Mandatory = $true)][string]$ConfigRoot)

    # OBS starts with the collection named by [Basic] SceneCollection (user.ini
    # on OBS 31+, global.ini before). SceneCollectionFile is only a hint, so
    # each candidate's internal name must match. Unreadable reports whether a
    # candidate that might have been the collection could not be read.
    $result = [pscustomobject]@{ Path = $null; Name = $null; Unreadable = $false }
    $sceneDirectory = Join-Path $ConfigRoot 'basic\scenes'
    if (-not (Test-Path -LiteralPath $sceneDirectory -PathType Container)) { return $result }
    foreach ($iniName in @('user.ini', 'global.ini')) {
        $iniPath = Join-Path $ConfigRoot $iniName
        if (-not (Test-Path -LiteralPath $iniPath -PathType Leaf)) { continue }
        $section = ''
        $name = $null
        $fileName = $null
        foreach ($line in [System.IO.File]::ReadAllLines($iniPath)) {
            $trimmed = $line.TrimStart([char]0xFEFF).Trim()
            if ($trimmed -match '^\[(.+)\]$') { $section = $matches[1]; continue }
            if ($section -ne 'Basic') { continue }
            if ($trimmed -match '^SceneCollection=(.*)$') { $name = ConvertFrom-ObsIniValue $matches[1].Trim() }
            elseif ($trimmed -match '^SceneCollectionFile=(.*)$') { $fileName = ConvertFrom-ObsIniValue $matches[1].Trim() }
        }
        if ([string]::IsNullOrEmpty($name)) { continue }
        $candidates = [System.Collections.Generic.List[string]]::new()
        if (-not [string]::IsNullOrEmpty($fileName)) {
            if ($fileName -notmatch '(?i)\.json$') { $fileName += '.json' }
            if (-not $fileName.StartsWith('.') -and $fileName.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -lt 0) {
                $candidates.Add((Join-Path $sceneDirectory $fileName))
            }
        }
        foreach ($file in Get-ChildItem -LiteralPath $sceneDirectory -Filter '*.json' -File) {
            if ($file.Extension -ieq '.json' -and -not $candidates.Contains($file.FullName)) { $candidates.Add($file.FullName) }
        }
        foreach ($candidate in $candidates) {
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            $candidateName = Get-SceneCollectionName $candidate
            if ($null -eq $candidateName) { $result.Unreadable = $true; continue }
            if ($candidateName -ceq $name) { $result.Path = $candidate; $result.Name = $name; $result.Unreadable = $false; return $result }
        }
        return $result
    }
    return $result
}

# Minimal JSON scanning so registration can insert one entry into a scene
# collection without re-serializing it. Every other character stays exactly as
# OBS wrote it, including number formats such as 1.0 that OBS reads as doubles.
$script:JsonStructuralChars = [char[]]@('"', '{', '}', '[', ']')
$script:JsonStringChars = [char[]]@('"', '\')
function Skip-JsonWhitespace([string]$Text, [int]$Index) {
    while ($Index -lt $Text.Length -and [char]::IsWhiteSpace($Text[$Index])) { $Index++ }
    return $Index
}
function Skip-JsonString([string]$Text, [int]$Index) {
    $Index++
    while ($true) {
        $Index = $Text.IndexOfAny($script:JsonStringChars, $Index)
        if ($Index -lt 0) { throw 'Unterminated JSON string.' }
        if ($Text[$Index] -eq '\') { $Index += 2; continue }
        return $Index + 1
    }
}
function Skip-JsonValue([string]$Text, [int]$Index) {
    if ($Index -ge $Text.Length) { throw 'Missing JSON value.' }
    $char = $Text[$Index]
    if ($char -eq '"') { return (Skip-JsonString $Text $Index) }
    if ($char -ne '{' -and $char -ne '[') {
        while ($Index -lt $Text.Length -and ',}]'.IndexOf($Text[$Index]) -lt 0 -and -not [char]::IsWhiteSpace($Text[$Index])) { $Index++ }
        return $Index
    }
    $depth = 0
    while ($true) {
        $Index = $Text.IndexOfAny($script:JsonStructuralChars, $Index)
        if ($Index -lt 0) { throw 'Unterminated JSON container.' }
        $char = $Text[$Index]
        if ($char -eq '"') { $Index = Skip-JsonString $Text $Index; continue }
        if ($char -eq '{' -or $char -eq '[') { $depth++ }
        else {
            $depth--
            if ($depth -eq 0) { return $Index + 1 }
        }
        $Index++
    }
}
function Get-JsonObjectMembers([string]$Text, [int]$Open, [string]$StopAtKey) {
    # With StopAtKey, returns as soon as that key is read (Close is then -1).
    $members = [System.Collections.Generic.List[object]]::new()
    $index = $Open + 1
    while ($true) {
        $index = Skip-JsonWhitespace $Text $index
        if ($index -ge $Text.Length) { throw 'Unterminated JSON object.' }
        if ($Text[$index] -eq '}') { return [pscustomobject]@{ Close = $index; Members = $members.ToArray() } }
        if ($Text[$index] -eq ',') { $index++; continue }
        if ($Text[$index] -ne '"') { throw 'Expected a JSON key.' }
        $keyEnd = Skip-JsonString $Text $index
        $key = $Text.Substring($index + 1, $keyEnd - $index - 2)
        # OBS writes plain keys. An escaped key could decode to "modules" and
        # be missed here, so treat it as an unexpected layout.
        if ($key.Contains('\')) { throw 'Escaped JSON keys are not supported.' }
        $index = Skip-JsonWhitespace $Text $keyEnd
        if ($index -ge $Text.Length -or $Text[$index] -ne ':') { throw 'Expected a JSON colon.' }
        $valueStart = Skip-JsonWhitespace $Text ($index + 1)
        $valueEnd = Skip-JsonValue $Text $valueStart
        $members.Add([pscustomobject]@{ Key = $key; Start = $valueStart; End = $valueEnd })
        if ($StopAtKey -and $key -ceq $StopAtKey) { return [pscustomobject]@{ Close = -1; Members = $members.ToArray() } }
        $index = $valueEnd
    }
}
function Get-ScriptRegistrationInsertion([string]$Text, [string]$EntryJson) {
    # Returns where to insert the entry, or $null for an unexpected layout.
    $root = Skip-JsonWhitespace $Text 0
    if ($root -ge $Text.Length -or $Text[$root] -ne '{') { return $null }
    $rootObject = Get-JsonObjectMembers $Text $root
    $modules = @($rootObject.Members | Where-Object { $_.Key -ceq 'modules' })
    if ($modules.Count -gt 1) { return $null }
    if ($modules.Count -eq 0) {
        $member = '"modules":{"scripts-tool":[' + $EntryJson + ']}'
        if ($rootObject.Members.Count -eq 0) { return [pscustomobject]@{ Index = $root + 1; Text = $member } }
        return [pscustomobject]@{ Index = $rootObject.Members[-1].End; Text = ',' + $member }
    }
    if ($Text[$modules[0].Start] -ne '{') { return $null }
    $modulesObject = Get-JsonObjectMembers $Text $modules[0].Start
    $scripts = @($modulesObject.Members | Where-Object { $_.Key -ceq 'scripts-tool' })
    if ($scripts.Count -gt 1) { return $null }
    if ($scripts.Count -eq 0) {
        $member = '"scripts-tool":[' + $EntryJson + ']'
        if ($modulesObject.Members.Count -eq 0) { return [pscustomobject]@{ Index = $modules[0].Start + 1; Text = $member } }
        return [pscustomobject]@{ Index = $modulesObject.Members[-1].End; Text = ',' + $member }
    }
    $array = $scripts[0]
    if ($Text[$array.Start] -ne '[') { return $null }
    $lastItemEnd = $array.End - 1
    while ($lastItemEnd -gt $array.Start + 1 -and [char]::IsWhiteSpace($Text[$lastItemEnd - 1])) { $lastItemEnd-- }
    if ($lastItemEnd -eq $array.Start + 1) { return [pscustomobject]@{ Index = $array.Start + 1; Text = $EntryJson } }
    return [pscustomobject]@{ Index = $lastItemEnd; Text = ',' + $EntryJson }
}

function Register-ObsScript {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigRoot,
        [Parameter(Mandatory = $true)][string]$ScriptPath
    )

    # Adds this script to the current scene collection's Tools > Scripts list,
    # in the format OBS saves. Never adds a second copy of the automation, and
    # never re-serializes the collection: the only change is the inserted entry.
    $result = [pscustomobject]@{ Status = 'no-collection'; ScenePath = $null; SceneName = $null; OtherPath = $null; BackupPath = $null }
    if ($null -ne (Get-ObsLocationOverride -ConfigRoot $ConfigRoot)) { $result.Status = 'custom-location'; return $result }
    $current = Get-CurrentSceneCollectionPath -ConfigRoot $ConfigRoot
    if ($null -eq $current.Path) {
        if ($current.Unreadable) {
            Write-Warning 'The current OBS scene collection could not be read, so setup left it unchanged. Add the script in Tools > Scripts instead.'
            $result.Status = 'unreadable'
        }
        return $result
    }
    $scenePath = $current.Path
    $result.SceneName = $current.Name
    $result.ScenePath = $scenePath
    $entryPath = $ScriptPath.Replace('\', '/')
    $entryJson = '{"path":' + (ConvertTo-Json -InputObject $entryPath -Compress) + ',"settings":{}}'
    try {
        $bytes = [System.IO.File]::ReadAllBytes($scenePath)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $offset = if ($hasBom) { 3 } else { 0 }
        $original = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes, $offset, $bytes.Length - $offset)
        $collection = $original | ConvertFrom-Json
        $entries = @()
        $modules = if ($null -ne $collection) { Get-OptionalPropertyValue -InputObject $collection -Name 'modules' } else { $null }
        if ($null -ne $modules) {
            $entries = @(Get-OptionalPropertyValue -InputObject $modules -Name 'scripts-tool' | Where-Object { $null -ne $_ })
        }
        foreach ($entry in $entries) {
            $path = [string](Get-OptionalPropertyValue -InputObject $entry -Name 'path')
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            $normalized = $path
            try { $normalized = [System.IO.Path]::GetFullPath($path) } catch { }
            if ($normalized -ieq $ScriptPath) { $result.Status = 'already'; return $result }
            if (($path -split '[\\/]')[-1] -ieq 'game-replay-auto.lua') {
                $result.Status = 'other-copy'
                $result.OtherPath = $path
                return $result
            }
        }
        $insertion = Get-ScriptRegistrationInsertion $original $entryJson
        if ($null -eq $insertion) { throw 'Unexpected scene collection layout.' }
        $updated = $original.Insert($insertion.Index, $insertion.Text)
        $verified = $updated | ConvertFrom-Json
        $verifiedEntries = @($verified.modules.'scripts-tool' | Where-Object { $null -ne $_ })
        $ours = @($verifiedEntries | Where-Object { [string](Get-OptionalPropertyValue -InputObject $_ -Name 'path') -ceq $entryPath })
        if ($ours.Count -ne 1 -or $verifiedEntries.Count -ne $entries.Count + 1) { throw 'The edited scene collection did not list the script exactly once.' }
    } catch {
        Write-Warning "Could not add the script to OBS scene collection '$scenePath'; it was not changed. Add the script in Tools > Scripts instead. $($_.Exception.Message)"
        $result.Status = 'unreadable'
        return $result
    }

    # OBS keeps its own rolling Name.json.bak, so use a distinct backup name.
    $backupPath = "$scenePath.before-game-replay.bak"
    $suffix = 1
    while (Test-Path -LiteralPath $backupPath) { $backupPath = "$scenePath.before-game-replay.$suffix.bak"; $suffix++ }
    $originalHash = (Get-FileHash -LiteralPath $scenePath -Algorithm SHA256).Hash
    $temporary = "$scenePath.game-replay-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::WriteAllBytes($backupPath, $bytes)
        $result.BackupPath = $backupPath
        [System.IO.File]::WriteAllText($temporary, $updated, [System.Text.UTF8Encoding]::new($hasBom))
        [System.IO.File]::Replace($temporary, $scenePath, [NullString]::Value)
    } catch {
        Write-Warning "Could not add the script to OBS scene collection '$scenePath'; it was not changed. Add the script in Tools > Scripts instead. $($_.Exception.Message)"
        $result.Status = 'failed'
        # Nothing changed, so the backup is not needed.
        if ($null -ne $result.BackupPath -and (Get-FileHash -LiteralPath $scenePath -Algorithm SHA256).Hash -eq $originalHash) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            $result.BackupPath = $null
        }
        return $result
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
    if ([System.IO.File]::ReadAllText($scenePath) -cne $updated) {
        Copy-Item -LiteralPath $backupPath -Destination $scenePath -Force
        throw "The OBS scene collection '$scenePath' did not match after adding the script; the backup was restored."
    }
    $result.Status = 'registered'
    return $result
}

function Copy-FileUnlessSamePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Source,
        [Parameter(Mandatory = $true)]
        [string]$Destination
    )

    $sourcePath = [System.IO.Path]::GetFullPath($Source)
    $destinationPath = [System.IO.Path]::GetFullPath($Destination)
    if ([string]::Equals($sourcePath, $destinationPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        return
    }
    Copy-Item -LiteralPath $sourcePath -Destination $destinationPath -Force
    if ((Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash -ne
        (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash) {
        throw "Installed file verification failed: $destinationPath"
    }
}

function Get-UpdateTask {
    $taskName = 'Daily Update Check'
    $taskPath = '\OBS Game Replay Automation\'
    return Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
}

function Select-UpdateCheckPreference {
    if ($EnableUpdateChecks -and $DisableUpdateChecks) {
        throw 'Use only one of -EnableUpdateChecks or -DisableUpdateChecks.'
    }
    if ($EnableUpdateChecks) {
        return $true
    }
    if ($DisableUpdateChecks) {
        return $false
    }
    if ($NonInteractive) {
        return $null
    }

    $existingTask = Get-UpdateTask
    $suffix = if ($null -ne $existingTask) { '[Y/n]' } else { '[Y/n]' }
    $answer = Read-Host "Also show a daily desktop update notification (OBS shows updates in Tools > Scripts) $suffix"
    return -not ($answer -match '^(?i)n(?:o)?$')
}

function Set-UpdateCheckTask {
    param(
        [Parameter(Mandatory = $true)][string]$UpdateScriptPath,
        [Parameter(Mandatory = $true)][bool]$Enabled
    )

    $taskName = 'Daily Update Check'
    $taskPath = '\OBS Game Replay Automation\'
    if (-not $Enabled) {
        if ($null -ne (Get-UpdateTask)) {
            Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false
            return 'disabled'
        }
        return 'disabled (no existing task)'
    }

    $powerShellPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $quotedUpdatePath = '"' + $UpdateScriptPath + '"'
    $arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $quotedUpdatePath -CheckOnly -Notify -NonInteractive"
    $action = New-ScheduledTaskAction -Execute $powerShellPath -Argument $arguments -WorkingDirectory (Split-Path $UpdateScriptPath -Parent)
    $trigger = New-ScheduledTaskTrigger -Daily -At '12:00 PM'
    $principal = New-ScheduledTaskPrincipal `
        -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
        -LogonType Interactive `
        -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask `
        -TaskName $taskName `
        -TaskPath $taskPath `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description 'Checks GitHub for stable OBS Game Replay Automation updates and notifies the signed-in user.' `
        -Force | Out-Null
    return 'enabled (daily at 12:00 PM, runs later if missed)'
}

function Install-UpdateShortcut {
    param([Parameter(Mandatory = $true)][string]$LauncherPath)

    try {
        $programsDirectory = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
        if ([string]::IsNullOrWhiteSpace($programsDirectory)) {
            throw 'The current user Start Menu folder could not be resolved.'
        }
        $shortcutDirectory = Join-Path $programsDirectory 'OBS Game Replay Automation'
        New-Item -ItemType Directory -Path $shortcutDirectory -Force | Out-Null
        $shortcutPath = Join-Path $shortcutDirectory 'Check for Updates.lnk'
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $LauncherPath
        $shortcut.WorkingDirectory = Split-Path $LauncherPath -Parent
        $shortcut.Description = 'Check for and install OBS Game Replay Automation updates'
        $shortcut.Save()
        return $shortcutPath
    } catch {
        Write-Warning "The Start Menu update shortcut could not be created: $($_.Exception.Message)"
        return $null
    }
}

function Set-ConfigOutputRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,
        [Parameter(Mandatory = $true)]
        [string]$SelectedOutputRoot,
        [switch]$BackupBeforeWrite
    )

    $content = [System.IO.File]::ReadAllText($ConfigPath)
    $pattern = [regex]::new('(?im)^(?<prefix>[ \t]*root_folder[ \t]*=)[^\r\n]*')
    $matches = $pattern.Matches($content)
    if ($matches.Count -gt 1) {
        throw "Config contains more than one root_folder line: $ConfigPath"
    }

    if ($matches.Count -eq 0) {
        $newLine = [Environment]::NewLine
        $updated = "root_folder=$SelectedOutputRoot" + $newLine + $newLine + $content
    } else {
        $currentValueMatch = [regex]::Match(
            $matches[0].Value,
            '(?i)^[ \t]*root_folder[ \t]*=[ \t]*(?<value>[^\r\n]*)$'
        )
        if ($currentValueMatch.Success) {
            try {
                $currentRoot = ConvertTo-AbsolutePath `
                    -Path $currentValueMatch.Groups['value'].Value `
                    -Label 'Configured replay output folder'
                if ([string]::Equals(
                    $currentRoot.TrimEnd('\'),
                    $SelectedOutputRoot.TrimEnd('\'),
                    [System.StringComparison]::OrdinalIgnoreCase
                )) {
                    return $null
                }
            } catch {
                # Replace an invalid existing value with the validated selection below.
            }
        }
        $updated = $pattern.Replace(
            $content,
            [System.Text.RegularExpressions.MatchEvaluator]{
                param($match)
                return $match.Groups["prefix"].Value + $SelectedOutputRoot
            },
            1
        )
    }

    if (-not [string]::Equals($content, $updated, [System.StringComparison]::Ordinal)) {
        $backupPath = $null
        if ($BackupBeforeWrite) {
            $backupPath = New-ConfigBackup -ConfigPath $ConfigPath
        }
        [System.IO.File]::WriteAllText($ConfigPath, $updated, [System.Text.UTF8Encoding]::new($false))
        return $backupPath
    }
    return $null
}

$sourceDir = $PSScriptRoot
$scriptSource = Join-Path $sourceDir "game-replay-auto.lua"
$configSource = Join-Path $sourceDir "game-replay-auto-config.txt"
$manifestSource = Join-Path $sourceDir 'manifest.json'
$versionSource = Join-Path $sourceDir 'VERSION'
$licenseSource = Join-Path $sourceDir 'LICENSE'
$updaterSource = Join-Path $sourceDir 'update.ps1'
$updaterLauncherSource = Join-Path $sourceDir 'Update OBS Game Replay Automation.cmd'
foreach ($requiredFile in @(
    $scriptSource,
    $configSource,
    $manifestSource,
    $versionSource,
    $licenseSource,
    $updaterSource,
    $updaterLauncherSource
)) {
    if (-not (Test-Path -LiteralPath $requiredFile -PathType Leaf)) {
        throw "Missing installer file: $requiredFile"
    }
}

$sourceVersion = [System.IO.File]::ReadAllText($versionSource).Trim()
$sourceManifest = [System.IO.File]::ReadAllText($manifestSource) | ConvertFrom-Json
if ($sourceVersion -notmatch '^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$' -or
    [string]$sourceManifest.version -ne $sourceVersion -or [string]$sourceManifest.license -ne '0BSD') {
    throw 'Installer VERSION and manifest.json are invalid or do not agree.'
}

Write-Host ""
Write-Host "OBS Game Replay Automation setup"
Write-Host ""

$resolvedScriptsDir = Get-InstallTarget
$priorInstallation = Read-ReplayInstallation $resolvedScriptsDir
if ($null -eq $priorInstallation) { $priorInstallation = Find-ReplayLegacySetup $resolvedScriptsDir }
if ($null -ne $priorInstallation) {
    if ([string]::IsNullOrWhiteSpace($ObsConfigRoot)) { $ObsConfigRoot = $priorInstallation.obsConfigRoot }
    if ([string]::IsNullOrWhiteSpace($SettingsDir)) { $SettingsDir = $priorInstallation.settingsDir }
    if ([string]::IsNullOrWhiteSpace($SetupAppDir)) { $SetupAppDir = $priorInstallation.setupAppDir }
}
$resolvedObsConfigRoot = Get-ResolvedObsConfigRoot
if ([string]::IsNullOrWhiteSpace($SettingsDir)) { $SettingsDir = Join-Path $resolvedObsConfigRoot 'game-replay-automation' }
$SettingsDir = ConvertTo-ReplayAbsolutePath $SettingsDir
$preferencesPath = Join-Path $SettingsDir 'settings.json'
$preferencesExist = Test-Path -LiteralPath $preferencesPath -PathType Leaf
$preferences = $null
if ($preferencesExist) {
    if ($OverwriteConfig -or -not [string]::IsNullOrWhiteSpace($OutputRoot)) {
        throw 'Preferences have migrated. Change the replay folder or import settings in OBS Tools > Scripts.'
    }
    try {
        $document = [IO.File]::ReadAllText($preferencesPath) | ConvertFrom-Json
        if ($document.schemaVersion -ne 1) { throw 'Unsupported settings schema.' }
        $values = $document.settings
        foreach ($key in @('output_root', 'game_capture_source')) {
            $property = $values.PSObject.Properties[$key]
            if ($null -eq $property -or $property.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($property.Value)) { throw "Invalid preference: $key" }
        }
        $preferences = $values
    } catch {
        $preferences = $null
        Write-Warning 'User settings need attention in OBS; setup will preserve the file and skip scene migration.'
    }
}
if (-not [string]::IsNullOrWhiteSpace($SetupAppDir)) { $SetupAppDir = ConvertTo-ReplayAbsolutePath $SetupAppDir }
if ($null -ne $priorInstallation -and
    ($priorInstallation.obsConfigRoot -ine $resolvedObsConfigRoot -or $priorInstallation.settingsDir -ine $SettingsDir)) {
    throw 'Existing installation metadata uses different OBS or settings folders. Preserve those folders when upgrading.'
}
if ((Test-IsProgramFilesPath -Path $resolvedScriptsDir) -and -not (Test-IsAdministrator)) {
    Restart-Elevated -ResolvedScriptsDir $resolvedScriptsDir
}
if (Get-Process -Name "obs64" -ErrorAction SilentlyContinue) {
    throw "OBS Studio is running. Close OBS completely, then run setup again so the Game Capture hook policy can be migrated safely."
}

$scriptTarget = Join-Path $resolvedScriptsDir "game-replay-auto.lua"
$configTarget = Join-Path $resolvedScriptsDir "game-replay-auto-config.txt"
$manifestTarget = Join-Path $resolvedScriptsDir 'manifest.json'
$versionTarget = Join-Path $resolvedScriptsDir 'VERSION'
$licenseTarget = Join-Path $resolvedScriptsDir 'LICENSE'
$updaterTarget = Join-Path $resolvedScriptsDir 'update.ps1'
$updaterLauncherTarget = Join-Path $resolvedScriptsDir 'Update OBS Game Replay Automation.cmd'
$configExisted = Test-Path -LiteralPath $configTarget -PathType Leaf
# Uninstall keeps the sidecar config but removes the runtime and its scene
# registration, so a missing runtime marks a fresh install for registration.
$runtimeExisted = Test-Path -LiteralPath $scriptTarget -PathType Leaf
$preserveConfigExactly = $configExisted -and
    -not $OverwriteConfig -and
    $NonInteractive -and
    [string]::IsNullOrWhiteSpace($OutputRoot)
$existingConfigBytes = $null
$existingConfigHash = $null
if ($preserveConfigExactly) {
    $existingConfigBytes = [System.IO.File]::ReadAllBytes($configTarget)
    $existingConfigHash = (Get-FileHash -LiteralPath $configTarget -Algorithm SHA256).Hash
}
if ($configExisted -and -not $OverwriteConfig -and -not $preferencesExist) {
    $existingConfig = [System.IO.File]::ReadAllText($configTarget)
    $existingRootLines = [regex]::Matches($existingConfig, '(?im)^\s*root_folder\s*=')
    if ($existingRootLines.Count -gt 1) {
        throw "Existing config contains more than one root_folder line: $configTarget"
    }
}
$selectedOutputRoot = if ($preferencesExist) {
    if ($null -ne $preferences) { [string]$preferences.output_root } else { '(preserved in user settings)' }
} else { Select-OutputRoot -ExistingConfigPath $configTarget }
$updateCheckPreference = Select-UpdateCheckPreference

New-Item -ItemType Directory -Path $resolvedScriptsDir -Force | Out-Null
$transactionRoot = Join-Path $resolvedScriptsDir ('.game-replay-install-' + [guid]::NewGuid().ToString('N'))
$stageRoot = Join-Path $transactionRoot 'stage'
$backupRoot = Join-Path $transactionRoot 'backup'
$snapshots = [System.Collections.Generic.List[object]]::new()
$rollbackFailed = $false
$mutationStarted = $false
$commitSucceeded = $false
$lockStream = $null
$lockPath = Join-Path $resolvedScriptsDir '.game-replay-install.lock'
try {
    # Only one installer can write this installation at a time.
    $lockStream = [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
    New-Item -ItemType Directory -Path $stageRoot, $backupRoot -Force | Out-Null
    $runtimeNames = @('game-replay-auto.lua', 'LICENSE', 'update.ps1', 'Update OBS Game Replay Automation.cmd', 'installation.ps1', 'manifest.json', 'VERSION')
    foreach ($name in $runtimeNames + @('game-replay-auto-config.txt')) {
        $source = Join-Path $sourceDir $name
        $staged = Join-Path $stageRoot $name
        Copy-Item -LiteralPath $source -Destination $staged
        if ((Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $staged).Hash) {
            throw "Staged file verification failed: $name"
        }
    }
    $resolvedObsConfigRoot = Get-ResolvedObsConfigRoot
    $sceneDirectory = Join-Path $resolvedObsConfigRoot 'basic\scenes'
    $targets = @($runtimeNames + @('game-replay-auto-config.txt') | ForEach-Object { Join-Path $resolvedScriptsDir $_ })
    $installationTarget = Join-Path $resolvedScriptsDir 'game-replay-installation.json'
    $targets += $installationTarget
    $managerFiles = @()
    if (-not [string]::IsNullOrWhiteSpace($SetupAppDir)) {
        $managerState = Join-Path $SetupAppDir 'deployment-state.json'
        $state = [IO.File]::ReadAllText($managerState) | ConvertFrom-Json
        if ($state.product -ne 'obs-game-replay-automation' -or
            (ConvertTo-ReplayAbsolutePath $state.scriptsDir) -ine $resolvedScriptsDir) {
            throw 'The setup maintenance folder does not own this installation.'
        }
        foreach ($name in @('game-replay-auto.lua','game-replay-auto-config.txt','LICENSE','VERSION','manifest.json','README.md','CHANGELOG.md','install.ps1','installation.ps1','update.ps1','Install OBS Game Replay Automation.cmd','Update OBS Game Replay Automation.cmd','setup-bridge.ps1','verify-release.ps1')) {
            $source = Join-Path $sourceDir $name
            if ($name -eq 'setup-bridge.ps1' -and -not (Test-Path -LiteralPath $source)) { $source = Join-Path $sourceDir 'installer\setup-bridge.ps1' }
            $staged = Join-Path $stageRoot ('manager-' + $name)
            Copy-FileUnlessSamePath -Source $source -Destination $staged
            $managerFiles += [pscustomobject]@{ Source = $staged; Target = (Join-Path $SetupAppDir ('payload\' + $name)) }
        }
        $managerFiles += [pscustomobject]@{ Source = (Join-Path $stageRoot 'manager-setup-bridge.ps1'); Target = (Join-Path $SetupAppDir 'setup-bridge.ps1') }
        $targets += @($managerFiles | ForEach-Object { $_.Target })
    }
    if (Test-Path -LiteralPath $sceneDirectory -PathType Container) {
        $targets += @(Get-ChildItem -LiteralPath $sceneDirectory -Filter '*.json' -File | ForEach-Object { $_.FullName })
    }
    foreach ($target in $targets) {
        $backup = $null
        $hash = $null
        if (Test-Path -LiteralPath $target -PathType Container) {
            throw "An installation file path is occupied by a directory: $target"
        }
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            # Fail before replacing anything if a destination is locked.
            $probe = [System.IO.File]::Open($target, 'Open', 'ReadWrite', 'None')
            $probe.Dispose()
            $backup = Join-Path $backupRoot ([string]$snapshots.Count)
            Copy-Item -LiteralPath $target -Destination $backup
            $hash = (Get-FileHash -LiteralPath $backup).Hash
        }
        $snapshots.Add([pscustomobject]@{ Target = $target; Backup = $backup; Hash = $hash })
    }
    $mutationStarted = $true
    foreach ($name in $runtimeNames | Where-Object { $_ -notin @('VERSION', 'manifest.json') }) {
        Copy-FileUnlessSamePath -Source (Join-Path $stageRoot $name) -Destination (Join-Path $resolvedScriptsDir $name)
    }

    $configBackup = $null
    if ($OverwriteConfig -or -not $configExisted) {
        if ($configExisted) {
            $configBackup = New-ConfigBackup -ConfigPath $configTarget
        }
        Copy-FileUnlessSamePath -Source (Join-Path $stageRoot 'game-replay-auto-config.txt') -Destination $configTarget
    }

    $setConfigParameters = @{
        ConfigPath = $configTarget
        SelectedOutputRoot = $selectedOutputRoot
        BackupBeforeWrite = ($configExisted -and -not $OverwriteConfig)
    }
    $rootBackup = if (-not $preferencesExist) { Set-ConfigOutputRoot @setConfigParameters } else { $null }
    if ([string]::IsNullOrWhiteSpace($configBackup)) {
        $configBackup = $rootBackup
    }
    if ($preserveConfigExactly) {
        $updatedConfigHash = (Get-FileHash -LiteralPath $configTarget -Algorithm SHA256).Hash
        if ($updatedConfigHash -ne $existingConfigHash) {
            [System.IO.File]::WriteAllBytes($configTarget, $existingConfigBytes)
            throw 'The upgrade attempted to change the existing user configuration. The exact pre-upgrade configuration was restored.'
        }
    }

    $resolvedObsConfigRoot = Get-ResolvedObsConfigRoot
    $gameCaptureSourceName = if ($preferencesExist) {
        if ($null -ne $preferences) { [string]$preferences.game_capture_source } else { '' }
    } else { Get-ConfiguredGameCaptureSourceName -ConfigPath $configTarget }
    $sceneMigration = [pscustomobject]@{ FilesUpdated=0; SourcesUpdated=0; BackupPaths=@() }
    if (-not [string]::IsNullOrWhiteSpace($gameCaptureSourceName)) {
        $sceneMigration = Set-SafeGameCaptureHookDefaults -ConfigRoot $resolvedObsConfigRoot -GameCaptureSourceName $gameCaptureSourceName
    }
    # Fresh installs load the script for the user. Upgrades never re-add a
    # script the user removed. Scene files are covered by the rollback above.
    $scriptRegistration = [pscustomobject]@{ Status = 'skipped'; ScenePath = $null; SceneName = $null; OtherPath = $null; BackupPath = $null }
    if (-not $runtimeExisted -and -not $SkipScriptRegistration) {
        $scriptRegistration = Register-ObsScript -ConfigRoot $resolvedObsConfigRoot -ScriptPath $scriptTarget
    }
    foreach ($file in $managerFiles) { Copy-FileUnlessSamePath -Source $file.Source -Destination $file.Target }
    $installation = [ordered]@{
        schemaVersion = 1; product = 'obs-game-replay-automation'; version = $sourceVersion
        scriptsDir = $resolvedScriptsDir; obsConfigRoot = $resolvedObsConfigRoot
        settingsDir = $SettingsDir; setupAppDir = $SetupAppDir
        licenseHash = (Get-FileHash -LiteralPath $licenseSource).Hash
    }
    [IO.File]::WriteAllText($installationTarget, ($installation | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    $null = Read-ReplayInstallation $resolvedScriptsDir
    # Commit release metadata only after files, config, and scene migration pass.
    Copy-FileUnlessSamePath -Source (Join-Path $stageRoot 'manifest.json') -Destination $manifestTarget
    Copy-FileUnlessSamePath -Source (Join-Path $stageRoot 'VERSION') -Destination $versionTarget
    # Keep a recovery inventory and the prior files after successful upgrades.
    [IO.File]::WriteAllText((Join-Path $transactionRoot 'recovery.json'),
        ($snapshots.ToArray() | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    $commitSucceeded = $true
} catch {
    $installFailure = $_
    if ($mutationStarted) {
        for ($index = $snapshots.Count - 1; $index -ge 0; $index--) {
            $snapshot = $snapshots[$index]
            try {
                if ($null -eq $snapshot.Backup) {
                    if (Test-Path -LiteralPath $snapshot.Target -PathType Leaf) {
                        Remove-Item -LiteralPath $snapshot.Target -Force
                    }
                } elseif (-not (Test-Path -LiteralPath $snapshot.Target -PathType Leaf) -or
                    (Get-FileHash -LiteralPath $snapshot.Target).Hash -ne $snapshot.Hash) {
                    Copy-Item -LiteralPath $snapshot.Backup -Destination $snapshot.Target -Force
                    if ((Get-FileHash -LiteralPath $snapshot.Target).Hash -ne $snapshot.Hash) {
                        throw "Rollback verification failed: $($snapshot.Target)"
                    }
                }
            } catch {
                $rollbackFailed = $true
                Write-Warning "Could not restore '$($snapshot.Target)': $($_.Exception.Message)"
            }
        }
    }
    if ($rollbackFailed) { throw "Installation failed and rollback was incomplete. Recovery files: $transactionRoot. $installFailure" }
    throw "Installation failed; the previous installation was preserved. $installFailure"
} finally {
    if ($null -ne $lockStream) { $lockStream.Dispose() }
    $cleanup = [System.IO.Path]::GetFullPath($transactionRoot)
    if (-not $rollbackFailed -and -not $commitSucceeded -and
        [System.IO.Directory]::GetParent($cleanup).FullName.TrimEnd('\') -eq $resolvedScriptsDir.TrimEnd('\') -and
        [System.IO.Path]::GetFileName($cleanup).StartsWith('.game-replay-install-') -and
        (Test-Path -LiteralPath $cleanup -PathType Container)) {
        Remove-Item -LiteralPath $cleanup -Recurse -Force
    }
}
$updateShortcut = $null
try { Sync-ReplayInstalledAppsVersion -AppDir $SetupAppDir -Version $sourceVersion }
catch { Write-Warning "Installed Apps version could not be refreshed: $_" }
if (-not $NoStartMenuShortcut) {
    try { $updateShortcut = Install-UpdateShortcut -LauncherPath $updaterLauncherTarget }
    catch { Write-Warning "Files were installed and verified, but the update shortcut could not be created: $($_.Exception.Message)" }
}
$updateTaskStatus = 'preserved'
if ($null -ne $updateCheckPreference) {
    try {
        $updateTaskStatus = Set-UpdateCheckTask `
            -UpdateScriptPath $updaterTarget `
            -Enabled ([bool]$updateCheckPreference)
    } catch {
        Write-Warning "The daily update notification could not be configured: $($_.Exception.Message)"
        $updateTaskStatus = 'not changed (configuration failed)'
    }
}

Write-Host ""
Write-Host "Installation complete."
Write-Host "  Recovery files: $transactionRoot"
Write-Host "  OBS script:    $scriptTarget"
Write-Host "  Config:        $configTarget"
Write-Host "  User settings: $(Join-Path $SettingsDir 'settings.json') (created by OBS on first load)"
Write-Host "  Version:       $([System.IO.File]::ReadAllText($versionTarget).Trim())"
Write-Host "  License:       0BSD ($licenseTarget)"
Write-Host "  Updater:       $updaterLauncherTarget"
Write-Host "  Replay folder: $selectedOutputRoot"
if ($preserveConfigExactly) {
    Write-Host "  Settings:      preserved exactly"
}
Write-Host "  Update checks: $updateTaskStatus"
if (-not [string]::IsNullOrWhiteSpace($updateShortcut)) {
    Write-Host "  Start Menu:    $updateShortcut"
}
if (-not [string]::IsNullOrWhiteSpace($configBackup)) {
    Write-Host "  Config backup: $configBackup"
}
Write-Host "  Hook policy:   direct by default for '$gameCaptureSourceName'"
if ($sceneMigration.FilesUpdated -gt 0) {
    Write-Host "  Scene files:   $($sceneMigration.FilesUpdated) migrated ($($sceneMigration.SourcesUpdated) source(s))"
    foreach ($backupPath in $sceneMigration.BackupPaths) {
        Write-Host "  Scene backup:  $backupPath"
    }
} else {
    Write-Host "  Scene files:   no migration needed"
}
if (-not [string]::IsNullOrWhiteSpace($ScriptRegistrationResultFile)) {
    # Installation has committed; reporting the outcome is advisory.
    try {
        [System.IO.File]::WriteAllText($ScriptRegistrationResultFile,
            $scriptRegistration.Status + "`r`n" + [string]$scriptRegistration.OtherPath, [System.Text.UTF8Encoding]::new($false))
    } catch { Write-Warning "Could not record the script registration result: $($_.Exception.Message)" }
}
Write-Host ""
switch ($scriptRegistration.Status) {
    'registered' {
        Write-Host "  OBS script:    added to scene collection '$($scriptRegistration.SceneName)'"
        Write-Host "  Scene backup:  $($scriptRegistration.BackupPath)"
        Write-Host ""
        Write-Host "Next: open OBS, then Tools > Scripts > game-replay-auto.lua, and work through the Setup checklist."
    }
    'already' {
        Write-Host "Next: open OBS, then Tools > Scripts > game-replay-auto.lua, and work through the Setup checklist."
    }
    'other-copy' {
        Write-Host "Final OBS step: your current scene collection loads another copy of the script:"
        Write-Host "  $($scriptRegistration.OtherPath)"
        Write-Host "  1. Open Tools > Scripts and remove that copy."
        Write-Host "  2. Click + and select: $scriptTarget"
    }
    default {
        if ($scriptRegistration.Status -eq 'custom-location') {
            Write-Host "OBS keeps your scene collections in a custom location, so setup left them unchanged."
        } elseif ($scriptRegistration.Status -eq 'unreadable') {
            Write-Host "Your current OBS scene collection could not be read, so setup left it unchanged."
        } elseif ($scriptRegistration.Status -eq 'no-collection') {
            Write-Host "No OBS scene collection was found yet (has OBS been opened at least once?)."
        }
        Write-Host "Final OBS step:"
        Write-Host "  1. Open Tools > Scripts."
        Write-Host "  2. Remove any older duplicate copy of game-replay-auto.lua."
        Write-Host "  3. Click + and select: $scriptTarget"
    }
}
