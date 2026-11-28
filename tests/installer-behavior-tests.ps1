#Requires -Version 5.1
[CmdletBinding()]
param([string]$ProjectRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($ProjectRoot)) { $ProjectRoot = Split-Path $PSScriptRoot -Parent }

# Process discovery is the only dependency replaced. Every file path below is
# under a new temporary directory; installed OBS and live profiles are untouched.
function Get-Process {
    param($Name, $Id, $ErrorAction)
    if ($Name -eq 'obs64') {
        if ($simulateRunningObs) { return [pscustomobject]@{ Id = 12345 } }
        return
    }
    Microsoft.PowerShell.Management\Get-Process @PSBoundParameters
}
function Get-FixtureHashes {
    $result = @{}
    Get-ChildItem -LiteralPath $scriptsDirectory -File | Where-Object { $_.Name -ne '.game-replay-install.lock' -and $_.Name -notlike '*.bak*' } |
        ForEach-Object { $result[$_.Name] = (Get-FileHash -LiteralPath $_.FullName).Hash }
    return $result
}
function Copy-Item {
    [CmdletBinding()]
    param([string]$LiteralPath, [string]$Destination, [switch]$Force)
    Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
    if ($simulateCorruptCopy -and $LiteralPath -like '*\stage\game-replay-auto.lua' -and
        $Destination -eq (Join-Path $scriptsDirectory 'game-replay-auto.lua')) {
        [IO.File]::WriteAllText($Destination, 'CORRUPTED COPY')
    }
}
function Assert-HashesUnchanged($Expected) {
    $actual = Get-FixtureHashes
    if ($actual.Count -ne $Expected.Count) { throw 'Rollback changed the installed file count.' }
    foreach ($name in $Expected.Keys) {
        if ($actual[$name] -ne $Expected[$name]) { throw "Rollback did not restore $name." }
    }
}
function Invoke-FixtureInstall {
    & (Join-Path $ProjectRoot 'install.ps1') -ScriptsDir $scriptsDirectory -ObsConfigRoot $obsConfigDirectory -NonInteractive -NoStartMenuShortcut 6>$null
}
$simulateRunningObs = $false
$simulateCorruptCopy = $false
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('obs-replay-installer-test-' + [guid]::NewGuid().ToString('N'))
try {
    $scriptsDirectory = Join-Path $tempRoot 'scripts'
    $outputDirectory = Join-Path $tempRoot 'replays'
    $obsConfigDirectory = Join-Path $tempRoot 'obs-config'
    $sceneDirectory = Join-Path $obsConfigDirectory 'basic\scenes'
    New-Item -ItemType Directory -Path $scriptsDirectory, $outputDirectory, $sceneDirectory -Force | Out-Null
    $configPath = Join-Path $scriptsDirectory 'game-replay-auto-config.txt'
    $customConfig = "root_folder=$outputDirectory`r`ngame_capture_source=Game Capture`r`ndefault_replay_seconds=240`r`n[game_overrides]`r`ngame.exe=fullscreen_only=false;anti_cheat_hook=true`r`n"
    [IO.File]::WriteAllText($configPath, $customConfig, [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $scriptsDirectory 'game-replay-auto.lua'), 'OLD LUA')
    [IO.File]::WriteAllText((Join-Path $scriptsDirectory 'VERSION'), '0.4.1')
    [IO.File]::WriteAllText((Join-Path $scriptsDirectory 'manifest.json'), '{"version":"0.4.1"}')
    $before = Get-FixtureHashes
    $simulateRunningObs = $true
    $failed = $false
    try { Invoke-FixtureInstall } catch { $failed = $_.Exception.Message -match 'OBS Studio is running'; if (-not $failed) { throw } }
    if (-not $failed) { throw 'Installer did not reject running OBS.' }
    Assert-HashesUnchanged $before
    $simulateRunningObs = $false

    $lock = [IO.File]::Open((Join-Path $scriptsDirectory 'manifest.json'), 'Open', 'Read', 'Read')
    try {
        $failed = $false
        try { Invoke-FixtureInstall } catch { $failed = $_.Exception.Message -match 'previous installation was preserved' }
        if (-not $failed) { throw 'Installer did not report locked destination failure.' }
        Assert-HashesUnchanged $before
    } finally { $lock.Dispose() }
    Write-Host 'PASS locked destination preserves the installed files'

    $directoryCollision = Join-Path $scriptsDirectory 'LICENSE'
    New-Item -ItemType Directory -Path $directoryCollision | Out-Null
    $failed = $false
    try { Invoke-FixtureInstall } catch { $failed = $_.Exception.Message -match 'occupied by a directory' }
    if (-not $failed) { throw 'Installer accepted a directory in place of a runtime file.' }
    Assert-HashesUnchanged $before
    if (@(Get-ChildItem -LiteralPath $directoryCollision -Force).Count -ne 0) { throw 'Installer wrote inside a conflicting directory.' }
    Remove-Item -LiteralPath $directoryCollision
    Write-Host 'PASS directory collision fails before changing installed files'

    # Fail AFTER runtime files have been copied, during configuration validation.
    [IO.File]::WriteAllText($configPath, "game_capture_source=Duplicate`r`n" + $customConfig)
    $before = Get-FixtureHashes
    $failed = $false
    try { Invoke-FixtureInstall } catch { $failed = $_.Exception.Message -match 'more than one game_capture_source' }
    if (-not $failed) { throw 'Expected a late configuration failure.' }
    Assert-HashesUnchanged $before
    Write-Host 'PASS late failure rolls back changed and newly created files'

    [IO.File]::WriteAllText($configPath, $customConfig)
    $before = Get-FixtureHashes
    $simulateCorruptCopy = $true
    $failed = $false
    try { Invoke-FixtureInstall } catch { $failed = $_.Exception.Message -match 'Installed file verification failed' }
    finally { $simulateCorruptCopy = $false }
    if (-not $failed) { throw 'Corrupted destination was not detected' }
    Assert-HashesUnchanged $before
    Write-Host 'PASS corrupt copied file is detected and rolled back'

    [IO.File]::WriteAllText($configPath, $customConfig, [Text.UTF8Encoding]::new($true))
    $configHash = (Get-FileHash -LiteralPath $configPath).Hash
    $scenePath = Join-Path $sceneDirectory 'Fixture.json'
    $originalScene = '{"sources":[{"name":"Game Capture","id":"game_capture","settings":null},{"name":"Other","id":"other","settings":{"keep":42}}]}'
    [IO.File]::WriteAllText($scenePath, $originalScene)
    Invoke-FixtureInstall
    $recoveries = @(Get-ChildItem -LiteralPath $scriptsDirectory -Directory -Filter '.game-replay-install-*' |
        Where-Object { Test-Path (Join-Path $_.FullName 'recovery.json') })
    if ($recoveries.Count -lt 1) { throw 'Successful installation did not retain recovery files' }
    if ((Get-FileHash -LiteralPath $configPath).Hash -ne $configHash) { throw 'Upgrade changed existing config bytes.' }
    $scene = [IO.File]::ReadAllText($scenePath) | ConvertFrom-Json
    if ($scene.sources[0].settings.anti_cheat_hook -ne $false -or $scene.sources[0].settings.window -ne '' -or $scene.sources[1].settings.keep -ne 42) {
        throw 'Scene migration failed or altered an unrelated source.'
    }
    if ([IO.File]::ReadAllText("$scenePath.bak") -ne $originalScene) { throw 'Scene backup differs from the original.' }
    foreach ($name in @('game-replay-auto.lua','VERSION','manifest.json','LICENSE','update.ps1','Update OBS Game Replay Automation.cmd')) {
        if ((Get-FileHash -LiteralPath (Join-Path $scriptsDirectory $name)).Hash -ne (Get-FileHash -LiteralPath (Join-Path $ProjectRoot $name)).Hash) {
            throw "Installed file mismatch: $name"
        }
    }
    Invoke-FixtureInstall
    if (@(Get-ChildItem -LiteralPath $sceneDirectory -Filter '*.bak*').Count -ne 1) { throw 'Repeated installation made an unnecessary scene backup.' }
    Write-Host 'PASS exact config preservation, optional scene fields, metadata, and repeat installation'

    . (Join-Path $ProjectRoot 'installation.ps1')
    $record = Read-ReplayInstallation $scriptsDirectory
    if ($record.obsConfigRoot -ne $obsConfigDirectory -or $record.settingsDir -ne (Join-Path $obsConfigDirectory 'game-replay-automation')) {
        throw 'Installer did not persist the selected OBS and user settings folders.'
    }
    $scene.sources[0].settings.anti_cheat_hook = $true
    [IO.File]::WriteAllText($scenePath, ($scene | ConvertTo-Json -Depth 100))
    $command = Get-ReplayUpdateCommand -InstallerPath (Join-Path $ProjectRoot 'install.ps1') -ScriptsDir $scriptsDirectory -NoStartMenuShortcut
    & ([scriptblock]::Create($command)) 6>$null
    $scene = [IO.File]::ReadAllText($scenePath) | ConvertFrom-Json
    if ($scene.sources[0].settings.anti_cheat_hook) { throw 'Updater command did not use the persisted custom OBS configuration folder.' }
    if ((Get-FileHash -LiteralPath $configPath).Hash -ne $configHash) { throw 'Metadata-based update changed user config.' }
    $quotedCommand = Get-ReplayUpdateCommand -InstallerPath "C:\User's directory\install.ps1" -ScriptsDir $scriptsDirectory
    $tokens = $null; $parseErrors = $null
    [Management.Automation.Language.Parser]::ParseInput($quotedCommand, [ref]$tokens, [ref]$parseErrors) | Out-Null
    if ($parseErrors.Count -ne 0) { throw 'Updater command did not quote apostrophes safely.' }
    Write-Host 'PASS updater uses the shared installation record and custom configuration folder'

    $manager = Join-Path $tempRoot 'Setup maintenance'
    New-Item -ItemType Directory -Path (Join-Path $manager 'payload'), $record.settingsDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $manager 'deployment-state.json'), (@{schemaVersion=1; product='obs-game-replay-automation'; scriptsDir=$scriptsDirectory; obsConfigRoot=$obsConfigDirectory} | ConvertTo-Json))
    $prefsPath = Join-Path $record.settingsDir 'settings.json'
    [IO.File]::WriteAllText($prefsPath, (@{schemaVersion=1; settings=@{output_root=$outputDirectory; game_capture_source='Custom Capture'}} | ConvertTo-Json))
    $prefsHash = (Get-FileHash -LiteralPath $prefsPath).Hash
    $scene.sources[0].name = 'Custom Capture'
    $scene.sources[0].settings.anti_cheat_hook = $true
    [IO.File]::WriteAllText($scenePath, ($scene | ConvertTo-Json -Depth 100))
    # The old sidecar no longer governs migrated preferences or validation.
    [IO.File]::AppendAllText($configPath, 'game_capture_source=Obsolete duplicate')
    $legacyHash = (Get-FileHash -LiteralPath $configPath).Hash
    & (Join-Path $ProjectRoot 'install.ps1') -ScriptsDir $scriptsDirectory -ObsConfigRoot $obsConfigDirectory -SetupAppDir $manager -NonInteractive -NoStartMenuShortcut 6>$null
    $scene = [IO.File]::ReadAllText($scenePath) | ConvertFrom-Json
    if ($scene.sources[0].settings.anti_cheat_hook) { throw 'Upgrade ignored the canonical capture source name.' }
    if ((Get-FileHash -LiteralPath $prefsPath).Hash -ne $prefsHash -or (Get-FileHash -LiteralPath $configPath).Hash -ne $legacyHash) { throw 'Managed update changed user settings.' }
    foreach ($name in @('VERSION','manifest.json','installation.ps1','install.ps1','verify-release.ps1')) {
        if ((Get-FileHash -LiteralPath (Join-Path $manager ('payload\' + $name))).Hash -ne (Get-FileHash -LiteralPath (Join-Path $ProjectRoot $name)).Hash) { throw "Maintenance payload mismatch: $name" }
    }
    if ((Get-FileHash -LiteralPath (Join-Path $manager 'setup-bridge.ps1')).Hash -ne (Get-FileHash -LiteralPath (Join-Path $ProjectRoot 'installer\setup-bridge.ps1')).Hash) { throw 'Uninstall helper was not synchronized.' }
    $before = Get-FixtureHashes
    $lock = [IO.File]::Open((Join-Path $manager 'payload\README.md'), 'Open', 'Read', 'Read')
    try {
        $failed = $false
        try { Invoke-FixtureInstall } catch { $failed = $true }
        if (-not $failed) { throw 'A locked maintenance payload was accepted.' }
        Assert-HashesUnchanged $before
    } finally { $lock.Dispose() }
    Write-Host 'PASS managed updates synchronize maintenance files, use canonical preferences, and preserve files on failure'
    [IO.File]::WriteAllText($prefsPath, '{"schemaVersion":1,"settings":"invalid"}')
    $invalidHash = (Get-FileHash -LiteralPath $prefsPath).Hash
    Invoke-FixtureInstall
    if ((Get-FileHash -LiteralPath $prefsPath).Hash -ne $invalidHash) { throw 'Upgrade replaced malformed canonical settings.' }
    Write-Host 'PASS runtime repair can update files without replacing malformed preferences'

    # Fresh installs add the script to the current scene collection only, keep
    # other scripts, never duplicate the automation, and honor the opt-out.
    function New-FreshFixture([string]$Name, [string]$IniName, [string]$IniValue, [string]$SceneJson, [string]$CollectionName = 'Fresh') {
        $root = Join-Path $tempRoot $Name
        $paths = [pscustomobject]@{ Scripts = (Join-Path $root 'scripts'); Config = (Join-Path $root 'obs-config'); Replays = (Join-Path $root 'replays') }
        $scenes = Join-Path $paths.Config 'basic\scenes'
        New-Item -ItemType Directory -Path $paths.Scripts, $paths.Replays, $scenes -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $paths.Config $IniName), "[General]`r`nName=x`r`n[Basic]`r`nProfile=Main`r`nSceneCollection=$CollectionName`r`nSceneCollectionFile=$IniValue`r`n", [Text.UTF8Encoding]::new($true))
        [IO.File]::WriteAllText((Join-Path $scenes 'Fresh.json'), $SceneJson)
        [IO.File]::WriteAllText((Join-Path $scenes 'Other.json'), '{"sources":[]}')
        return $paths
    }
    function Invoke-FreshInstall($Paths, [switch]$Skip) {
        $resultFile = Join-Path $Paths.Config 'registration.txt'
        & (Join-Path $ProjectRoot 'install.ps1') -ScriptsDir $Paths.Scripts -ObsConfigRoot $Paths.Config -OutputRoot $Paths.Replays `
            -NonInteractive -NoStartMenuShortcut -SkipScriptRegistration:$Skip -ScriptRegistrationResultFile $resultFile 6>$null
        $lines = @([IO.File]::ReadAllLines($resultFile)) + @("", "")
        $script:lastRegistrationOther = $lines[1]
        return $lines[0]
    }
    function Get-FreshScripts($Paths) {
        $scene = [IO.File]::ReadAllText((Join-Path $Paths.Config 'basic\scenes\Fresh.json')) | ConvertFrom-Json
        $modules = $scene.PSObject.Properties['modules']
        if ($null -eq $modules) { return ,@() }
        $entries = $modules.Value.PSObject.Properties['scripts-tool']
        if ($null -eq $entries) { return ,@() }
        return ,@($entries.Value)
    }
    $fresh = New-FreshFixture 'fresh-user-ini' 'user.ini' 'Fresh.json' '{"sources":[{"name":"Keep","id":"color_source","settings":{"color":7}}],"modules":{"scripts-tool":[{"path":"C:/other/script.lua","settings":{"value":12}}],"output-timer":{"streamTimerHours":0}}}'
    $otherBefore = (Get-FileHash -LiteralPath (Join-Path $fresh.Config 'basic\scenes\Other.json')).Hash
    if ((Invoke-FreshInstall $fresh) -ne 'registered') { throw 'Fresh install did not register the script.' }
    $registered = Get-FreshScripts $fresh
    $expectedPath = (Join-Path $fresh.Scripts 'game-replay-auto.lua').Replace('\', '/')
    if ($registered.Count -ne 2 -or $registered[0].path -ne 'C:/other/script.lua' -or $registered[0].settings.value -ne 12 -or $registered[1].path -ne $expectedPath) {
        throw 'Registration did not append exactly one entry after the existing script.'
    }
    $scene = [IO.File]::ReadAllText((Join-Path $fresh.Config 'basic\scenes\Fresh.json')) | ConvertFrom-Json
    if ($scene.sources[0].settings.color -ne 7 -or $scene.modules.'output-timer'.streamTimerHours -ne 0) { throw 'Registration altered unrelated scene data.' }
    if ((Get-FileHash -LiteralPath (Join-Path $fresh.Config 'basic\scenes\Other.json')).Hash -ne $otherBefore) { throw 'Registration changed another scene collection.' }
    if (-not (Test-Path -LiteralPath (Join-Path $fresh.Config 'basic\scenes\Fresh.json.before-game-replay.bak'))) { throw 'Registration did not back up the scene collection.' }
    # Repeating setup is now an upgrade and must not add the script again.
    if ((Invoke-FreshInstall $fresh) -ne 'skipped' -or (Get-FreshScripts $fresh).Count -ne 2) { throw 'Upgrade re-registered the script.' }
    Write-Host 'PASS fresh install loads the script in the current scene collection once'

    $legacy = New-FreshFixture 'fresh-global-ini' 'global.ini' 'Fresh' '{"sources":[]}'
    if ((Invoke-FreshInstall $legacy) -ne 'registered' -or (Get-FreshScripts $legacy).Count -ne 1) { throw 'global.ini collection name was not resolved.' }
    $duplicate = New-FreshFixture 'fresh-old-copy' 'user.ini' 'Fresh.json' '{"sources":[],"modules":{"scripts-tool":[{"path":"D:/Old OBS/game-replay-auto.lua","settings":{}}]}}'
    if ((Invoke-FreshInstall $duplicate) -ne 'other-copy' -or (Get-FreshScripts $duplicate).Count -ne 1) { throw 'A second copy of the automation was registered.' }
    if ($script:lastRegistrationOther -ne 'D:/Old OBS/game-replay-auto.lua') { throw 'The other copy was not reported to Setup.' }
    $optOut = New-FreshFixture 'fresh-opt-out' 'user.ini' 'Fresh.json' '{"sources":[]}'
    if ((Invoke-FreshInstall $optOut -Skip) -ne 'skipped' -or (Get-FreshScripts $optOut).Count -ne 0) { throw 'SkipScriptRegistration was ignored.' }
    $missing = New-FreshFixture 'fresh-missing' 'user.ini' 'Gone.json' '{"sources":[]}' 'Gone'
    if ((Invoke-FreshInstall $missing) -ne 'no-collection') { throw 'A missing current collection was not reported.' }
    Write-Host 'PASS registration handles global.ini, existing copies, opt-out, and missing collections'

    # The edit must be a pure insertion: OBS reads 1.0 as a double and 1 as an
    # integer, and PowerShell 7 would rewrite date-like strings if re-serialized.
    $preservedScene = "{`n    `"current_scene`": `"Caf" + [char]0x00e9 + "`",`n    `"sources`": [`n        {`n            `"name`": `"Clock <&> 'q'`",`n" +
        "            `"settings`": {`n                `"text`": `"2026-11-28T10:00:00Z`",`n                `"opacity`": 1.0,`n                `"gain`": 1e0,`n                `"tiny`": 1e-05`n            }`n        }`n    ],`n" +
        "    `"modules`": {`n        `"scripts-tool`": [`n            {`n                `"path`": `"C:/other/script.lua`",`n                `"settings`": {}`n            }`n        ]`n    }`n}`n"
    $preserve = New-FreshFixture 'fresh-preserve' 'user.ini' 'Fresh.json' $preservedScene
    $preservePath = Join-Path $preserve.Config 'basic\scenes\Fresh.json'
    [IO.File]::WriteAllText($preservePath, $preservedScene, [Text.UTF8Encoding]::new($true))
    if ((Invoke-FreshInstall $preserve) -ne 'registered') { throw 'Pretty-printed scene was not registered.' }
    $after = [IO.File]::ReadAllText($preservePath)
    $entryText = ',{"path":' + (ConvertTo-Json -InputObject ((Join-Path $preserve.Scripts 'game-replay-auto.lua').Replace('\', '/')) -Compress) + ',"settings":{}}'
    $at = $after.IndexOf($entryText)
    if ($at -lt 0 -or $after.Remove($at, $entryText.Length) -cne $preservedScene) { throw 'Registration changed scene text other than its own entry.' }
    $rawAfter = [IO.File]::ReadAllBytes($preservePath)
    if ($rawAfter[0] -ne 0xEF -or $rawAfter[1] -ne 0xBB -or $rawAfter[2] -ne 0xBF) { throw 'Registration dropped the scene file byte-order mark.' }
    Write-Host 'PASS registration inserts only its entry and preserves numbers, dates, and encoding'

    # Uninstall keeps the sidecar config but removes the runtime and scene entry;
    # reinstalling must load the script again.
    $reinstall = New-FreshFixture 'fresh-reinstall' 'user.ini' 'Fresh.json' '{"sources":[]}'
    [IO.File]::WriteAllText((Join-Path $reinstall.Scripts 'game-replay-auto-config.txt'), "root_folder=$($reinstall.Replays)`r`n")
    if ((Invoke-FreshInstall $reinstall) -ne 'registered') { throw 'Reinstalling after uninstall did not load the script.' }
    $relocated = New-FreshFixture 'fresh-relocated' 'user.ini' 'Fresh.json' '{"sources":[]}'
    $elsewhere = Join-Path $tempRoot 'relocated-scenes'
    New-Item -ItemType Directory -Path $elsewhere -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $relocated.Config 'global.ini'), "[General]`r`nPre31Migrated=true`r`n[Locations]`r`nSceneCollections=$($elsewhere.Replace([string][char]92, [string][char]92 + [char]92))`r`n")
    if ((Invoke-FreshInstall $relocated) -ne 'custom-location' -or (Get-FreshScripts $relocated).Count -ne 0) { throw 'A relocated scene collection folder was not left alone.' }
    # An invalid file hint is ignored; the collection is still found by name.
    $strange = New-FreshFixture 'fresh-strange' 'user.ini' 'Bad|Name.json' '{"sources":[]}'
    if ((Invoke-FreshInstall $strange) -ne 'registered') { throw 'An invalid collection file name hint was not ignored safely.' }
    # OBS starts the collection named in SceneCollection; a stale file hint must not win.
    $stale = New-FreshFixture 'fresh-stale-hint' 'user.ini' 'Fresh.json' '{"name":"Old","sources":[]}' 'My Scenes'
    $mainScene = Join-Path $stale.Config 'basic\scenes\Main.json'
    [IO.File]::WriteAllText($mainScene, '{"name":"My Scenes","sources":[]}')
    if ((Invoke-FreshInstall $stale) -ne 'registered' -or (Get-FreshScripts $stale).Count -ne 0 -or
        @(([IO.File]::ReadAllText($mainScene) | ConvertFrom-Json).modules.'scripts-tool').Count -ne 1) {
        throw 'Registration did not follow the collection OBS will actually load.'
    }
    # "modul" + backslash + "u0065s" decodes to "modules".
    $escaped = New-FreshFixture 'fresh-escaped-key' 'user.ini' 'Fresh.json' ('{"modul' + [char]92 + 'u0065s":{"scripts-tool":[]},"sources":[]}')
    $escapedBefore = (Get-FileHash -LiteralPath (Join-Path $escaped.Config 'basic\scenes\Fresh.json')).Hash
    if ((Invoke-FreshInstall $escaped 3>$null) -ne 'unreadable' -or (Get-FileHash -LiteralPath (Join-Path $escaped.Config 'basic\scenes\Fresh.json')).Hash -ne $escapedBefore) {
        throw 'An escaped JSON key was not left alone.'
    }
    $odd = New-FreshFixture 'fresh-odd-entry' 'user.ini' 'Fresh.json' '{"sources":[],"modules":{"scripts-tool":[{"path":"C:/bad|<name>.lua","settings":{}},{"settings":{}},"text"]}}'
    if ((Invoke-FreshInstall $odd) -ne 'registered' -or (Get-FreshScripts $odd).Count -ne 4) { throw 'Malformed unrelated script entries broke registration.' }
    $unreadable = New-FreshFixture 'fresh-unreadable' 'user.ini' 'Fresh.json' '{"sources":['
    $unreadableBefore = (Get-FileHash -LiteralPath (Join-Path $unreadable.Config 'basic\scenes\Fresh.json')).Hash
    if ((Invoke-FreshInstall $unreadable 3>$null) -ne 'unreadable' -or (Get-FileHash -LiteralPath (Join-Path $unreadable.Config 'basic\scenes\Fresh.json')).Hash -ne $unreadableBefore) {
        throw 'A malformed scene collection was changed or failed the installation.'
    }
    Write-Host 'PASS registration handles reinstall, relocated collections, invalid names, odd entries, and malformed scenes'

    # OBS escapes backslashes in INI values, and PowerShell 7 must not turn a
    # date-like collection name into a date before comparing names.
    $backslashName = 'Campaign' + [char]92 + 'Tutorial'
    $iniEscaped = 'Campaign' + [char]92 + [char]92 + 'Tutorial'
    $backslash = New-FreshFixture 'fresh-ini-escape' 'user.ini' 'Campaign.json' '{"sources":[]}' $iniEscaped
    [IO.File]::WriteAllText((Join-Path $backslash.Config 'basic\scenes\Campaign.json'), ('{"name":' + (ConvertTo-Json -InputObject $backslashName -Compress) + ',"sources":[]}'))
    if ((Invoke-FreshInstall $backslash) -ne 'registered') { throw 'An escaped collection name in the INI was not decoded.' }
    $dated = New-FreshFixture 'fresh-date-name' 'user.ini' 'Dated.json' '{"sources":[]}' '2026-11-28T12:00:00Z'
    [IO.File]::WriteAllText((Join-Path $dated.Config 'basic\scenes\Dated.json'), '{"name":"2026-11-28T12:00:00Z","sources":[]}')
    if ((Invoke-FreshInstall $dated) -ne 'registered') { throw 'A date-like collection name was not matched.' }
    Write-Host 'PASS registration decodes OBS INI escapes and keeps collection names as text'

    # Test the path parser without running installer entrypoint code.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $ProjectRoot 'install.ps1'), [ref]$tokens, [ref]$errors)
    $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'ConvertTo-AbsolutePath' }, $false)
    . ([scriptblock]::Create($function.Extent.Text))
    foreach ($badPath in @('C:relative','\relative')) {
        $failed = $false
        try { ConvertTo-AbsolutePath -Path $badPath -Label 'Fixture' | Out-Null } catch { $failed = $true }
        if (-not $failed) { throw "Accepted a non-absolute path: $badPath" }
    }
    Write-Host 'PASS drive-relative paths are rejected'
    Write-Host "Installer behavioral tests passed ($($PSVersionTable.PSVersion))."
} finally {
    $fullTemp = [IO.Path]::GetFullPath($tempRoot)
    $expectedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Directory]::GetParent($fullTemp).FullName.TrimEnd('\') -eq $expectedParent -and
        [IO.Path]::GetFileName($fullTemp).StartsWith('obs-replay-installer-test-') -and (Test-Path -LiteralPath $fullTemp)) {
        Remove-Item -LiteralPath $fullTemp -Recurse -Force
    }
}
