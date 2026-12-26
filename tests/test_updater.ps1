<#
.SYNOPSIS
    Unit test suite for Eran's Nuclear Manager (PowerShell 5.1).
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolDir = Split-Path -Parent $scriptDir
$mainScript = Join-Path $toolDir 'nomm_gh_updater.ps1'

. $mainScript -LibraryOnly

$passed = 0
$failed = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -eq $Actual) {
        $script:passed++
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "  [FAIL] $Message (Expected: '$Expected', Actual: '$Actual')" -ForegroundColor Red
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:passed++
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
    }
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

# Redirect local/config paths into temp sandbox so real files are never touched
$origConfigPath = $script:ConfigPath
$origLocalDir = $script:LocalDir
$origBackupsDir = $script:BackupsDir
$origLogsDir = $script:LogsDir
$origStatePath = $script:StatePath
$origSecretsPath = $script:SecretsPath

$script:ConfigPath = Join-Path $tempRoot 'config.json'
$script:LocalDir = Join-Path $tempRoot 'local'
$script:BackupsDir = Join-Path $script:LocalDir 'backups'
$script:LogsDir = Join-Path $script:LocalDir 'logs'
$script:StatePath = Join-Path $script:LocalDir 'state.json'
$script:SecretsPath = Join-Path $script:LocalDir 'secrets.json'

try {
    Write-Host '1. Version normalization & SemVer comparison' -ForegroundColor Cyan
    Assert-Equal 1 (Compare-ModVersion '0.7.6' 'v0.7.5') '0.7.6 > v0.7.5'
    Assert-Equal 0 (Compare-ModVersion 'V1.0.2' '1.0.2') 'V1.0.2 == 1.0.2'
    Assert-Equal -1 (Compare-ModVersion '1.0.0-rc1' '1.0.0') '1.0.0-rc1 < 1.0.0'
    Assert-Equal 1 (Compare-ModVersion '1.0.0-rc2' '1.0.0-rc1') '1.0.0-rc2 > 1.0.0-rc1'
    Assert-Equal -1 (Compare-ModVersion '2.2.1' '2.10.0') '2.2.1 < 2.10.0'
    Assert-Equal '1.2.3' (Parse-ModVersion 'MyMod-v1.2.3').Normalized 'Strips tag prefix MyMod-v1.2.3'
    Assert-Equal 1 (Compare-ModVersion '1.2.3.1' '1.2.3') '4-part version 1.2.3.1 > 1.2.3'

    Write-Host '2. GitHub URL normalization' -ForegroundColor Cyan
    $gh1 = ConvertFrom-GitHubUrl 'https://github.com/baanish/NO-Map-Overhaul/releases/download/v0.7.5/NoMapOverhaul.zip'
    Assert-Equal 'baanish/no-map-overhaul' $gh1.Key 'Extracts owner/repo from release URL'
    $gh2 = ConvertFrom-GitHubUrl 'Owner/Repo.git'
    Assert-Equal 'owner/repo' $gh2.Key 'Extracts owner/repo from shorthand with .git'

    Write-Host '3. meta.json scanning across plugins, addons, and disabledPlugins' -ForegroundColor Cyan
    $mockGame = Join-Path $tempRoot 'MockGame'
    $p1 = Join-Path $mockGame 'BepInEx\plugins\NOSMR'
    $a1 = Join-Path $mockGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\aryx.fs41'
    $d1 = Join-Path $mockGame 'BepInEx\disabledPlugins\TestDisabled'
    $bp = Join-Path $mockGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    New-Item -ItemType Directory -Path $p1, $a1, $d1, $bp -Force | Out-Null

    # NOSMR style with fileName: null
    Write-Utf8NoBom -Path (Join-Path $p1 'meta.json') -Content '{"id":"NOSMR","artifact":{"fileName":null,"version":"1.2.5","category":null,"type":null,"gameVersion":null,"downloadUrl":"https://github.com/RaylaValdez/NOSMR/releases/download/v1.2.5/NOSMR.dll","downloadURL":null,"hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $a1 'meta.json') -Content '{"id":"aryx.fs41","artifact":{"fileName":"FS41_1.0.0.nobp","version":"1.0.0","category":"release","type":"addon","gameVersion":"0.35.0","downloadUrl":"https://github.com/Aryx3D/FS41/releases/download/1.0.0/FS41_1.0.0.nobp","hash":"sha256:abc","extends":{"id":"com.nikkorap.blueprinter","version":"2.2.0"},"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $d1 'meta.json') -Content '{"id":"TestDisabled","artifact":{"fileName":"Test.dll","version":"0.5.0","category":"preRelease","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/TestDisabled/releases/download/v0.5.0/Test.dll","hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $bp 'Blueprinter_2.2.1.dll') -Content 'old-bp'
    Write-Utf8NoBom -Path (Join-Path $bp 'meta.json') -Content '{"id":"com.nikkorap.blueprinter","artifact":{"fileName":"Blueprinter_2.2.1.dll","version":"2.2.1","category":"release","type":"plugin","gameVersion":"0.34.2","downloadUrl":"https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.2.1/Blueprinter_2.2.1.dll","hash":"sha256:old","extends":null,"dependencies":[],"incompatibilities":[]}}'
    # Loose unmanaged dll
    Write-Utf8NoBom -Path (Join-Path $mockGame 'BepInEx\plugins\LooseMod.dll') -Content 'loose'

    $cfg = Get-DefaultConfig
    $scan = Get-InstalledMods -GameDir $mockGame -Config $cfg
    Assert-Equal 4 $scan.NommMods.Count 'Found 4 NOMM mods (plugin + blueprinter + addon + disabled)'
    $nosmr = $scan.NommMods | Where-Object { $_.Id -eq 'NOSMR' }
    Assert-Equal 'NOSMR.dll' $nosmr.FileName 'Fallback fileName extracted from downloadUrl when null'
    $disabled = $scan.NommMods | Where-Object { $_.Id -eq 'TestDisabled' }
    Assert-True $disabled.IncludePrereleases 'preRelease category enables prereleases automatically'
    Assert-Equal 1 $scan.UnmanagedMods.Count 'Detected 1 unmanaged loose mod'

    Write-Host '4. Smart asset scoring & filtering' -ForegroundColor Cyan
    $mockAssets = @(
        [pscustomobject]@{ name = 'MyMod-v1.2.0-linux.tar.gz'; size = 1000; browser_download_url = 'https://example/linux.tar.gz' },
        [pscustomobject]@{ name = 'MyMod.pdb'; size = 500; browser_download_url = 'https://example/pdb' },
        [pscustomobject]@{ name = 'MyMod-v1.2.0.zip'; size = 2000; browser_download_url = 'https://example/regular.zip' },
        [pscustomobject]@{ name = 'MyMod-v1.2.0-nomm.zip'; size = 2100; browser_download_url = 'https://example/nomm.zip' },
        [pscustomobject]@{ name = 'MyMod.dll.sha256'; size = 64; browser_download_url = 'https://example/sha' }
    )
    $sel = Select-ReleaseAsset -Assets $mockAssets -ModType 'plugin' -ExistingFileName 'MyMod-v1.1.0-nomm.zip'
    Assert-Equal 'MyMod-v1.2.0-nomm.zip' $sel.Selected.Name 'Prefers matching *-nomm.zip over regular zip and ignores linux/pdb/sha256'
    Assert-True (-not $sel.Ambiguous) 'Unambiguous match against existing NOMM fileName'

    $addonAssets = @(
        [pscustomobject]@{ name = 'Plane_1.1.0.nobp'; size = 5000; browser_download_url = 'https://example/plane.nobp' },
        [pscustomobject]@{ name = 'Readme.txt'; size = 100; browser_download_url = 'https://example/readme.txt' }
    )
    $selAddon = Select-ReleaseAsset -Assets $addonAssets -ModType 'addon'
    Assert-Equal 'Plane_1.1.0.nobp' $selAddon.Selected.Name 'Selects .nobp for Blueprinter addon'

    Write-Host '5. Single DLL update preserves addons\ and writes meta.json without BOM' -ForegroundColor Cyan
    $newBpPath = Join-Path $tempRoot 'Blueprinter_2.3.0.dll'
    Write-Utf8NoBom -Path $newBpPath -Content 'new-bp-content'
    $bpBak = Backup-ModFolder -ModId 'com.nikkorap.blueprinter' -FolderPath $bp -MaxBackups 3
    $newHash = Install-ModAsset -AssetPath $newBpPath -AssetFileName 'Blueprinter_2.3.0.dll' -TargetFolder $bp -ModId 'com.nikkorap.blueprinter'
    $bpMeta = Read-JsonFile -Path (Join-Path $bp 'meta.json')
    Update-ModMetaJson -MetaPath (Join-Path $bp 'meta.json') -ExistingMeta $bpMeta -Version '2.3.0' -FileName 'Blueprinter_2.3.0.dll' -DownloadUrl 'https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.3.0/Blueprinter_2.3.0.dll' -Hash $newHash
    Assert-True (Test-Path -LiteralPath (Join-Path $bp 'Blueprinter_2.3.0.dll')) 'New Blueprinter DLL installed'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $bp 'Blueprinter_2.2.1.dll'))) 'Old versioned DLL removed'
    Assert-True (Test-Path -LiteralPath (Join-Path $a1 'meta.json')) 'Blueprinter addons\ folder preserved!'
    $rawBytes = [System.IO.File]::ReadAllBytes((Join-Path $bp 'meta.json'))
    Assert-True (-not ($rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)) 'meta.json has NO UTF-8 BOM'
    $updatedBpMeta = Read-JsonFile -Path (Join-Path $bp 'meta.json')
    Assert-Equal '2.3.0' $updatedBpMeta.artifact.version 'meta.json version updated to 2.3.0'

    Write-Host '6. Backup retention & rollback' -ForegroundColor Cyan
    for ($i = 0; $i -lt 5; $i++) {
        Start-Sleep -Milliseconds 15
        Backup-ModFolder -ModId 'com.nikkorap.blueprinter' -FolderPath $bp -MaxBackups 3 | Out-Null
    }
    $bakDirs = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'com.nikkorap.blueprinter') -Directory)
    Assert-Equal 3 $bakDirs.Count 'Backup retention capped at 3'
    $rbDir = Join-Path $tempRoot 'rb_mod'
    New-Item -ItemType Directory -Path $rbDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $rbDir 'mod.dll') -Content 'v1'
    $snap1 = Backup-ModFolder -ModId 'rb_mod' -FolderPath $rbDir -MaxBackups 3
    Write-Utf8NoBom -Path (Join-Path $rbDir 'mod.dll') -Content 'v2'
    Restore-ModBackup -ModId 'rb_mod' -BackupPath $snap1 -TargetFolder $rbDir
    Assert-Equal 'v1' ([System.IO.File]::ReadAllText((Join-Path $rbDir 'mod.dll'))) 'Rollback restores v1 content'

    Write-Host '7. Flat ZIP & nested BepInEx/plugins ZIP extraction' -ForegroundColor Cyan
    $flatStage = Join-Path $tempRoot 'flat_stage'
    New-Item -ItemType Directory -Path $flatStage -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $flatStage 'CoolMod.dll') -Content 'cool-dll'
    Write-Utf8NoBom -Path (Join-Path $flatStage 'cool.bundle') -Content 'cool-bundle'
    $flatZip = Join-Path $tempRoot 'CoolMod-v1.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($flatStage, $flatZip)
    $flatTarget = Join-Path $mockGame 'BepInEx\plugins\CoolMod'
    New-Item -ItemType Directory -Path $flatTarget -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $flatTarget 'meta.json') -Content '{"id":"CoolMod","artifact":{}}'
    Install-ModAsset -AssetPath $flatZip -AssetFileName 'CoolMod-v1.0.zip' -TargetFolder $flatTarget -ModId 'CoolMod' | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $flatTarget 'CoolMod.dll')) 'Flat zip extracted CoolMod.dll'
    Assert-True (Test-Path -LiteralPath (Join-Path $flatTarget 'meta.json')) 'Flat zip preserved meta.json'

    $nestedStage = Join-Path $tempRoot 'nested_stage'
    $nestedInner = Join-Path $nestedStage 'BepInEx\plugins\NestedMod'
    New-Item -ItemType Directory -Path $nestedInner -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $nestedInner 'NestedMod.dll') -Content 'nested-dll'
    $nestedZip = Join-Path $tempRoot 'NestedMod-v1.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($nestedStage, $nestedZip)
    $nestedTarget = Join-Path $mockGame 'BepInEx\plugins\NestedMod'
    New-Item -ItemType Directory -Path $nestedTarget -Force | Out-Null
    Install-ModAsset -AssetPath $nestedZip -AssetFileName 'NestedMod-v1.0.zip' -TargetFolder $nestedTarget -ModId 'NestedMod' | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $nestedTarget 'NestedMod.dll')) 'Nested BepInEx/plugins/NestedMod prefix stripped cleanly'

    Write-Host '8. NOMM Handoff (both newer local & newer NOMNOM cases)' -ForegroundColor Cyan
    # Case A: Local GitHub version (1.5.0) > NOMNOM version (1.4.0) -> keep newer local files, write meta.json
    $ghOnlyA = Join-Path $mockGame 'BepInEx\plugins\MyNewMod'
    New-Item -ItemType Directory -Path $ghOnlyA -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $ghOnlyA 'MyNewMod_1.5.0.dll') -Content 'newer-local-1.5.0'
    $cfg.githubMods = @(
        [pscustomobject]@{ name = 'MyNewMod'; repo = 'author/mynewmod'; type = 'plugin'; includePrereleases = $false; assetPattern = '*.dll'; installedVersion = '1.5.0'; installedTag = 'v1.5.0'; installedAsset = 'MyNewMod_1.5.0.dll'; downloadUrl = 'https://github.com/author/mynewmod/releases/download/v1.5.0/MyNewMod_1.5.0.dll' }
    )
    Save-Config -Config $cfg
    $fakeManifest = @(
        [pscustomobject]@{
            id = 'author.mynewmod'
            displayName = 'My New Mod'
            githubOwner = 'author'
            githubRepoName = 'mynewmod'
            artifacts = @(
                [pscustomobject]@{ fileName = 'MyNewMod_1.4.0.dll'; version = '1.4.0'; category = 'release'; type = 'plugin'; gameVersion = '0.35.0'; downloadUrl = 'https://github.com/author/mynewmod/releases/download/v1.4.0/MyNewMod_1.4.0.dll' }
            )
        }
    )
    $idx = Build-NomnomIndex -ManifestArray $fakeManifest
    $scanA = Get-InstalledMods -GameDir $mockGame -Config $cfg -NomnomIndex $idx
    $resA = Invoke-NommHandoff -GitHubMod $scanA.GitHubMods[0] -NomnomRecord $idx.ByRepo['author/mynewmod'][0] -GameDir $mockGame -Config $cfg -SkipProcessCheck
    Assert-True (-not $resA.Upgraded) 'Handoff kept newer local version without downgrading'
    Assert-Equal '1.5.0' $resA.Version 'Handoff preserved version 1.5.0'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\plugins\author.mynewmod\MyNewMod_1.5.0.dll')) 'Folder moved to official NOMM id path'
    $handoffMetaA = Read-JsonFile -Path (Join-Path $mockGame 'BepInEx\plugins\author.mynewmod\meta.json')
    Assert-Equal 'author.mynewmod' $handoffMetaA.id 'Handoff meta.json has official NOMM id'
    Assert-Equal '1.5.0' $handoffMetaA.artifact.version 'Handoff meta.json records newer 1.5.0'
    Assert-Equal 0 @($cfg.githubMods).Count 'Removed from githubMods after handoff'

    # Case B: NOMNOM version (2.0.0) > Local GitHub version (1.0.0) -> upgrades cleanly
    $ghOnlyB = Join-Path $mockGame 'BepInEx\plugins\UpgradeMod'
    New-Item -ItemType Directory -Path $ghOnlyB -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $ghOnlyB 'UpgradeMod_1.0.0.dll') -Content 'old-1.0.0'
    $upgradeAsset = Join-Path $tempRoot 'UpgradeMod_2.0.0.dll'
    Write-Utf8NoBom -Path $upgradeAsset -Content 'new-2.0.0'
    $cfg.githubMods = @(
        [pscustomobject]@{ name = 'UpgradeMod'; repo = 'author/upgrademod'; type = 'plugin'; includePrereleases = $false; assetPattern = '*.dll'; installedVersion = '1.0.0'; installedTag = 'v1.0.0'; installedAsset = 'UpgradeMod_1.0.0.dll'; downloadUrl = 'https://github.com/author/upgrademod/releases/download/v1.0.0/UpgradeMod_1.0.0.dll' }
    )
    Save-Config -Config $cfg
    $fakeManifestB = @(
        [pscustomobject]@{
            id = 'author.upgrademod'
            displayName = 'Upgrade Mod'
            githubOwner = 'author'
            githubRepoName = 'upgrademod'
            artifacts = @(
                [pscustomobject]@{ fileName = 'UpgradeMod_2.0.0.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'; gameVersion = '0.35.0'; downloadUrl = 'https://github.com/author/upgrademod/releases/download/v2.0.0/UpgradeMod_2.0.0.dll' }
            )
        }
    )
    $idxB = Build-NomnomIndex -ManifestArray $fakeManifestB
    $scanB = Get-InstalledMods -GameDir $mockGame -Config $cfg -NomnomIndex $idxB
    $resB = Invoke-NommHandoff -GitHubMod $scanB.GitHubMods[0] -NomnomRecord $idxB.ByRepo['author/upgrademod'][0] -GameDir $mockGame -Config $cfg -DownloadOverridePath $upgradeAsset -SkipProcessCheck
    Assert-True $resB.Upgraded 'Handoff upgraded when NOMNOM version > local version'
    Assert-Equal '2.0.0' $resB.Version 'Handoff upgraded version to 2.0.0'

    Write-Host '9. ETag 304 cache hit logic' -ForegroundColor Cyan
    $state = Load-State
    $callNum = 0
    $mockHttp = {
        param($u, $etag)
        $script:callNum++
        if ($script:callNum -eq 1) {
            return @{ StatusCode = 200; ETag = '"etag-1"'; Body = '[{"tag_name":"v1.0.0","prerelease":false,"draft":false,"assets":[]}]'; Error = $null }
        }
        return @{ StatusCode = 304; ETag = '"etag-1"'; Body = ''; Error = $null }
    }
    $r1 = Get-LatestGitHubRelease -Owner 'a' -Repo 'b' -State $state -MockTransport $mockHttp
    $r2 = Get-LatestGitHubRelease -Owner 'a' -Repo 'b' -State $state -MockTransport $mockHttp
    Assert-True (-not $r1.FromCache) 'First request fetched from origin (200)'
    Assert-True $r2.FromCache 'Second request served from ETag cache (304)'
    Assert-Equal '1.0.0' $r2.Version 'Cached 304 response returned valid release version'

    Write-Host '10. Portable zip export sanitization' -ForegroundColor Cyan
    Save-GitHubToken -Token 'ghp_FAKE_SECRET_TOKEN_123'
    $cfg.pinnedMods = @('ShouldNotBeExported')
    $cfg.githubMods = @(
        [pscustomobject]@{ name = 'ShareMe'; repo = 'someone/shareme'; type = 'plugin'; includePrereleases = $false; assetPattern = '*.dll'; installedVersion = '1.2.3'; installedTag = 'v1.2.3'; installedAsset = 'ShareMe.dll'; downloadUrl = 'https://example/ShareMe.dll' }
    )
    $exportZip = Join-Path $tempRoot 'export.zip'
    Export-PortableZip -Config $cfg -DestinationZip $exportZip -IncludeGitHubModList $true | Out-Null
    $z = [System.IO.Compression.ZipFile]::OpenRead($exportZip)
    try {
        $names = @($z.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
        Assert-True ($names -contains "Erans-Nuclear-Manager/Eran's Nuclear Manager.bat") 'Export includes launcher .bat'
        Assert-True ($names -contains 'Erans-Nuclear-Manager/nomm_gh_updater.ps1') 'Export includes main .ps1'
        Assert-True ($names -contains 'Erans-Nuclear-Manager/nomm_gh_gui.ps1') 'Export includes GUI host .ps1'
        Assert-True ($names -contains 'Erans-Nuclear-Manager/ui.html') 'Export includes ui.html'
        Assert-True (@($names | Where-Object { $_ -match 'local/|secrets\.json|state\.json|backups' }).Count -eq 0) 'Export excludes local/, secrets.json, state.json, backups'
        $cfgEntry = $z.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq 'Erans-Nuclear-Manager/config.json' }
        $reader = New-Object System.IO.StreamReader($cfgEntry.Open())
        $exportedCfg = $reader.ReadToEnd() | ConvertFrom-Json
        $reader.Dispose()
        Assert-Equal 0 @($exportedCfg.pinnedMods).Count 'Export resets pinnedMods'
        Assert-Equal 1 @($exportedCfg.githubMods).Count 'Export includes shared githubMods entry'
        Assert-True ($null -eq $exportedCfg.githubMods[0].PSObject.Properties['installedVersion']) 'Export strips local installedVersion'
    } finally {
        $z.Dispose()
    }

    $exportTokZip = Join-Path $tempRoot 'export_with_token.zip'
    Export-PortableZip -Config $cfg -DestinationZip $exportTokZip -IncludeGitHubModList $true -IncludeGitHubToken $true | Out-Null
    $zt = [System.IO.Compression.ZipFile]::OpenRead($exportTokZip)
    try {
        $tNames = @($zt.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
        Assert-True ($tNames -contains 'Erans-Nuclear-Manager/local/secrets.json') 'Opt-in token export includes local/secrets.json'
        Assert-True (@($tNames | Where-Object { $_ -match 'state\.json|backups|AGENTS\.md' }).Count -eq 0) 'Opt-in token export still excludes state.json, backups, AGENTS.md'
        $secEntry = $zt.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq 'Erans-Nuclear-Manager/local/secrets.json' }
        $secReader = New-Object System.IO.StreamReader($secEntry.Open())
        $secObj = $secReader.ReadToEnd() | ConvertFrom-Json
        $secReader.Dispose()
        Assert-Equal 'ghp_FAKE_SECRET_TOKEN_123' $secObj.githubToken 'Opt-in exported secrets.json contains expected token'
    } finally {
        $zt.Dispose()
    }

    Write-Host '11. NOMM-compatible Enable/Disable mod toggling' -ForegroundColor Cyan
    $togGame = Join-Path $tempRoot 'ToggleGame'
    $togPlug = Join-Path $togGame 'BepInEx\plugins\MyPlugin'
    $togBp = Join-Path $togGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    $togAddon = Join-Path $togBp 'addons\MyAddon'
    $togGh = Join-Path $togGame 'BepInEx\plugins\MyGhMod'
    New-Item -ItemType Directory -Path $togPlug, $togAddon, $togGh -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $togPlug 'meta.json') -Content '{"id":"MyPlugin","artifact":{"fileName":"MyPlugin.dll","version":"1.0.0","category":"release","type":"plugin","downloadUrl":"https://github.com/a/p/releases/download/v1.0.0/MyPlugin.dll","downloadURL":null,"hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $togBp 'meta.json') -Content '{"id":"com.nikkorap.blueprinter","artifact":{"fileName":"BP.dll","version":"2.2.1","category":"release","type":"plugin","downloadUrl":"https://github.com/a/bp/releases/download/2.2.1/BP.dll","downloadURL":null,"hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $togAddon 'meta.json') -Content '{"id":"MyAddon","artifact":{"fileName":"MyAddon.nobp","version":"1.0.0","category":"release","type":"addon","downloadUrl":"https://github.com/a/ad/releases/download/v1.0.0/MyAddon.nobp","downloadURL":null,"hash":null,"extends":{"id":"com.nikkorap.blueprinter","version":"2.2.1"},"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $togGh 'MyGhMod.dll') -Content 'gh-dll'

    $togCfg = Get-DefaultConfig
    $togCfg.githubMods = @(
        [pscustomobject]@{ name = 'MyGhMod'; repo = 'author/myghmod'; type = 'plugin'; includePrereleases = $false; assetPattern = '*.dll'; installedVersion = '1.0.0' }
    )
    $tScan = Get-InstalledMods -GameDir $togGame -Config $togCfg
    $mPlug = $tScan.NommMods | Where-Object { $_.Id -eq 'MyPlugin' }
    $mBp = $tScan.NommMods | Where-Object { $_.Id -eq 'com.nikkorap.blueprinter' }
    $mAddon = $tScan.NommMods | Where-Object { $_.Id -eq 'MyAddon' }
    $mGh = $tScan.GitHubMods | Where-Object { $_.Id -eq 'MyGhMod' }

    # Guard: cannot disable Blueprinter while addons exist
    $bpBlocked = $false
    try {
        Set-ModEnabledState -Mod $mBp -Enable $false -GameDir $togGame -SkipProcessCheck | Out-Null
    } catch {
        $bpBlocked = $true
    }
    Assert-True $bpBlocked 'Blocks disabling Blueprinter while enabled addons exist'

    # Plugin disable & enable
    $rDisPlug = Set-ModEnabledState -Mod $mPlug -Enable $false -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'disabled' $rDisPlug.Location 'Plugin moved to disabled location'
    Assert-True (Test-Path -LiteralPath (Join-Path $togGame 'BepInEx\disabledPlugins\MyPlugin\meta.json')) 'Plugin folder exists in disabledPlugins'
    $mPlug.FolderPath = $rDisPlug.FolderPath
    $rEnPlug = Set-ModEnabledState -Mod $mPlug -Enable $true -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'enabled-plugin' $rEnPlug.Location 'Plugin moved back to enabled-plugin'
    Assert-True (Test-Path -LiteralPath (Join-Path $togPlug 'meta.json')) 'Plugin folder restored to plugins'

    # Addon disable & enable
    $rDisAddon = Set-ModEnabledState -Mod $mAddon -Enable $false -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'disabled' $rDisAddon.Location 'Addon moved to disabledPlugins'
    Assert-True (Test-Path -LiteralPath (Join-Path $togGame 'BepInEx\disabledPlugins\MyAddon\meta.json')) 'Addon folder exists in disabledPlugins'
    $mAddon.FolderPath = $rDisAddon.FolderPath
    $rEnAddon = Set-ModEnabledState -Mod $mAddon -Enable $true -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'enabled-addon' $rEnAddon.Location 'Addon restored to Blueprinter addons folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $togAddon 'meta.json')) 'Addon meta.json back in addons folder'

    # GitHub-only mod disable & enable + scan detection
    $rDisGh = Set-ModEnabledState -Mod $mGh -Enable $false -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'disabled' $rDisGh.Location 'GitHub-only mod moved to disabledPlugins'
    $tScan2 = Get-InstalledMods -GameDir $togGame -Config $togCfg
    $mGhDis = $tScan2.GitHubMods | Where-Object { $_.Id -eq 'MyGhMod' }
    Assert-Equal 'disabled' $mGhDis.Location 'Scanner detects disabled GitHub-only mod'
    $rEnGh = Set-ModEnabledState -Mod $mGhDis -Enable $true -GameDir $togGame -SkipProcessCheck
    Assert-Equal 'enabled-plugin' $rEnGh.Location 'GitHub-only mod re-enabled cleanly'

    Write-Host '12. Enriched NOMNOM index metadata & Install-NomnomMod' -ForegroundColor Cyan
    $catManifest = @(
        [pscustomobject]@{
            id = 'test.plugin'
            displayName = 'Awesome Test Plugin'
            description = 'Makes planes cooler.'
            authors = @('Alice', 'Bob')
            tags = @('mod', 'Aircraft')
            imageUrl = 'https://raw.githubusercontent.com/alice/awesome-plugin/main/banner.png'
            urls = @([pscustomobject]@{ name = 'info'; url = 'https://github.com/alice/awesome-plugin/blob/main/README.md' })
            isClientOrServer = 'Client'
            downloadCount = 12345
            githubOwner = 'alice'
            githubRepoName = 'awesome-plugin'
            artifacts = @(
                [pscustomobject]@{ fileName = 'Awesome_1.2.0.dll'; version = '1.2.0'; category = 'release'; type = 'plugin'; gameVersion = '0.35.0'; downloadUrl = 'https://github.com/alice/awesome-plugin/releases/download/v1.2.0/Awesome_1.2.0.dll' }
            )
        },
        [pscustomobject]@{
            id = 'test.addon'
            displayName = 'Sky Hawk'
            description = 'A custom jet.'
            authors = @('Carol')
            tags = @('mod', 'Aircraft', 'blueprinter')
            downloadCount = 5432
            githubOwner = 'carol'
            githubRepoName = 'sky-hawk'
            artifacts = @(
                [pscustomobject]@{ fileName = 'SkyHawk_2.0.0.nobp'; version = '2.0.0'; category = 'release'; type = 'addon'; gameVersion = '0.35.0'; downloadUrl = 'https://github.com/carol/sky-hawk/releases/download/v2.0.0/SkyHawk_2.0.0.nobp'; extends = [pscustomobject]@{ id = 'com.nikkorap.blueprinter'; version = '2.2.0' } }
            )
        }
    )
    $catIdx = Build-NomnomIndex -ManifestArray $catManifest
    $pRec = $catIdx.ById['test.plugin']
    Assert-Equal 'Awesome Test Plugin' $pRec.DisplayName 'Index stores DisplayName'
    Assert-Equal 2 @($pRec.Authors).Count 'Index stores Authors'
    Assert-Equal 12345 $pRec.DownloadCount 'Index stores DownloadCount'
    Assert-Equal 'Makes planes cooler.' $pRec.Description 'Index stores Description'
    Assert-Equal 'https://raw.githubusercontent.com/alice/awesome-plugin/main/banner.png' $pRec.ImageUrl 'Index stores ImageUrl'
    Assert-Equal 1 @($pRec.Urls).Count 'Index stores Urls'
    Assert-Equal 'Client' $pRec.IsClientOrServer 'Index stores IsClientOrServer'

    $catGame = Join-Path $tempRoot 'CatGame'
    New-Item -ItemType Directory -Path (Join-Path $catGame 'BepInEx\plugins') -Force | Out-Null
    $fakePlugAsset = Join-Path $tempRoot 'Awesome_1.2.0.dll'
    Write-Utf8NoBom -Path $fakePlugAsset -Content 'plugin-bin'
    $instP = Install-NomnomMod -NomnomRecord $pRec -GameDir $catGame -DownloadOverridePath $fakePlugAsset
    Assert-Equal 'enabled-plugin' $instP.Location 'Install-NomnomMod places plugin in plugins folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $catGame 'BepInEx\plugins\test.plugin\Awesome_1.2.0.dll')) 'Installed plugin dll exists'
    $pMetaBytes = [System.IO.File]::ReadAllBytes((Join-Path $catGame 'BepInEx\plugins\test.plugin\meta.json'))
    Assert-True (-not ($pMetaBytes[0] -eq 0xEF -and $pMetaBytes[1] -eq 0xBB -and $pMetaBytes[2] -eq 0xBF)) 'Installed plugin meta.json has no BOM'

    $aRec = $catIdx.ById['test.addon']
    $fakeAddonAsset = Join-Path $tempRoot 'SkyHawk_2.0.0.nobp'
    Write-Utf8NoBom -Path $fakeAddonAsset -Content 'addon-bin'
    $instA = Install-NomnomMod -NomnomRecord $aRec -GameDir $catGame -DownloadOverridePath $fakeAddonAsset
    Assert-Equal 'enabled-addon' $instA.Location 'Install-NomnomMod places addon in Blueprinter addons folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $catGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\test.addon\SkyHawk_2.0.0.nobp')) 'Installed addon nobp exists'
    $aMeta = Read-JsonFile -Path (Join-Path $catGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\test.addon\meta.json')
    Assert-Equal 'addon' $aMeta.artifact.type 'Addon meta.json has type addon'

    Write-Host '13. Remove-InstalledMod (safe uninstall without backup + Blueprinter guard)' -ForegroundColor Cyan
    $rmCfg = Get-DefaultConfig
    $rmScan = Get-InstalledMods -GameDir $togGame -Config $rmCfg
    $rmBp = $rmScan.NommMods | Where-Object { $_.Id -eq 'com.nikkorap.blueprinter' }
    $rmPlug = $rmScan.NommMods | Where-Object { $_.Id -eq 'MyPlugin' }
    $bpRmBlocked = $false
    try {
        Remove-InstalledMod -Mod $rmBp -GameDir $togGame -Config $rmCfg -SkipProcessCheck | Out-Null
    } catch {
        $bpRmBlocked = $true
    }
    Assert-True $bpRmBlocked 'Blocks uninstalling Blueprinter while addons exist'
    $rmRes = Remove-InstalledMod -Mod $rmPlug -GameDir $togGame -Config $rmCfg -SkipProcessCheck
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $togGame 'BepInEx\plugins\MyPlugin'))) 'Uninstalled plugin folder removed'
    Assert-True ($null -eq $rmRes.BackupPath -and -not (Test-Path -LiteralPath (Join-Path $script:BackupsDir (Get-SafeFileName -Name $rmPlug.Id)))) 'Uninstall does not create a backup'

    Write-Host '14. AI config, secrets isolation, and Export-PortableZip AI-key exclusion' -ForegroundColor Cyan
    $aiDef = Get-DefaultConfig
    Assert-Equal 'commandcode' (Get-ObjectProperty -Object $aiDef -Name 'aiProvider') 'Default aiProvider is commandcode'
    Assert-Equal 'https://api.commandcode.ai/provider/v1' (Get-ObjectProperty -Object $aiDef -Name 'aiBaseUrl') 'Default aiBaseUrl is Command Code GOAT gateway'
    $ccPreset = Get-AiProviderDefaults -Provider 'commandcode'
    Assert-Equal 'https://api.commandcode.ai/provider/v1' $ccPreset.baseUrl 'Command Code preset baseUrl'
    $gPreset = Get-AiProviderDefaults -Provider 'google_ai_studio'
    Assert-Equal 'https://generativelanguage.googleapis.com/v1beta/openai' $gPreset.baseUrl 'Google AI Studio preset baseUrl'

    $oldEnvGh = $env:GITHUB_TOKEN
    $env:GITHUB_TOKEN = ''
    try {
        Save-GitHubToken -Token 'ghp_test_keep_me'
        Save-AiApiKey -ApiKey 'cc_secret_never_export'
        Assert-Equal 'ghp_test_keep_me' (Get-GitHubToken) 'Saving AI key preserves GitHub token'
        Assert-Equal 'cc_secret_never_export' (Get-AiApiKey) 'AI key round-trips from secrets.json'

        $expZipTok = Join-Path $tempRoot 'export_with_gh_token.zip'
        Export-PortableZip -Config $aiDef -DestinationZip $expZipTok -IncludeGitHubToken $true | Out-Null
        $expOut = Join-Path $tempRoot 'export_check_tok'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($expZipTok, $expOut)
        $expSecPath = Join-Path $expOut 'Erans-Nuclear-Manager\local\secrets.json'
        Assert-True (Test-Path -LiteralPath $expSecPath) 'Export with IncludeGitHubToken creates secrets.json'
        $expSec = Read-JsonFile -Path $expSecPath
        Assert-Equal 'ghp_test_keep_me' (Get-ObjectProperty -Object $expSec -Name 'githubToken') 'Exported secrets.json contains githubToken'
        Assert-Equal $null (Get-ObjectProperty -Object $expSec -Name 'aiApiKey') 'Exported secrets.json NEVER contains aiApiKey'

        $expZipClean = Join-Path $tempRoot 'export_no_token.zip'
        Export-PortableZip -Config $aiDef -DestinationZip $expZipClean -IncludeGitHubToken $false | Out-Null
        $expOutClean = Join-Path $tempRoot 'export_check_clean'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($expZipClean, $expOutClean)
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $expOutClean 'Erans-Nuclear-Manager\local\secrets.json'))) 'Clean export excludes secrets.json'

        Save-GitHubToken -Token ''
        Assert-Equal $null (Get-GitHubToken) 'Clearing GitHub token removes githubToken'
        Assert-Equal 'cc_secret_never_export' (Get-AiApiKey) 'Clearing GitHub token preserves aiApiKey'
        Save-AiApiKey -ApiKey ''
        Assert-Equal $null (Get-AiApiKey) 'Clearing AI key removes aiApiKey'
        Assert-True (-not (Test-Path -LiteralPath $script:SecretsPath)) 'secrets.json removed once both keys are empty'
    } finally {
        $env:GITHUB_TOKEN = $oldEnvGh
    }

    Write-Host '15. Mod Pack Export, Plan, and Apply (exact versions & Blueprinter safety)' -ForegroundColor Cyan
    $mpSrcGame = Join-Path $tempRoot 'ModPackSrcGame'
    $mpSrcBp = Join-Path $mpSrcGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    $mpSrcAddon = Join-Path $mpSrcGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\aryx.fs41'
    $mpSrcPlug = Join-Path $mpSrcGame 'BepInEx\plugins\NoMapOverhaul'
    $mpSrcDis = Join-Path $mpSrcGame 'BepInEx\disabledPlugins\DisabledMod'
    $mpSrcGh = Join-Path $mpSrcGame 'BepInEx\plugins\MyGhMod'
    $mpSrcUnm = Join-Path $mpSrcGame 'BepInEx\plugins\MapOverhaulGuard'
    New-Item -ItemType Directory -Path $mpSrcBp, $mpSrcAddon, $mpSrcPlug, $mpSrcDis, $mpSrcGh, $mpSrcUnm -Force | Out-Null

    Write-Utf8NoBom -Path (Join-Path $mpSrcBp 'Blueprinter_2.2.2.dll') -Content 'bp-222'
    Write-Utf8NoBom -Path (Join-Path $mpSrcBp 'meta.json') -Content '{"id":"com.nikkorap.blueprinter","artifact":{"fileName":"Blueprinter_2.2.2.dll","version":"2.2.2","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.2.2/Blueprinter_2.2.2.dll","hash":"sha256:bp222","extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpSrcAddon 'FS41_1.2.0.nobp') -Content 'fs41-120'
    Write-Utf8NoBom -Path (Join-Path $mpSrcAddon 'meta.json') -Content '{"id":"aryx.fs41","artifact":{"fileName":"FS41_1.2.0.nobp","version":"1.2.0","category":"release","type":"addon","gameVersion":"0.35.0","downloadUrl":"https://github.com/Aryx3D/FS41/releases/download/1.2.0/FS41_1.2.0.nobp","hash":"sha256:fs41","extends":{"id":"com.nikkorap.blueprinter","version":"2.2.2"},"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpSrcPlug 'NoMapOverhaul.dll') -Content 'nmo-078'
    Write-Utf8NoBom -Path (Join-Path $mpSrcPlug 'meta.json') -Content '{"id":"NoMapOverhaul","artifact":{"fileName":"NoMapOverhaul.dll","version":"0.7.8","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/baanish/NO-Map-Overhaul/releases/download/v0.7.8/NoMapOverhaul.dll","hash":"sha256:nmo","extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpSrcDis 'Disabled.dll') -Content 'dis-100'
    Write-Utf8NoBom -Path (Join-Path $mpSrcDis 'meta.json') -Content '{"id":"DisabledMod","artifact":{"fileName":"Disabled.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/Disabled/releases/download/v1.0.0/Disabled.dll","hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpSrcGh 'MyGhMod.dll') -Content 'gh-050'
    Write-Utf8NoBom -Path (Join-Path $mpSrcUnm 'Guard.dll') -Content 'unmanaged'

    $mpSrcCfg = Get-DefaultConfig
    $mpSrcCfg.githubMods = @(
        [pscustomobject]@{
            name               = 'MyGhMod'
            repo               = 'owner/myghmod'
            type               = 'plugin'
            includePrereleases = $false
            assetPattern       = 'MyGhMod*.dll'
            installedVersion   = '0.5.0'
            installedAsset     = 'MyGhMod.dll'
            downloadUrl        = 'https://github.com/owner/myghmod/releases/download/v0.5.0/MyGhMod.dll'
        }
    )

    $exportedPack = Export-ModPack -GameDir $mpSrcGame -Config $mpSrcCfg
    Assert-Equal 1 $exportedPack.schemaVersion 'Export-ModPack sets schemaVersion=1'
    Assert-Equal 4 $exportedPack.mods.Count 'Export-ModPack exports 4 enabled managed mods (excludes disabled)'
    Assert-Equal 'com.nikkorap.blueprinter' $exportedPack.mods[0].id 'Export-ModPack orders Blueprinter first'
    Assert-Equal 1 $exportedPack.unmanagedMods.Count 'Export-ModPack flags 1 unmanaged local mod'
    Assert-Equal 'MapOverhaulGuard' $exportedPack.unmanagedMods[0].name 'Export-ModPack records unmanaged mod name'

    # Round-trip through JSON to match real file import
    $packJson = $exportedPack | ConvertTo-Json -Depth 10
    $parsedPack = $packJson | ConvertFrom-Json

    # Build friend's game directory with mixed state:
    # - Blueprinter 2.2.0 (enabled, different version -> versionChange, must preserve addons\)
    # - ExtraAddon (enabled addon NOT in pack -> disable before anything else)
    # - NoMapOverhaul 0.7.8 (disabled, exact version -> enable without re-downloading)
    # - ExtraPlugin (enabled plugin NOT in pack -> disable when DisableOthers=true)
    # - Missing: aryx.fs41 and MyGhMod (-> install)
    $mpDstGame = Join-Path $tempRoot 'ModPackDstGame'
    $mpDstBp = Join-Path $mpDstGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    $mpDstExtraAddon = Join-Path $mpDstGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\extra.addon'
    $mpDstExtraPlug = Join-Path $mpDstGame 'BepInEx\plugins\ExtraPlugin'
    $mpDstDisNmo = Join-Path $mpDstGame 'BepInEx\disabledPlugins\NoMapOverhaul'
    New-Item -ItemType Directory -Path $mpDstBp, $mpDstExtraAddon, $mpDstExtraPlug, $mpDstDisNmo -Force | Out-Null

    Write-Utf8NoBom -Path (Join-Path $mpDstBp 'Blueprinter_2.2.0.dll') -Content 'bp-220-old'
    Write-Utf8NoBom -Path (Join-Path $mpDstBp 'meta.json') -Content '{"id":"com.nikkorap.blueprinter","artifact":{"fileName":"Blueprinter_2.2.0.dll","version":"2.2.0","category":"release","type":"plugin","gameVersion":"0.34.2","downloadUrl":"https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.2.0/Blueprinter_2.2.0.dll","hash":"sha256:bp220","extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpDstExtraAddon 'Extra.nobp') -Content 'extra-addon'
    Write-Utf8NoBom -Path (Join-Path $mpDstExtraAddon 'meta.json') -Content '{"id":"extra.addon","artifact":{"fileName":"Extra.nobp","version":"1.0.0","category":"release","type":"addon","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/Extra/releases/download/1.0.0/Extra.nobp","hash":null,"extends":{"id":"com.nikkorap.blueprinter","version":"2.2.0"},"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpDstExtraPlug 'Extra.dll') -Content 'extra-plug'
    Write-Utf8NoBom -Path (Join-Path $mpDstExtraPlug 'meta.json') -Content '{"id":"ExtraPlugin","artifact":{"fileName":"Extra.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/ExtraPlug/releases/download/1.0.0/Extra.dll","hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $mpDstDisNmo 'NoMapOverhaul.dll') -Content 'nmo-078-existing'
    Write-Utf8NoBom -Path (Join-Path $mpDstDisNmo 'meta.json') -Content '{"id":"NoMapOverhaul","artifact":{"fileName":"NoMapOverhaul.dll","version":"0.7.8","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/baanish/NO-Map-Overhaul/releases/download/v0.7.8/NoMapOverhaul.dll","hash":"sha256:nmo","extends":null,"dependencies":[],"incompatibilities":[]}}'

    $mpDstCfg = Get-DefaultConfig
    $planExact = Get-ModPackPlan -Pack $parsedPack -GameDir $mpDstGame -Config $mpDstCfg -DisableOthers $true
    Assert-Equal 2 $planExact.install.Count 'Plan identifies 2 mods to install (fs41 + MyGhMod)'
    Assert-Equal 1 $planExact.versionChange.Count 'Plan identifies 1 mod to change version (Blueprinter 2.2.0 -> 2.2.2)'
    Assert-Equal 1 $planExact.enable.Count 'Plan identifies 1 disabled exact-match mod to enable (NoMapOverhaul)'
    Assert-Equal 2 $planExact.disable.Count 'Exact match plan identifies 2 extra mods to disable'
    Assert-Equal 'extra.addon' $planExact.disable[0].id 'Exact match orders extra addon before extra plugin'
    Assert-Equal 1 $planExact.manualMods.Count 'Plan carries manual/unmanaged mods warning'

    $planAddOnly = Get-ModPackPlan -Pack $parsedPack -GameDir $mpDstGame -Config $mpDstCfg -DisableOthers $false
    Assert-Equal 0 $planAddOnly.disable.Count 'Non-exact-match plan disables 0 extra mods'

    # Invalid schema validation
    $badSchemaThrown = $false
    try {
        Get-ModPackPlan -Pack ([pscustomobject]@{ schemaVersion = 99; mods = @() }) -GameDir $mpDstGame -Config $mpDstCfg | Out-Null
    } catch {
        $badSchemaThrown = $true
    }
    Assert-True $badSchemaThrown 'Get-ModPackPlan rejects unsupported schemaVersion'

    # Offline asset resolver for deterministic Apply test
    $mpPayloadsDir = Join-Path $tempRoot 'ModPackPayloads'
    New-Item -ItemType Directory -Path $mpPayloadsDir -Force | Out-Null
    $pBp222 = Join-Path $mpPayloadsDir 'Blueprinter_2.2.2.dll'
    $pFs41 = Join-Path $mpPayloadsDir 'FS41_1.2.0.nobp'
    $pGh = Join-Path $mpPayloadsDir 'MyGhMod.dll'
    Write-Utf8NoBom -Path $pBp222 -Content 'bp-222-new'
    Write-Utf8NoBom -Path $pFs41 -Content 'fs41-120-new'
    Write-Utf8NoBom -Path $pGh -Content 'gh-050-new'

    $resolver = {
        param($packMod)
        switch ($packMod.id) {
            'com.nikkorap.blueprinter' { return [pscustomobject]@{ Path = $pBp222; FileName = 'Blueprinter_2.2.2.dll'; Version = '2.2.2'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
            'aryx.fs41'                { return [pscustomobject]@{ Path = $pFs41; FileName = 'FS41_1.2.0.nobp'; Version = '1.2.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
            'MyGhMod'                  { return [pscustomobject]@{ Path = $pGh; FileName = 'MyGhMod.dll'; Version = '0.5.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
            default                    { throw "Unexpected download for $($packMod.id)" }
        }
    }

    $applyRes = Invoke-ModPackApply -Pack $parsedPack -GameDir $mpDstGame -Config $mpDstCfg -DisableOthers $true -SkipProcessCheck -LocalAssetResolver $resolver
    Assert-Equal 0 $applyRes.errors.Count 'Invoke-ModPackApply completed with 0 errors'
    Assert-Equal 2 $applyRes.installed.Count 'Installed 2 new mods'
    Assert-Equal 1 $applyRes.versionChanged.Count 'Changed version of 1 mod (Blueprinter)'
    Assert-Equal 1 $applyRes.enabled.Count 'Enabled 1 exact-match mod without re-downloading'
    Assert-Equal 2 $applyRes.disabled.Count 'Disabled 2 extra mods'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstBp 'Blueprinter_2.2.2.dll')) 'Blueprinter updated to 2.2.2'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\aryx.fs41\FS41_1.2.0.nobp')) 'FS41 addon installed into Blueprinter addons\'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstGame 'BepInEx\plugins\NoMapOverhaul\NoMapOverhaul.dll')) 'NoMapOverhaul re-enabled into plugins\'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstGame 'BepInEx\disabledPlugins\extra.addon')) 'Extra addon disabled cleanly (not deleted)'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstGame 'BepInEx\disabledPlugins\ExtraPlugin')) 'Extra plugin disabled cleanly'
    Assert-True (Test-Path -LiteralPath (Join-Path $mpDstGame 'BepInEx\plugins\MyGhMod\MyGhMod.dll')) 'GitHub-only mod installed'
    Assert-Equal 1 @($mpDstCfg.githubMods | Where-Object { $_.name -eq 'MyGhMod' }).Count 'GitHub-only mod registered in config.githubMods'

    # Re-planning after apply should show 4 alreadyExact and 0 changes
    $planAfter = Get-ModPackPlan -Pack $parsedPack -GameDir $mpDstGame -Config $mpDstCfg -DisableOthers $true
    Assert-Equal 4 $planAfter.alreadyExact.Count 'After apply, all 4 pack mods are alreadyExact'
    Assert-Equal 0 $planAfter.install.Count 'After apply, 0 mods left to install'
    Assert-Equal 0 $planAfter.versionChange.Count 'After apply, 0 mods left to change version'
    Assert-Equal 0 $planAfter.disable.Count 'After apply, 0 extra mods left to disable'

    Write-Host '16. GitHub mod type preview auto-detection (Stage 1)' -ForegroundColor Cyan
    # NOMNOM catalog match
    $nomnomAddon = [pscustomobject]@{ Id = 'aryx.fs41'; Type = 'addon'; Extends = [pscustomobject]@{ id = 'com.nikkorap.blueprinter' } }
    $detNom = Resolve-GitHubModTypePreview -RepoKey 'aryx3d/fs41' -ExistingNomnom $nomnomAddon -Candidates @()
    Assert-Equal 'addon' $detNom.Type 'NOMNOM addon match returns addon'
    Assert-Equal 'high' $detNom.Confidence 'NOMNOM match has high confidence'

    # Direct .nobp asset
    $nobpCand = @([pscustomobject]@{ Name = 'CoolJet_1.0.0.nobp' })
    $detNobp = Resolve-GitHubModTypePreview -RepoKey 'someone/cooljet' -Candidates $nobpCand
    Assert-Equal 'addon' $detNobp.Type 'Direct .nobp asset returns addon'
    Assert-Equal 'high' $detNobp.Confidence 'Direct .nobp asset has high confidence'

    # Blueprinter core repo guard
    $bpZipCand = @([pscustomobject]@{ Name = 'Blueprinter_2.2.2.dll' })
    $bpMeta = [pscustomobject]@{ Description = 'Blueprinter mod loader for .nobp addons'; Topics = @('blueprinter'); ReadmeText = 'Install .nobp into com.nikkorap.blueprinter/addons' }
    $detBp = Resolve-GitHubModTypePreview -RepoKey 'nikkorap/noblueprinter-releases' -Candidates $bpZipCand -RepoMetadata $bpMeta
    Assert-Equal 'plugin' $detBp.Type 'Blueprinter core repo itself is always classified as plugin'
    Assert-Equal 'high' $detBp.Confidence 'Blueprinter core guard has high confidence'

    # Bullshark-style zip addon detected from repo description / README / release body
    $bullCand = @([pscustomobject]@{ Name = 'FS85C.Bullshark_1.3.1.zip' })
    $bullRel = [pscustomobject]@{ Release = [pscustomobject]@{ name = 'FS-85C Bullshark 1.3.1'; body = 'Requires BepInEx 5 and Blueprinter 2.2.1. The jet file is FS85C.Bullshark_1.2.0.nobp.' } }
    $bullMeta = [pscustomobject]@{ Description = 'FS-85C Bullshark: a flyable forward-swept fighter for Nuclear Option (Blueprinter)'; Topics = @(); ReadmeText = 'Built with Blueprinter.' }
    $detBull = Resolve-GitHubModTypePreview -RepoKey 'deworadityapanji-ai/fs85c-bullshark' -Candidates $bullCand -Release $bullRel -RepoMetadata $bullMeta
    Assert-Equal 'addon' $detBull.Type 'Bullshark-style zip with Blueprinter/.nobp metadata detects addon'
    Assert-Equal 'medium' $detBull.Confidence 'Text-based addon detection has medium confidence'

    # Regular BepInEx plugin mentioning Blueprinter compatibility casually -> stays plugin
    $plugCand = @([pscustomobject]@{ Name = 'HudTweak_1.0.0.zip' })
    $plugRel = [pscustomobject]@{ Release = [pscustomobject]@{ name = 'HUD Tweak 1.0'; body = 'Works fine alongside Blueprinter.' } }
    $plugMeta = [pscustomobject]@{ Description = 'Tweaks HUD colors for Nuclear Option'; Topics = @('bepinex'); ReadmeText = 'Compatible with Blueprinter and other mods.' }
    $detPlug = Resolve-GitHubModTypePreview -RepoKey 'author/hudtweak' -Candidates $plugCand -Release $plugRel -RepoMetadata $plugMeta
    Assert-Equal 'plugin' $detPlug.Type 'Plugin mentioning Blueprinter compatibility stays plugin'
    Assert-Equal 'low' $detPlug.Confidence 'Default plugin detection has low confidence'

    # Get-GitHubRepoMetadata mock transport (200 OK + 404 graceful fallback)
    $metaState = [pscustomobject]@{ httpCache = (New-Object System.Collections.Specialized.OrderedDictionary ([System.StringComparer]::OrdinalIgnoreCase)) }
    $readmeB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('# Test Mod\nRequires Blueprinter 2.2'))
    $mockOk = {
        param($u, $e)
        if ($u -like '*/readme') {
            return [pscustomobject]@{ StatusCode = 200; ETag = '"r1"'; Body = "{`"content`":`"$readmeB64`",`"encoding`":`"base64`"}"; Error = $null }
        }
        return [pscustomobject]@{ StatusCode = 200; ETag = '"m1"'; Body = '{"description":"Cool jet (Blueprinter)","topics":["nuclear-option","blueprinter"]}'; Error = $null }
    }
    $fetchedMeta = Get-GitHubRepoMetadata -Owner 'test' -Repo 'jet' -State $metaState -MockTransport $mockOk
    Assert-Equal 'Cool jet (Blueprinter)' $fetchedMeta.Description 'Get-GitHubRepoMetadata extracts repo description'
    Assert-True ($fetchedMeta.ReadmeText -like '*Requires Blueprinter*') 'Get-GitHubRepoMetadata decodes base64 README'

    $mockErr = { param($u, $e) return [pscustomobject]@{ StatusCode = 404; ETag = $null; Body = $null; Error = 'Not Found' } }
    $failedMeta = Get-GitHubRepoMetadata -Owner 'test' -Repo 'missing' -State $metaState -MockTransport $mockErr
    Assert-Equal '' $failedMeta.Description 'Get-GitHubRepoMetadata fails gracefully on 404'
    Assert-Equal '' $failedMeta.ReadmeText 'Get-GitHubRepoMetadata returns empty README on 404'

    Write-Host '17. Payload inspection (Stage 2) & hybrid/addon ZIP extraction' -ForegroundColor Cyan
    $stage2Dir = Join-Path $tempRoot 'Stage2Assets'
    New-Item -ItemType Directory -Path $stage2Dir -Force | Out-Null

    # Direct .nobp
    $s2Nobp = Join-Path $stage2Dir 'MyPlane.nobp'
    Write-Utf8NoBom -Path $s2Nobp -Content 'fake-nobp'
    $rNobp = Test-ModAssetIsBlueprinterAddon -AssetPath $s2Nobp -AssetFileName 'MyPlane.nobp'
    Assert-True $rNobp.IsAddon 'Direct .nobp detected as addon'
    Assert-Equal 'addon' $rNobp.Type 'Direct .nobp returns Type=addon'
    Assert-Equal 'high' $rNobp.Confidence 'Direct .nobp has high confidence'

    # Hybrid zip (Bullshark-style: BepInEx/plugins/com.nikkorap.blueprinter/addons/*.nobp + BepInEx/plugins/*.dll)
    $hybridZipPath = Join-Path $stage2Dir 'FS85C.Bullshark_1.3.1.zip'
    $hZip = [System.IO.Compression.ZipFile]::Open($hybridZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $e1 = $hZip.CreateEntry('BepInEx/plugins/com.nikkorap.blueprinter/addons/FS85C.Bullshark_1.2.0.nobp')
        $w1 = New-Object System.IO.StreamWriter($e1.Open()); $w1.Write('jet-data'); $w1.Dispose()
        $e2 = $hZip.CreateEntry('BepInEx/plugins/FS85CAvionics.dll')
        $w2 = New-Object System.IO.StreamWriter($e2.Open()); $w2.Write('dll-data'); $w2.Dispose()
    } finally { $hZip.Dispose() }

    $rHybrid = Test-ModAssetIsBlueprinterAddon -AssetPath $hybridZipPath -AssetFileName 'FS85C.Bullshark_1.3.1.zip'
    Assert-True $rHybrid.IsAddon 'Hybrid zip containing .nobp detected as addon'
    Assert-Equal 'addon' $rHybrid.Type 'Hybrid zip returns Type=addon'

    # Pure plugin zip
    $plugZipPath = Join-Path $stage2Dir 'NormalPlugin_1.0.0.zip'
    $pZip = [System.IO.Compression.ZipFile]::Open($plugZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $pe1 = $pZip.CreateEntry('BepInEx/plugins/NormalPlugin/NormalPlugin.dll')
        $pw1 = New-Object System.IO.StreamWriter($pe1.Open()); $pw1.Write('plugin-data'); $pw1.Dispose()
    } finally { $pZip.Dispose() }

    $rPlugZip = Test-ModAssetIsBlueprinterAddon -AssetPath $plugZipPath -AssetFileName 'NormalPlugin_1.0.0.zip'
    Assert-True (-not $rPlugZip.IsAddon) 'Standard plugin zip detected as plugin'
    Assert-Equal 'plugin' $rPlugZip.Type 'Standard plugin zip returns Type=plugin'

    # Addon-path-only zip (DLL inside com.nikkorap.blueprinter/addons/MyJet/MyJet.dll)
    $addonPathZip = Join-Path $stage2Dir 'MyJet_1.0.0.zip'
    $aZip = [System.IO.Compression.ZipFile]::Open($addonPathZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $ae1 = $aZip.CreateEntry('BepInEx/plugins/com.nikkorap.blueprinter/addons/MyJet/MyJet.dll')
        $aw1 = New-Object System.IO.StreamWriter($ae1.Open()); $aw1.Write('addon-dll'); $aw1.Dispose()
    } finally { $aZip.Dispose() }

    $rAddonPath = Test-ModAssetIsBlueprinterAddon -AssetPath $addonPathZip -AssetFileName 'MyJet_1.0.0.zip'
    Assert-True $rAddonPath.IsAddon 'Zip targeting com.nikkorap.blueprinter/addons/ detected as addon'

    # Install-ModAsset strips redundant com.nikkorap.blueprinter/addons/ and BepInEx/plugins/ cleanly for hybrid zip
    $bullTarget = Join-Path $tempRoot 'InstallBullshark'
    New-Item -ItemType Directory -Path $bullTarget -Force | Out-Null
    Install-ModAsset -AssetPath $hybridZipPath -AssetFileName 'FS85C.Bullshark_1.3.1.zip' -TargetFolder $bullTarget -ModId 'FS85C-Bullshark' | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $bullTarget 'FS85C.Bullshark_1.2.0.nobp')) 'Hybrid zip extracts .nobp cleanly to target root'
    Assert-True (Test-Path -LiteralPath (Join-Path $bullTarget 'FS85CAvionics.dll')) 'Hybrid zip extracts companion .dll cleanly to target root'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $bullTarget 'com.nikkorap.blueprinter'))) 'Hybrid zip does not leave nested com.nikkorap.blueprinter folder'

    # Install-ModAsset strips single-folder com.nikkorap.blueprinter/addons/MyJet/ cleanly
    $jetTarget = Join-Path $tempRoot 'InstallMyJet'
    New-Item -ItemType Directory -Path $jetTarget -Force | Out-Null
    Install-ModAsset -AssetPath $addonPathZip -AssetFileName 'MyJet_1.0.0.zip' -TargetFolder $jetTarget -ModId 'MyJet' | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $jetTarget 'MyJet.dll')) 'Addon zip strips com.nikkorap.blueprinter/addons/<single>/ prefix cleanly'

    # Real Mono.Cecil DLL inspection if real game folder is present
    $realGameDir = Split-Path -Parent $toolDir
    $realBpDll = Get-ChildItem -Path (Join-Path $realGameDir 'BepInEx\plugins\com.nikkorap.blueprinter') -Filter 'Blueprinter*.dll' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    $realAddonDll = Get-ChildItem -Path (Join-Path $realGameDir 'BepInEx\plugins\com.nikkorap.blueprinter\addons\aryx.fs41') -Filter '*.dll' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $realBpDll -and $null -ne $realAddonDll) {
        $rRealBp = Test-ModAssetIsBlueprinterAddon -AssetPath $realBpDll.FullName -AssetFileName $realBpDll.Name -GameDir $realGameDir
        Assert-True (-not $rRealBp.IsAddon) 'Real Blueprinter DLL itself is NOT classified as an addon'
        $rRealAddon = Test-ModAssetIsBlueprinterAddon -AssetPath $realAddonDll.FullName -AssetFileName $realAddonDll.Name -GameDir $realGameDir
        Assert-True $rRealAddon.IsAddon 'Real embedded-.nobp Blueprinter addon DLL IS detected as an addon'
    }

    Write-Host '17. Custom build detection & non-locking DLL metadata reading' -ForegroundColor Cyan
    $cbNewer = Test-CustomBuildMismatch -MetaVersion '0.4.0' -DllMeta ([pscustomobject]@{
        PluginName = 'zorduzd-eran'; PluginVersion = '0.4.4'; ProductVersion = '0.4.4-eran+abc1234'
    })
    Assert-True $cbNewer.IsCustomBuild 'Newer DLL version + custom ProductVersion tag flagged as custom build'
    Assert-Equal '0.4.4' $cbNewer.EffectiveVersion 'Custom build uses DLL BepInPlugin version as EffectiveVersion'

    $cbSameVerTag = Test-CustomBuildMismatch -MetaVersion '0.4.0' -DllMeta ([pscustomobject]@{
        PluginName = 'zorduzd-eran'; PluginVersion = '0.4.0'; ProductVersion = '0.4.0-eran+abc1234'
    })
    Assert-True $cbSameVerTag.IsCustomBuild 'Same numeric version with custom ProductVersion -tag flagged as custom build'
    Assert-Equal '0.4.0-eran' $cbSameVerTag.EffectiveVersion 'Custom tag on same numeric version uses ProductVersion without +commit'

    $cbOlderUpstream = Test-CustomBuildMismatch -MetaVersion '2.2.6' -DllMeta ([pscustomobject]@{
        PluginName = 'NoWingmen'; PluginVersion = '2.2.5'; ProductVersion = '2.2.5+cb2bba54'
    })
    Assert-True (-not $cbOlderUpstream.IsCustomBuild) 'Older upstream DLL version is NOT falsely flagged as custom build'
    Assert-Equal '2.2.6' $cbOlderUpstream.EffectiveVersion 'Non-custom mod retains meta.json version'

    $cbDefaultDotNet = Test-CustomBuildMismatch -MetaVersion '0.4.0' -DllMeta ([pscustomobject]@{
        PluginName = 'SomeMod'; PluginVersion = '0.4.0'; ProductVersion = '1.0.0+deadbeef'
    })
    Assert-True (-not $cbDefaultDotNet.IsCustomBuild) 'Default .NET SDK 1.0.0+sha ProductVersion is NOT falsely flagged as custom build'

    $cbExact = Test-CustomBuildMismatch -MetaVersion '0.7.8' -DllMeta ([pscustomobject]@{
        PluginName = 'NO Map Overhaul'; PluginVersion = '0.7.8'; ProductVersion = '0.7.8+d5d31453'
    })
    Assert-True (-not $cbExact.IsCustomBuild) 'Exact version match is NOT flagged as custom build'

    $realZorduzdDir = Join-Path $realGameDir 'BepInEx\plugins\Zorduzd'
    $realZorduzdDll = Join-Path $realZorduzdDir 'zorduzd.dll'
    $realZorduzdMeta = Join-Path $realZorduzdDir 'meta.json'
    if ((Test-Path -LiteralPath $realZorduzdDll -PathType Leaf) -and (Test-Path -LiteralPath $realZorduzdMeta -PathType Leaf)) {
        $zMetaObj = Read-JsonFile -Path $realZorduzdMeta
        $zMetaVer = [string]$zMetaObj.artifact.version
        $zDllMeta = Get-PluginDllMetadata -FolderPath $realZorduzdDir -ModId 'Zorduzd' -GameDir $realGameDir
        Assert-True ($null -ne $zDllMeta) 'Read metadata from real Zorduzd DLL'
        Assert-Equal 'zorduzd-eran' $zDllMeta.PluginName 'Real Zorduzd BepInPlugin name is zorduzd-eran'
        Assert-Equal '0.4.4' $zDllMeta.PluginVersion 'Real Zorduzd BepInPlugin version is 0.4.4'
        Assert-True ($zDllMeta.ProductVersion -like '0.4.4-eran+*') 'Real Zorduzd ProductVersion matches 0.4.4-eran+commit'
        $zCheck = Test-CustomBuildMismatch -MetaVersion $zMetaVer -DllMeta $zDllMeta
        Assert-True $zCheck.IsCustomBuild 'Real Zorduzd flagged as custom build against meta.json 0.4.0'
        Assert-Equal '0.4.4' $zCheck.EffectiveVersion 'Real Zorduzd EffectiveVersion is 0.4.4'
        # Verify DLL is NOT locked after reading
        $zLockOk = $false
        try {
            $zExcl = [System.IO.File]::Open($realZorduzdDll, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $zExcl.Dispose()
            $zLockOk = $true
        } catch { $zLockOk = $false }
        Assert-True $zLockOk 'Real Zorduzd DLL is not locked after metadata read'
    }

    Write-Host '18. Managed local mods (folders & loose files, enable/disable, addon routing, uninstall)' -ForegroundColor Cyan
    $locGame = Join-Path $tempRoot 'LocalModsGame'
    $locPlugins = Join-Path $locGame 'BepInEx\plugins'
    $locAddons = Join-Path $locPlugins 'com.nikkorap.blueprinter\addons'
    $locDisabled = Join-Path $locGame 'BepInEx\disabledPlugins'
    $locEnabledFolder = Join-Path $locPlugins 'MyLocalPlugin'
    $locDisabledFolder = Join-Path $locDisabled 'OldLocalPlugin'
    $locDisabledAddon = Join-Path $locDisabled 'LocalJetAddon'
    $locDisabledGhMod = Join-Path $locDisabled 'TrackedGhDisabled'
    New-Item -ItemType Directory -Path $locPlugins, $locAddons, $locDisabled, $locEnabledFolder, $locDisabledFolder, $locDisabledAddon, $locDisabledGhMod -Force | Out-Null

    Write-Utf8NoBom -Path (Join-Path $locPlugins 'com.nikkorap.blueprinter\meta.json') -Content '{"id":"com.nikkorap.blueprinter","artifact":{"fileName":"Blueprinter.dll","version":"2.2.2","category":"release","type":"plugin","downloadUrl":"https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.2.2/Blueprinter.dll"}}'
    Write-Utf8NoBom -Path (Join-Path $locEnabledFolder 'MyLocalPlugin.dll') -Content 'local-plugin'
    Write-Utf8NoBom -Path (Join-Path $locPlugins 'LooseLocal.dll') -Content 'loose-plugin'
    Write-Utf8NoBom -Path (Join-Path $locDisabledFolder 'OldLocalPlugin.dll') -Content 'disabled-local-plugin'
    Write-Utf8NoBom -Path (Join-Path $locDisabledAddon 'Jet_1.0.nobp') -Content 'disabled-local-addon'
    Write-Utf8NoBom -Path (Join-Path $locDisabled 'LooseAddon.nobp') -Content 'loose-disabled-addon'
    Write-Utf8NoBom -Path (Join-Path $locDisabledGhMod 'TrackedGhDisabled.dll') -Content 'gh-mod'

    $locCfg = Get-DefaultConfig
    $locCfg.includeDisabledPlugins = $true
    $locCfg.githubMods = @(
        [pscustomobject]@{
            name = 'TrackedGhDisabled'
            repo = 'owner/tracked-gh-disabled'
            type = 'plugin'
            includePrereleases = $false
            assetPattern = '*.dll'
            installedVersion = '1.0.0'
        }
    )

    $locScan = Get-InstalledMods -GameDir $locGame -Config $locCfg
    Assert-Equal 5 @($locScan.LocalMods).Count 'Discovers 5 local mods (enabled folder, loose dll, disabled folder, disabled addon folder, disabled loose nobp) without duplicating disabled GH mod'
    Assert-Equal 1 @($locScan.GitHubMods).Count 'Still tracks the disabled GitHub mod separately'
    Assert-Equal 2 @($locScan.UnmanagedMods).Count 'UnmanagedMods keeps only the 2 enabled local mods for Mod Pack export'

    $mEnabledFolder = @($locScan.LocalMods | Where-Object { $_.Id -eq 'MyLocalPlugin' })[0]
    $mLooseDll = @($locScan.LocalMods | Where-Object { $_.Id -eq 'LooseLocal.dll' })[0]
    $mDisabledFolder = @($locScan.LocalMods | Where-Object { $_.Id -eq 'OldLocalPlugin' })[0]
    $mDisabledAddon = @($locScan.LocalMods | Where-Object { $_.Id -eq 'LocalJetAddon' })[0]
    $mLooseNobp = @($locScan.LocalMods | Where-Object { $_.Id -eq 'LooseAddon.nobp' })[0]

    Assert-Equal 'Local' $mEnabledFolder.Source 'Local folder has Source = Local'
    Assert-Equal 'folder' $mEnabledFolder.Kind 'Local folder has Kind = folder'
    Assert-Equal 'enabled-plugin' $mEnabledFolder.Location 'Local folder location is enabled-plugin'
    Assert-Equal 'file' $mLooseDll.Kind 'Loose dll has Kind = file'
    Assert-Equal 'disabled' $mDisabledFolder.Location 'Disabled local folder has Location = disabled'
    Assert-Equal 'addon' $mDisabledAddon.Type 'Disabled local folder with .nobp detected as addon'
    Assert-Equal 'addon' $mLooseNobp.Type 'Disabled loose .nobp detected as addon'

    # Toggle disable & re-enable loose DLL
    $disLoose = Set-ModEnabledState -Mod $mLooseDll -Enable $false -GameDir $locGame -SkipProcessCheck
    Assert-Equal 'disabled' $disLoose.Location 'Loose DLL disabled cleanly'
    Assert-True (Test-Path -LiteralPath (Join-Path $locDisabled 'LooseLocal.dll') -PathType Leaf) 'Loose DLL moved to disabledPlugins'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $locPlugins 'LooseLocal.dll'))) 'Loose DLL removed from plugins'

    $mLooseDll.FolderPath = $disLoose.FolderPath
    $mLooseDll.Location = $disLoose.Location
    $enLoose = Set-ModEnabledState -Mod $mLooseDll -Enable $true -GameDir $locGame -SkipProcessCheck
    Assert-Equal 'enabled-plugin' $enLoose.Location 'Loose DLL re-enabled cleanly'
    Assert-True (Test-Path -LiteralPath (Join-Path $locPlugins 'LooseLocal.dll') -PathType Leaf) 'Loose DLL moved back to plugins'

    # Re-enable disabled local addon folder -> must land in blueprinter addons\
    $enAddon = Set-ModEnabledState -Mod $mDisabledAddon -Enable $true -GameDir $locGame -SkipProcessCheck
    Assert-Equal 'enabled-addon' $enAddon.Location 'Disabled local addon re-enabled as enabled-addon'
    Assert-True (Test-Path -LiteralPath (Join-Path $locAddons 'LocalJetAddon\Jet_1.0.nobp') -PathType Leaf) 'Disabled local addon moved into Blueprinter addons\'

    # Re-enable disabled loose .nobp -> must land in blueprinter addons\
    $enLooseNobp = Set-ModEnabledState -Mod $mLooseNobp -Enable $true -GameDir $locGame -SkipProcessCheck
    Assert-Equal 'enabled-addon' $enLooseNobp.Location 'Disabled loose .nobp re-enabled as enabled-addon'
    Assert-True (Test-Path -LiteralPath (Join-Path $locAddons 'LooseAddon.nobp') -PathType Leaf) 'Disabled loose .nobp moved into Blueprinter addons\'

    # Uninstall loose DLL deletes file without creating a backup
    $mLooseDll.FolderPath = $enLoose.FolderPath
    $uninstRes = Remove-InstalledMod -Mod $mLooseDll -GameDir $locGame -Config $locCfg -SkipProcessCheck
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $locPlugins 'LooseLocal.dll'))) 'Uninstalled loose DLL removed from plugins'
    Assert-True ($null -eq $uninstRes.BackupPath -and -not (Test-Path -LiteralPath (Join-Path $script:BackupsDir (Get-SafeFileName -Name 'LooseLocal.dll')))) 'Uninstalled loose DLL does not create a backup'

    # Export-ModPack includes enabled local mods in unmanagedMods (and excludes disabled ones)
    $locPack = Export-ModPack -GameDir $locGame -Config $locCfg
    Assert-Equal 3 @($locPack.unmanagedMods).Count 'Export-ModPack lists the 3 currently enabled local mods (MyLocalPlugin, LocalJetAddon, LooseAddon.nobp)'

    # Helper to compile tiny managed DLLs with [BepInPlugin] in temp folders only
    function New-SyntheticPluginDll {
        param(
            [Parameter(Mandatory = $true)][string]$OutputPath,
            [Parameter(Mandatory = $true)][string]$Guid,
            [Parameter(Mandatory = $true)][string]$PluginName,
            [Parameter(Mandatory = $true)][string]$Version,
            [string]$ProductVersion = ''
        )
        $parentDir = Split-Path -Parent $OutputPath
        if (-not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        $infoAttr = if (-not [string]::IsNullOrWhiteSpace($ProductVersion)) {
            "[assembly: System.Reflection.AssemblyInformationalVersion(`"$ProductVersion`")]"
        } else { '' }
        $safeClass = 'Plugin_' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $src = @"
using System;
$infoAttr
namespace BepInEx {
    [AttributeUsage(AttributeTargets.Class)]
    public class BepInPlugin : Attribute {
        public string GUID { get; private set; }
        public string Name { get; private set; }
        public string Version { get; private set; }
        public BepInPlugin(string guid, string name, string version) {
            GUID = guid; Name = name; Version = version;
        }
    }
}
namespace SyntheticTest {
    [BepInEx.BepInPlugin("$Guid", "$PluginName", "$Version")]
    public class $safeClass {}
}
"@
        Add-Type -TypeDefinition $src -OutputAssembly $OutputPath -OutputType Library
    }

    Write-Host '19. Mod Pack Export: custom build URL safety & verified custom source' -ForegroundColor Cyan
    $expGame = Join-Path $tempRoot 'ExportCustomGame'
    $expCustomDir = Join-Path $expGame 'BepInEx\plugins\NOCustomMaps'
    $expNormalDir = Join-Path $expGame 'BepInEx\plugins\NormalMod'
    New-Item -ItemType Directory -Path $expCustomDir, $expNormalDir -Force | Out-Null

    New-SyntheticPluginDll -OutputPath (Join-Path $expCustomDir 'NOCustomMaps.dll') -Guid 'NOCustomMaps' -PluginName 'NOCustomMaps' -Version '1.5.1'
    Write-Utf8NoBom -Path (Join-Path $expCustomDir 'meta.json') -Content '{"id":"NOCustomMaps","artifact":{"fileName":"NOCustomMaps_1.4.2.dll","version":"1.4.2","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/NOCustomMaps/releases/download/v1.4.2/NOCustomMaps_1.4.2.dll","hash":"sha256:old","extends":null,"dependencies":[],"incompatibilities":[]}}'

    New-SyntheticPluginDll -OutputPath (Join-Path $expNormalDir 'NormalMod.dll') -Guid 'NormalMod' -PluginName 'NormalMod' -Version '1.0.0'
    Write-Utf8NoBom -Path (Join-Path $expNormalDir 'meta.json') -Content '{"id":"NormalMod","artifact":{"fileName":"NormalMod_1.0.0.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/NormalMod/releases/download/v1.0.0/NormalMod_1.0.0.dll","hash":"sha256:norm","extends":null,"dependencies":[],"incompatibilities":[]}}'

    $expCfg = Get-DefaultConfig
    $expPack = Export-ModPack -GameDir $expGame -Config $expCfg
    $expCustom = @($expPack.mods | Where-Object { $_.id -eq 'NOCustomMaps' })[0]
    $expNormal = @($expPack.mods | Where-Object { $_.id -eq 'NormalMod' })[0]

    Assert-Equal '1.5.1' $expCustom.version 'Custom build exports real DLL version 1.5.1'
    Assert-Equal '1.4.2' $expCustom.metaVersion 'Custom build exports metaVersion 1.4.2'
    Assert-Equal '1.5.1' $expCustom.dllVersion 'Custom build exports dllVersion 1.5.1'
    Assert-True ([bool]$expCustom.isCustomBuild) 'Custom build sets isCustomBuild=true'
    Assert-Equal '' $expCustom.downloadUrl 'Custom build NEVER exports 1.4.2 meta.json downloadUrl for 1.5.1 DLL'
    Assert-Equal 'unverified' $expCustom.sourceStatus 'Custom build sets sourceStatus=unverified'

    Assert-Equal '1.0.0' $expNormal.version 'Normal mod exports version 1.0.0 unchanged'
    Assert-Equal '1.0.0' $expNormal.metaVersion 'Normal mod exports metaVersion 1.0.0'
    Assert-Equal '1.0.0' $expNormal.dllVersion 'Normal mod exports dllVersion 1.0.0'
    Assert-True (-not [bool]$expNormal.isCustomBuild) 'Normal mod sets isCustomBuild=false'
    Assert-Equal 'https://github.com/orig/NormalMod/releases/download/v1.0.0/NormalMod_1.0.0.dll' $expNormal.downloadUrl 'Normal mod keeps downloadUrl unchanged'
    Assert-Equal 'verified' $expNormal.sourceStatus 'Normal mod sets sourceStatus=verified'

    # Verify custom GitHub release asset URL (different repo allowed; DLL version must match)
    $wrongAssetDll = Join-Path $tempRoot 'wrong_142.dll'
    $rightAssetDll = Join-Path $tempRoot 'right_151.dll'
    New-SyntheticPluginDll -OutputPath $wrongAssetDll -Guid 'NOCustomMaps' -PluginName 'NOCustomMaps' -Version '1.4.2'
    New-SyntheticPluginDll -OutputPath $rightAssetDll -Guid 'NOCustomMaps' -PluginName 'NOCustomMaps' -Version '1.5.1'

    $badVerify = Set-VerifiedCustomModSource -ModId 'NOCustomMaps' -Url 'https://github.com/forkuser/NOCustomMaps-Fork/releases/download/v1.4.2/NOCustomMaps.dll' -GameDir $expGame -Config $expCfg -DownloadOverridePath $wrongAssetDll
    Assert-True (-not $badVerify.Ok) 'Rejects custom URL when downloaded DLL version (1.4.2) != installed DLL (1.5.1)'

    $goodVerify = Set-VerifiedCustomModSource -ModId 'NOCustomMaps' -Url 'https://github.com/forkuser/NOCustomMaps-Fork/releases/download/v1.5.1/NOCustomMaps.dll' -GameDir $expGame -Config $expCfg -DownloadOverridePath $rightAssetDll
    Assert-True $goodVerify.Ok 'Accepts custom URL from different repo when downloaded DLL matches installed 1.5.1'

    $expPackAfter = Export-ModPack -GameDir $expGame -Config $expCfg
    $expCustomAfter = @($expPackAfter.mods | Where-Object { $_.id -eq 'NOCustomMaps' })[0]
    Assert-Equal 'verified' $expCustomAfter.sourceStatus 'Remembered verified URL changes sourceStatus to verified'
    Assert-Equal 'https://github.com/forkuser/NOCustomMaps-Fork/releases/download/v1.5.1/NOCustomMaps.dll' $expCustomAfter.downloadUrl 'Exports remembered verified URL'
    Assert-Equal 'forkuser/NOCustomMaps-Fork' $expCustomAfter.repo 'Exports repo from verified custom URL'

    Write-Host '20. Mod Pack Import: pre-install DLL/URL version check & unverified custom handling' -ForegroundColor Cyan
    $impGame = Join-Path $tempRoot 'ImportVerifyGame'
    $impMapsDir = Join-Path $impGame 'BepInEx\plugins\NOCustomMaps'
    New-Item -ItemType Directory -Path $impMapsDir -Force | Out-Null
    $origMapsDllPath = Join-Path $impMapsDir 'NOCustomMaps.dll'
    New-SyntheticPluginDll -OutputPath $origMapsDllPath -Guid 'NOCustomMaps' -PluginName 'NOCustomMaps' -Version '1.4.0'
    $origMapsMetaJson = '{"id":"NOCustomMaps","artifact":{"fileName":"NOCustomMaps_1.4.0.dll","version":"1.4.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/NOCustomMaps/releases/download/v1.4.0/NOCustomMaps_1.4.0.dll","hash":"sha256:orig","extends":null,"dependencies":[],"incompatibilities":[]}}'
    Write-Utf8NoBom -Path (Join-Path $impMapsDir 'meta.json') -Content $origMapsMetaJson
    $origDllBytes = [System.IO.File]::ReadAllBytes($origMapsDllPath)

    # Downloaded assets:
    # 1) Buggy old pack: pack says 1.5.1, URL says v1.4.2, DLL is 1.4.2 -> MUST BLOCK
    # 2) Upstream quirk: pack says 2.2.6, URL says v2.2.6, DLL is 2.2.5 -> MUST INSTALL
    # 3) Unverified custom build with no URL and no bundled files -> MUST report "get this from your friend", never fallback
    $dlMaps142 = Join-Path $tempRoot 'dl_NOCustomMaps_1.4.2.dll'
    $dlWingmen225 = Join-Path $tempRoot 'dl_NoWingmen_2.2.6.dll'
    New-SyntheticPluginDll -OutputPath $dlMaps142 -Guid 'NOCustomMaps' -PluginName 'NOCustomMaps' -Version '1.4.2'
    New-SyntheticPluginDll -OutputPath $dlWingmen225 -Guid 'NoWingmen' -PluginName 'NoWingmen' -Version '2.2.5'

    $impPack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'NOCustomMaps'; displayName = 'NOCustomMaps'; source = 'NOMM'; type = 'plugin'
                version = '1.5.1'; fileName = 'NOCustomMaps_1.4.2.dll'
                downloadUrl = 'https://github.com/orig/NOCustomMaps/releases/download/v1.4.2/NOCustomMaps_1.4.2.dll'
                repo = 'orig/NOCustomMaps'
            },
            [pscustomobject]@{
                id = 'NoWingmen'; displayName = 'NoWingmen'; source = 'NOMM'; type = 'plugin'
                version = '2.2.6'; fileName = 'NoWingmen_2.2.6.dll'
                downloadUrl = 'https://github.com/orig/NoWingmen/releases/download/v2.2.6/NoWingmen_2.2.6.dll'
                repo = 'orig/NoWingmen'
            },
            [pscustomobject]@{
                id = 'UnverifiedCustom'; displayName = 'UnverifiedCustom'; source = 'NOMM'; type = 'plugin'
                version = '0.9.9'; isCustomBuild = $true; sourceStatus = 'unverified'
                fileName = ''; downloadUrl = ''; repo = 'orig/UnverifiedCustom'
            }
        )
        unmanagedMods = @()
    }

    $impCfg = Get-DefaultConfig
    $impPlan = Get-ModPackPlan -Pack $impPack -GameDir $impGame -Config $impCfg -DisableOthers $false
    Assert-True (@($impPlan.install | Where-Object { $_.id -eq 'UnverifiedCustom' }).Count -eq 0) 'Unverified custom build with no URL is not queued for auto-download'
    Assert-True (@($impPlan.manualMods | Where-Object { $_.name -like '*UnverifiedCustom*' -or (Get-ObjectProperty -Object $_ -Name 'id' -Default '') -eq 'UnverifiedCustom' }).Count -ge 1) 'Unverified custom build appears in manualMods (get from friend)'

    $unverifiedResolverCalled = $false
    $impResolver = {
        param($packMod)
        switch ($packMod.id) {
            'NOCustomMaps' { return [pscustomobject]@{ Path = $dlMaps142; FileName = 'NOCustomMaps_1.4.2.dll'; Version = '1.5.1'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
            'NoWingmen'    { return [pscustomobject]@{ Path = $dlWingmen225; FileName = 'NoWingmen_2.2.6.dll'; Version = '2.2.6'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
            'UnverifiedCustom' { $script:unverifiedResolverCalled = $true; throw 'Should never try to download unverified custom build' }
            default { throw "Unexpected mod $($packMod.id)" }
        }
    }

    $impRes = Invoke-ModPackApply -Pack $impPack -GameDir $impGame -Config $impCfg -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $impResolver
    Assert-Equal 1 $impRes.errors.Count 'Mismatched 1.5.1 pack with 1.4.2 URL+DLL is blocked with 1 error'
    Assert-True ($impRes.errors[0].error -match '1\.5\.1' -and $impRes.errors[0].error -match '1\.4\.2') 'Block error reports expected (1.5.1) and actual (1.4.2) versions'
    $afterDllBytes = [System.IO.File]::ReadAllBytes($origMapsDllPath)
    Assert-Equal ([System.BitConverter]::ToString($origDllBytes)) ([System.BitConverter]::ToString($afterDllBytes)) 'Blocked mod DLL left byte-identical'
    $afterMapsMeta = Read-JsonFile -Path (Join-Path $impMapsDir 'meta.json')
    Assert-Equal '1.4.0' $afterMapsMeta.artifact.version 'Blocked mod meta.json left unchanged (never written as 1.5.1)'
    Assert-Equal 1 $impRes.installed.Count 'Other mod (NoWingmen with older DLL 2.2.5 but matching URL 2.2.6) still installs'
    Assert-Equal 'NoWingmen' $impRes.installed[0].id 'NoWingmen installed cleanly'
    Assert-True (-not $unverifiedResolverCalled) 'Unverified custom build was never downloaded or replaced by catalog'
    Assert-True (@($impRes.warnings | Where-Object { $_ -match 'UnverifiedCustom' -and $_ -match 'friend' }).Count -ge 1) 'Unverified custom build reported as get this from your friend'

    Write-Host '21. Scanner: mislabelled older DLL version mismatch & preview version details' -ForegroundColor Cyan
    $mmFlag = Test-CustomBuildMismatch -MetaVersion '1.5.1' -DllMeta ([pscustomobject]@{
        PluginName = 'NOCustomMaps'; PluginVersion = '1.4.2'; ProductVersion = '1.4.2'
    }) -FileName 'NOCustomMaps_1.4.2.dll' -DownloadUrl 'https://github.com/orig/NOCustomMaps/releases/download/v1.4.2/NOCustomMaps_1.4.2.dll'
    Assert-True ([bool]$mmFlag.HasVersionMismatch) 'meta 1.5.1 + 1.4.2 URL + 1.4.2 DLL -> HasVersionMismatch=true'
    Assert-True (-not [bool]$mmFlag.IsCustomBuild) 'Mislabelled older DLL is NOT marked as IsCustomBuild'

    $mmOk = Test-CustomBuildMismatch -MetaVersion '2.2.6' -DllMeta ([pscustomobject]@{
        PluginName = 'NoWingmen'; PluginVersion = '2.2.5'; ProductVersion = '2.2.5'
    }) -FileName 'NoWingmen_2.2.6.dll' -DownloadUrl 'https://github.com/orig/NoWingmen/releases/download/v2.2.6/NoWingmen_2.2.6.dll'
    Assert-True (-not [bool]$mmOk.HasVersionMismatch) 'meta 2.2.6 + 2.2.6 URL + older DLL 2.2.5 -> NOT flagged'

    # End-to-end through Get-InstalledMods + Get-ModPackPlan
    $mmGame = Join-Path $tempRoot 'MismatchScanGame'
    $mmModDir = Join-Path $mmGame 'BepInEx\plugins\MislabelledMod'
    New-Item -ItemType Directory -Path $mmModDir -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $mmModDir 'MislabelledMod.dll') -Guid 'MislabelledMod' -PluginName 'MislabelledMod' -Version '1.4.2'
    Write-Utf8NoBom -Path (Join-Path $mmModDir 'meta.json') -Content '{"id":"MislabelledMod","artifact":{"fileName":"MislabelledMod_1.4.2.dll","version":"1.5.1","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/MislabelledMod/releases/download/v1.4.2/MislabelledMod_1.4.2.dll","hash":"sha256:x","extends":null,"dependencies":[],"incompatibilities":[]}}'
    $mmScan = Get-InstalledMods -GameDir $mmGame -Config (Get-DefaultConfig)
    $mmRec = @($mmScan.NommMods | Where-Object { $_.Id -eq 'MislabelledMod' })[0]
    Assert-True ([bool]$mmRec.HasVersionMismatch) 'Get-InstalledMods flags HasVersionMismatch on mislabelled older DLL'

    $mmPack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'MislabelledMod'; displayName = 'MislabelledMod'; source = 'NOMM'; type = 'plugin'
                version = '1.6.0'; fileName = 'MislabelledMod_1.6.0.dll'
                downloadUrl = 'https://github.com/orig/MislabelledMod/releases/download/v1.6.0/MislabelledMod_1.6.0.dll'
            }
        )
        unmanagedMods = @()
    }
    $mmPlan = Get-ModPackPlan -Pack $mmPack -GameDir $mmGame -Config (Get-DefaultConfig) -DisableOthers $false
    Assert-Equal 1 $mmPlan.versionChange.Count 'Plan queues versionChange for MislabelledMod'
    Assert-Equal '1.4.2' $mmPlan.versionChange[0].installedDllVersion 'Preview includes installedDllVersion 1.4.2'
    Assert-Equal '1.5.1' $mmPlan.versionChange[0].installedMetaVersion 'Preview includes installedMetaVersion 1.5.1'
    Assert-Equal '1.6.0' $mmPlan.versionChange[0].targetVersion 'Preview includes pack targetVersion 1.6.0'

    Write-Host '22. Mod Pack Import: protect custom builds (versionChange & exact-match disable)' -ForegroundColor Cyan
    $cbGame = Join-Path $tempRoot 'CustomBuildProtectGame'
    $cbZorDir = Join-Path $cbGame 'BepInEx\plugins\Zorduzd'
    $cbExtraDir = Join-Path $cbGame 'BepInEx\plugins\ExtraCustom'
    New-Item -ItemType Directory -Path $cbZorDir, $cbExtraDir -Force | Out-Null

    $cbZorDll = Join-Path $cbZorDir 'zorduzd.dll'
    $cbZorCfg = Join-Path $cbZorDir 'zorduzd.cfg'
    New-SyntheticPluginDll -OutputPath $cbZorDll -Guid 'Zorduzd' -PluginName 'zorduzd-eran' -Version '0.4.3' -ProductVersion '0.4.3-eran+abc'
    Write-Utf8NoBom -Path $cbZorCfg -Content 'custom_setting = 99'
    Write-Utf8NoBom -Path (Join-Path $cbZorDir 'meta.json') -Content '{"id":"Zorduzd","artifact":{"fileName":"zorduzd.dll","version":"0.4.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/Zorduzd/releases/download/v0.4.0/zorduzd.dll","hash":"sha256:z040","extends":null,"dependencies":[],"incompatibilities":[]}}'

    $cbExtraDll = Join-Path $cbExtraDir 'ExtraCustom.dll'
    New-SyntheticPluginDll -OutputPath $cbExtraDll -Guid 'ExtraCustom' -PluginName 'ExtraCustom' -Version '2.0.0' -ProductVersion '2.0.0-custom'
    Write-Utf8NoBom -Path (Join-Path $cbExtraDir 'meta.json') -Content '{"id":"ExtraCustom","artifact":{"fileName":"ExtraCustom.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/ExtraCustom/releases/download/v1.0.0/ExtraCustom.dll","hash":"sha256:e100","extends":null,"dependencies":[],"incompatibilities":[]}}'

    $origZorDllBytes = [System.IO.File]::ReadAllBytes($cbZorDll)
    $origZorCfgBytes = [System.IO.File]::ReadAllBytes($cbZorCfg)

    $cbPack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'Zorduzd'; displayName = 'Zorduzd'; source = 'NOMM'; type = 'plugin'
                version = '0.4.0'; fileName = 'zorduzd_0.4.0.zip'
                downloadUrl = 'https://github.com/orig/Zorduzd/releases/download/v0.4.0/zorduzd_0.4.0.zip'
            }
        )
        unmanagedMods = @()
    }

    # Plan must list custom builds separately (both versionChange and exact-match disable)
    $cbPlan = Get-ModPackPlan -Pack $cbPack -GameDir $cbGame -Config (Get-DefaultConfig) -DisableOthers $true
    Assert-Equal 0 $cbPlan.versionChange.Count 'Custom build Zorduzd is NOT in auto-applied versionChange'
    Assert-Equal 0 $cbPlan.disable.Count 'Custom build ExtraCustom is NOT in auto-applied disable'
    Assert-Equal 2 $cbPlan.customBuilds.Count 'Plan lists both custom builds separately in customBuilds'
    $cbZorPlan = @($cbPlan.customBuilds | Where-Object { $_.id -eq 'Zorduzd' })[0]
    $cbExtraPlan = @($cbPlan.customBuilds | Where-Object { $_.id -eq 'ExtraCustom' })[0]
    Assert-Equal 'versionChange' $cbZorPlan.action 'Zorduzd custom build action is versionChange'
    Assert-Equal 'keep' $cbZorPlan.defaultAction 'Zorduzd custom build defaults to keep'
    Assert-Equal 'disable' $cbExtraPlan.action 'ExtraCustom custom build action is disable'

    # Prepare official 0.4.0 zip payload containing zorduzd.dll (0.4.0) + zorduzd.cfg (official)
    $cbStage = Join-Path $tempRoot 'zor040_stage'
    New-Item -ItemType Directory -Path $cbStage -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $cbStage 'zorduzd.dll') -Guid 'Zorduzd' -PluginName 'Zorduzd' -Version '0.4.0'
    Write-Utf8NoBom -Path (Join-Path $cbStage 'zorduzd.cfg') -Content 'custom_setting = 0'
    $cbOfficialZip = Join-Path $tempRoot 'zorduzd_0.4.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($cbStage, $cbOfficialZip)

    $cbResolver = {
        param($packMod)
        return [pscustomobject]@{ Path = $cbOfficialZip; FileName = 'zorduzd_0.4.0.zip'; Version = '0.4.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false }
    }

    # Apply WITHOUT confirmation -> custom DLL, cfg, and ExtraCustom must remain untouched & byte-identical
    $cbApplyNoConfirm = Invoke-ModPackApply -Pack $cbPack -GameDir $cbGame -Config (Get-DefaultConfig) -DisableOthers $true -SkipProcessCheck -LocalAssetResolver $cbResolver
    Assert-Equal 0 $cbApplyNoConfirm.versionChanged.Count 'Without confirmation, Zorduzd is NOT replaced'
    Assert-Equal 0 $cbApplyNoConfirm.disabled.Count 'Without confirmation, ExtraCustom is NOT disabled'
    Assert-Equal ([System.BitConverter]::ToString($origZorDllBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($cbZorDll))) 'Without confirmation, custom DLL is byte-identical'
    Assert-Equal ([System.BitConverter]::ToString($origZorCfgBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($cbZorCfg))) 'Without confirmation, custom cfg is byte-identical'
    Assert-True (Test-Path -LiteralPath $cbExtraDll -PathType Leaf) 'Without confirmation, ExtraCustom stays enabled'

    # Apply WITH confirmation for Zorduzd and ExtraCustom -> backed up, then replaced / disabled
    $cbApplyConfirmed = Invoke-ModPackApply -Pack $cbPack -GameDir $cbGame -Config (Get-DefaultConfig) -DisableOthers $true -SkipProcessCheck -LocalAssetResolver $cbResolver -ConfirmCustomBuildIds @('Zorduzd', 'ExtraCustom')
    Assert-Equal 1 $cbApplyConfirmed.versionChanged.Count 'With confirmation, Zorduzd is replaced'
    Assert-Equal 1 $cbApplyConfirmed.disabled.Count 'With confirmation, ExtraCustom is disabled'
    $zorBackups = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'Zorduzd') -Directory -ErrorAction SilentlyContinue)
    Assert-True ($zorBackups.Count -ge 1) 'Confirmed custom build was backed up before replacing'
    $replacedZorMeta = Get-PluginDllMetadata -FolderPath $cbZorDir -ModId 'Zorduzd' -GameDir $cbGame
    Assert-Equal '0.4.0' $replacedZorMeta.PluginVersion 'Confirmed Zorduzd replaced with official 0.4.0 DLL'
    Assert-True (Test-Path -LiteralPath (Join-Path $cbGame 'BepInEx\disabledPlugins\ExtraCustom\ExtraCustom.dll') -PathType Leaf) 'Confirmed ExtraCustom moved to disabledPlugins'

    Write-Host '23. Preserve user data (maps\, *.nomapz, *.cfg, .cfg.new, backup exclusion & auto-restore)' -ForegroundColor Cyan
    $udDir = Join-Path $tempRoot 'UserDataMod'
    $udMapsDir = Join-Path $udDir 'maps'
    New-Item -ItemType Directory -Path $udMapsDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $udDir 'Mod.dll') -Content 'dll-v1'
    Write-Utf8NoBom -Path (Join-Path $udDir 'meta.json') -Content '{"id":"UserDataMod","artifact":{"version":"1.0.0"}}'
    Write-Utf8NoBom -Path (Join-Path $udDir 'user.cfg') -Content 'edited_by_user = true'
    Write-Utf8NoBom -Path (Join-Path $udMapsDir 'test.nomapz') -Content 'huge-map-data'
    Write-Utf8NoBom -Path (Join-Path $udDir 'root_map.nomapz') -Content 'root-map-data'

    # 1) Backup must NOT copy maps\ or *.nomapz into backup folder
    $udBackup = Backup-ModFolder -ModId 'UserDataMod' -FolderPath $udDir -MaxBackups 3
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $udBackup 'maps'))) 'Backup-ModFolder excludes maps\ directory'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $udBackup 'root_map.nomapz'))) 'Backup-ModFolder excludes *.nomapz files'
    Assert-True (Test-Path -LiteralPath (Join-Path $udBackup 'Mod.dll') -PathType Leaf) 'Backup-ModFolder still backs up Mod.dll'

    # 2) Version change with a zip containing a different user.cfg
    $udV2Stage = Join-Path $tempRoot 'ud_v2_stage'
    New-Item -ItemType Directory -Path $udV2Stage -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $udV2Stage 'Mod.dll') -Content 'dll-v2'
    Write-Utf8NoBom -Path (Join-Path $udV2Stage 'user.cfg') -Content 'default_from_v2 = false'
    $udV2Zip = Join-Path $tempRoot 'UserDataMod_2.0.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($udV2Stage, $udV2Zip)

    $udNotices = New-Object System.Collections.Generic.List[string]
    Install-ModAsset -AssetPath $udV2Zip -AssetFileName 'UserDataMod_2.0.0.zip' -TargetFolder $udDir -ModId 'UserDataMod' -Notices $udNotices | Out-Null
    Assert-Equal 'dll-v2' ([System.IO.File]::ReadAllText((Join-Path $udDir 'Mod.dll'))) 'Version change updated Mod.dll to v2'
    Assert-True (Test-Path -LiteralPath (Join-Path $udMapsDir 'test.nomapz') -PathType Leaf) 'maps\test.nomapz survived version change'
    Assert-True (Test-Path -LiteralPath (Join-Path $udDir 'root_map.nomapz') -PathType Leaf) 'root_map.nomapz survived version change'
    Assert-Equal 'edited_by_user = true' ([System.IO.File]::ReadAllText((Join-Path $udDir 'user.cfg'))) 'Edited user.cfg survived version change unchanged'
    Assert-True (Test-Path -LiteralPath (Join-Path $udDir 'user.cfg.new') -PathType Leaf) 'New differing cfg saved beside old one as user.cfg.new'
    Assert-Equal 'default_from_v2 = false' ([System.IO.File]::ReadAllText((Join-Path $udDir 'user.cfg.new'))) 'user.cfg.new contains the new package cfg'
    Assert-True ($udNotices.Count -ge 1 -and ($udNotices[0] -match 'user\.cfg\.new')) 'User is notified about user.cfg.new'

    # 3) Rollback restores v1 DLL while preserving maps\test.nomapz and edited user.cfg
    Write-Utf8NoBom -Path (Join-Path $udDir 'user.cfg') -Content 'edited_even_later = 42'
    Restore-ModBackup -ModId 'UserDataMod' -BackupPath $udBackup -TargetFolder $udDir
    Assert-Equal 'dll-v1' ([System.IO.File]::ReadAllText((Join-Path $udDir 'Mod.dll'))) 'Rollback restored Mod.dll v1'
    Assert-True (Test-Path -LiteralPath (Join-Path $udMapsDir 'test.nomapz') -PathType Leaf) 'maps\test.nomapz survived rollback'
    Assert-Equal 'edited_even_later = 42' ([System.IO.File]::ReadAllText((Join-Path $udDir 'user.cfg'))) 'Edited user.cfg survived rollback'

    # 4) Failed install after clearing automatically restores previous version
    $udFailBackup = Backup-ModFolder -ModId 'UserDataMod' -FolderPath $udDir -MaxBackups 3
    $badZipPath = Join-Path $tempRoot 'corrupt_v3.zip'
    # Create a zip with an entry that is valid header-wise, or test Install-ModAsset with BackupPath when extraction fails
    # We'll create a zip whose entry name collides with an existing read-only directory to force ExtractToFile failure after Clear-ModPayload
    $udBadStage = Join-Path $tempRoot 'ud_bad_stage'
    New-Item -ItemType Directory -Path $udBadStage -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $udBadStage 'maps') -Content 'cannot-extract-file-over-maps-dir'
    $udFailZip = Join-Path $tempRoot 'UserDataMod_3.0.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($udBadStage, $udFailZip)

    $installThrew = $false
    try {
        Install-ModAsset -AssetPath $udFailZip -AssetFileName 'UserDataMod_3.0.0.zip' -TargetFolder $udDir -ModId 'UserDataMod' -BackupPath $udFailBackup | Out-Null
    } catch {
        $installThrew = $true
    }
    Assert-True $installThrew 'Corrupt/failing install throws an error'
    Assert-Equal 'dll-v1' ([System.IO.File]::ReadAllText((Join-Path $udDir 'Mod.dll'))) 'Failed install after clearing automatically restored previous Mod.dll v1'
    Assert-True (Test-Path -LiteralPath (Join-Path $udMapsDir 'test.nomapz') -PathType Leaf) 'maps\test.nomapz survived failed install'
    Assert-Equal 'edited_even_later = 42' ([System.IO.File]::ReadAllText((Join-Path $udDir 'user.cfg'))) 'Edited user.cfg survived failed install'

    Write-Host '24. Opt-in Mod Pack ZIP export/import (schemaVersion 2, SHA-256, traversal & exclusion guards)' -ForegroundColor Cyan
    $zSrcGame = Join-Path $tempRoot 'ZipPackSrcGame'
    $zLocalDir = Join-Path $zSrcGame 'BepInEx\plugins\MyLocalTool'
    $zLocalObj = Join-Path $zLocalDir 'obj'
    $zLocalLogs = Join-Path $zLocalDir 'logs'
    $zLocalMaps = Join-Path $zLocalDir 'maps'
    $zBpDir = Join-Path $zSrcGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    $zAddonsDir = Join-Path $zBpDir 'addons'
    New-Item -ItemType Directory -Path $zLocalDir, $zLocalObj, $zLocalLogs, $zLocalMaps, $zAddonsDir -Force | Out-Null

    Write-Utf8NoBom -Path (Join-Path $zLocalDir 'MyLocalTool.dll') -Content 'local-tool-binary-payload'
    Write-Utf8NoBom -Path (Join-Path $zLocalDir 'MyLocalTool.dll.bak') -Content 'should-be-excluded-bak'
    Write-Utf8NoBom -Path (Join-Path $zLocalObj 'temp.obj') -Content 'should-be-excluded-obj'
    Write-Utf8NoBom -Path (Join-Path $zLocalLogs 'debug.log') -Content 'should-be-excluded-log'
    Write-Utf8NoBom -Path (Join-Path $zLocalDir 'secrets.json') -Content '{"githubToken":"ghp_SECRET"}'
    Write-Utf8NoBom -Path (Join-Path $zLocalMaps 'BigMap.nomapz') -Content 'map-binary-content-123'
    Write-Utf8NoBom -Path (Join-Path $zSrcGame 'BepInEx\plugins\LooseHelper.dll') -Content 'loose-dll-bytes'
    Write-Utf8NoBom -Path (Join-Path $zAddonsDir 'LooseJet.nobp') -Content 'loose-nobp-bytes'

    # Also ensure secrets.json exists in $script:SecretsPath
    Write-Utf8NoBom -Path $script:SecretsPath -Content '{"githubToken":"ghp_TOPSECRET"}'

    $zSrcCfg = Get-DefaultConfig
    $bundleOpts = Get-BundleableModOptions -GameDir $zSrcGame -Config $zSrcCfg
    Assert-True ($bundleOpts.Count -ge 3) 'Get-BundleableModOptions lists local folder + loose .dll + loose .nobp with sizes'

    $outZip = Join-Path $tempRoot 'shared_modpack.zip'
    $zExpMeta = Export-ModPackZip -GameDir $zSrcGame -Config $zSrcCfg -DestinationZip $outZip -IncludeModIds @('MyLocalTool', 'LooseHelper.dll', 'LooseJet.nobp')
    Assert-Equal 2 $zExpMeta.schemaVersion 'Export-ModPackZip writes schemaVersion=2'
    Assert-True (Test-Path -LiteralPath $outZip -PathType Leaf) 'Export-ModPackZip created .zip file'

    # Inspect zip entries: must include modpack.json and local-mods/, must exclude .bak, obj/, logs/, secrets.json, .nomapz
    $zInspect = [System.IO.Compression.ZipFile]::OpenRead($outZip)
    try {
        $zEntryNames = @($zInspect.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
    } finally {
        $zInspect.Dispose()
    }
    Assert-True ($zEntryNames -contains 'modpack.json') 'Zip contains modpack.json'
    Assert-True (@($zEntryNames | Where-Object { $_ -like 'local-mods/MyLocalTool/MyLocalTool.dll' }).Count -eq 1) 'Zip bundles local folder DLL'
    Assert-True (@($zEntryNames | Where-Object { $_ -like 'local-mods/LooseHelper.dll/LooseHelper.dll' }).Count -eq 1) 'Zip bundles loose .dll'
    Assert-True (@($zEntryNames | Where-Object { $_ -like 'local-mods/LooseJet.nobp/LooseJet.nobp' }).Count -eq 1) 'Zip bundles loose .nobp'
    Assert-True (@($zEntryNames | Where-Object { $_ -match 'secrets\.json' }).Count -eq 0) 'secrets.json is NEVER in the zip'
    Assert-True (@($zEntryNames | Where-Object { $_ -match '\.bak' }).Count -eq 0) '*.bak* files are excluded from the zip'
    Assert-True (@($zEntryNames | Where-Object { $_ -match '(^|/)obj/' }).Count -eq 0) 'obj\ folders are excluded from the zip'
    Assert-True (@($zEntryNames | Where-Object { $_ -match '\.log$|(^|/)logs/' }).Count -eq 0) 'logs are excluded from the zip'
    Assert-True (@($zEntryNames | Where-Object { $_ -match '\.nomapz$' }).Count -eq 0) '.nomapz files are excluded from the zip by default'
    Assert-Equal 1 @($zExpMeta.mapFiles).Count 'Excluded .nomapz is listed in mapFiles'
    Assert-Equal 'BigMap.nomapz' $zExpMeta.mapFiles[0].name 'mapFiles records map name'
    Assert-True ([string]$zExpMeta.mapFiles[0].sha256 -match '^[0-9a-fA-F]{64}$') 'mapFiles records map SHA-256 hash'

    # Import round-trip into a fresh game folder
    $zDstGame = Join-Path $tempRoot 'ZipPackDstGame'
    New-Item -ItemType Directory -Path (Join-Path $zDstGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons') -Force | Out-Null
    # Pre-existing local mod to verify backup-before-replace
    $zDstExisting = Join-Path $zDstGame 'BepInEx\plugins\MyLocalTool'
    New-Item -ItemType Directory -Path $zDstExisting -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $zDstExisting 'MyLocalTool.dll') -Content 'old-local-tool'

    $zRead = Read-ModPackZip -ZipPath $outZip
    Assert-Equal 2 $zRead.Pack.schemaVersion 'Read-ModPackZip reads schemaVersion 2'
    $zPlan = Get-ModPackPlan -Pack $zRead.Pack -GameDir $zDstGame -Config (Get-DefaultConfig) -DisableOthers $false
    Assert-Equal 3 @($zPlan.bundledMods).Count 'Plan lists 3 bundled mods for explicit approval'

    # Apply WITHOUT approving bundled mods -> nothing replaced or added
    $zApplyNone = Invoke-ModPackApply -Pack $zRead.Pack -GameDir $zDstGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -PackZipPath $outZip
    Assert-Equal 'old-local-tool' ([System.IO.File]::ReadAllText((Join-Path $zDstExisting 'MyLocalTool.dll'))) 'Unapproved bundled mod does NOT overwrite existing file'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $zDstGame 'BepInEx\plugins\LooseHelper.dll'))) 'Unapproved loose .dll is NOT installed'

    # Apply WITH explicit approval -> identical files installed + existing backed up
    $zApplyOk = Invoke-ModPackApply -Pack $zRead.Pack -GameDir $zDstGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -PackZipPath $outZip -ApprovedBundledIds @('MyLocalTool', 'LooseHelper.dll', 'LooseJet.nobp')
    Assert-Equal 0 $zApplyOk.errors.Count 'Approved bundled mod import completes with 0 errors'
    Assert-Equal 'local-tool-binary-payload' ([System.IO.File]::ReadAllText((Join-Path $zDstExisting 'MyLocalTool.dll'))) 'Round-trip local folder DLL is byte-identical'
    Assert-Equal 'loose-dll-bytes' ([System.IO.File]::ReadAllText((Join-Path $zDstGame 'BepInEx\plugins\LooseHelper.dll'))) 'Round-trip loose .dll is byte-identical'
    Assert-Equal 'loose-nobp-bytes' ([System.IO.File]::ReadAllText((Join-Path $zDstGame 'BepInEx\plugins\com.nikkorap.blueprinter\addons\LooseJet.nobp'))) 'Round-trip loose .nobp lands in addons\'
    $zLocalBackups = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'MyLocalTool') -Directory -ErrorAction SilentlyContinue)
    Assert-True ($zLocalBackups.Count -ge 1) 'Replaced local mod was backed up before installing bundled version'

    # Tampered hash rejection
    $tamperedZip = Join-Path $tempRoot 'tampered_hash.zip'
    Copy-Item -LiteralPath $outZip -Destination $tamperedZip -Force
    $tZip = [System.IO.Compression.ZipFile]::Open($tamperedZip, [System.IO.Compression.ZipArchiveMode]::Update)
    try {
        $eTarget = $tZip.GetEntry('local-mods/LooseHelper.dll/LooseHelper.dll')
        if ($null -ne $eTarget) { $eTarget.Delete() }
        $eNew = $tZip.CreateEntry('local-mods/LooseHelper.dll/LooseHelper.dll')
        $sw = New-Object System.IO.StreamWriter($eNew.Open())
        $sw.Write('TAMPERED-BYTES')
        $sw.Dispose()
    } finally {
        $tZip.Dispose()
    }
    $tamperRejected = $false
    try {
        Read-ModPackZip -ZipPath $tamperedZip | Out-Null
    } catch {
        $tamperRejected = ($_.Exception.Message -match 'hash|SHA-256|mismatch|corrupt')
    }
    Assert-True $tamperRejected 'Zip with changed file hash is rejected'

    # Path traversal (../) rejection
    $travZip = Join-Path $tempRoot 'traversal.zip'
    $travStage = Join-Path $tempRoot 'trav_stage'
    New-Item -ItemType Directory -Path $travStage -Force | Out-Null
    $travPackJson = '{"schemaVersion":2,"mods":[],"unmanagedMods":[],"bundledMods":[{"id":"EvilMod","displayName":"EvilMod","type":"plugin","kind":"folder","files":[{"path":"../evil.dll","size":4,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}]}]}'
    Write-Utf8NoBom -Path (Join-Path $travStage 'modpack.json') -Content $travPackJson
    [System.IO.Compression.ZipFile]::CreateFromDirectory($travStage, $travZip)
    $travRejected = $false
    try {
        Read-ModPackZip -ZipPath $travZip | Out-Null
    } catch {
        $travRejected = ($_.Exception.Message -match 'path|outside|traversal|invalid')
    }
    Assert-True $travRejected 'Zip with ../ path traversal is rejected'

    Write-Host '25. Mod Pack logging, ToolVersion bump & .nommpack guard' -ForegroundColor Cyan
    Assert-True ((Compare-ModVersion -VersionA $script:ToolVersion -VersionB '1.0.0') -gt 0) 'ToolVersion raised above 1.0.0'
    Assert-Equal $script:ToolVersion $exportedPack.toolVersion 'JSON pack writes current ToolVersion'
    Assert-Equal $script:ToolVersion $zExpMeta.toolVersion 'ZIP pack writes current ToolVersion'

    $nommPackErr = ''
    try {
        Assert-SupportedModPackFileName -FileName 'friends_mods.nommpack'
    } catch {
        $nommPackErr = $_.Exception.Message
    }
    Assert-True ($nommPackErr -match 'NOMM pack' -and $nommPackErr -match 'not supported') 'Choosing .nommpack reports NOMM pack not supported message'

    # Mod pack export and import logging in local\logs (never logging secrets)
    Write-ModPackLog -Action 'export' -PackName 'test-pack.json' -Entries @(
        [ordered]@{ id = 'TestMod'; oldVersion = '1.0.0'; newVersion = '1.0.0'; result = 'exported' }
    )
    Write-ModPackLog -Action 'import' -PackName 'test-pack.json' -Entries @(
        [ordered]@{ id = 'TestMod'; oldVersion = '1.0.0'; newVersion = '1.1.0'; result = 'versionChanged' }
    )
    $mpLogPath = Join-Path $script:LogsDir 'modpack.log'
    Assert-True (Test-Path -LiteralPath $mpLogPath -PathType Leaf) 'Mod pack log written in local\logs\modpack.log'
    $mpLogText = [System.IO.File]::ReadAllText($mpLogPath)
    Assert-True ($mpLogText -match 'test-pack\.json' -and $mpLogText -match 'TestMod' -and $mpLogText -match '1\.0\.0' -and $mpLogText -match '1\.1\.0' -and $mpLogText -match 'versionChanged') 'Mod pack log records pack name, old version, new version, and result'
    Assert-True ($mpLogText -notmatch 'ghp_TOPSECRET') 'Mod pack log never contains secrets'

    Write-Host '26. Gap 1: Uninstall preserves maps\ and *.nomapz outside backups (and aborts on failed move)' -ForegroundColor Cyan
    $uMapGame = Join-Path $tempRoot 'UninstallMapsGame'
    $uMapModDir = Join-Path $uMapGame 'BepInEx\plugins\MapMod'
    New-Item -ItemType Directory -Path (Join-Path $uMapModDir 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $uMapModDir 'MapMod.dll') -Content 'map-mod-dll'
    Write-Utf8NoBom -Path (Join-Path $uMapModDir 'meta.json') -Content '{"id":"MapMod","artifact":{"version":"1.0.0"}}'
    $mapABytes = [byte[]](1, 2, 3, 4, 5, 6, 7, 8)
    $mapBBytes = [byte[]](9, 10, 11, 12, 13, 14)
    [System.IO.File]::WriteAllBytes((Join-Path $uMapModDir 'maps\a.nomapz'), $mapABytes)
    [System.IO.File]::WriteAllBytes((Join-Path $uMapModDir 'b.nomapz'), $mapBBytes)

    $uMapModObj = [pscustomobject]@{ Id = 'MapMod'; FolderPath = $uMapModDir; Source = 'NOMM'; RepoKey = $null }
    $uMapRes = Remove-InstalledMod -Mod $uMapModObj -GameDir $uMapGame -Config (Get-DefaultConfig) -SkipProcessCheck
    Assert-True (-not (Test-Path -LiteralPath $uMapModDir)) 'Uninstalled MapMod folder removed'
    $keptPath = [string](Get-ObjectProperty -Object $uMapRes -Name 'KeptMapsPath' -Default '')
    Assert-True (-not [string]::IsNullOrWhiteSpace($keptPath) -and (Test-Path -LiteralPath $keptPath -PathType Container)) 'Uninstall returns KeptMapsPath outside local\backups'
    Assert-True ($keptPath -notlike "$($script:BackupsDir)*") 'KeptMapsPath is outside local\backups so backup pruning never deletes maps'
    Assert-True (Test-Path -LiteralPath (Join-Path $keptPath 'maps\a.nomapz') -PathType Leaf) 'maps\a.nomapz preserved in kept-maps folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $keptPath 'b.nomapz') -PathType Leaf) 'root b.nomapz preserved in kept-maps folder'
    Assert-Equal ([System.BitConverter]::ToString($mapABytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $keptPath 'maps\a.nomapz')))) 'maps\a.nomapz is byte-identical'
    Assert-Equal ([System.BitConverter]::ToString($mapBBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $keptPath 'b.nomapz')))) 'root b.nomapz is byte-identical'

    # Failed move -> mod must remain completely unchanged
    $uFailDir = Join-Path $uMapGame 'BepInEx\plugins\LockedMapMod'
    New-Item -ItemType Directory -Path (Join-Path $uFailDir 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $uFailDir 'LockedMapMod.dll') -Content 'locked-mod-dll'
    $lockedMapPath = Join-Path $uFailDir 'maps\locked.nomapz'
    Write-Utf8NoBom -Path $lockedMapPath -Content 'locked-map-bytes'
    $lockHandle = [System.IO.File]::Open($lockedMapPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $uFailThrew = $false
    try {
        $uFailObj = [pscustomobject]@{ Id = 'LockedMapMod'; FolderPath = $uFailDir; Source = 'NOMM'; RepoKey = $null }
        Remove-InstalledMod -Mod $uFailObj -GameDir $uMapGame -Config (Get-DefaultConfig) -SkipProcessCheck | Out-Null
    } catch {
        $uFailThrew = $true
    } finally {
        $lockHandle.Dispose()
    }
    Assert-True $uFailThrew 'Uninstall aborts with error when moving maps fails'
    Assert-True (Test-Path -LiteralPath (Join-Path $uFailDir 'LockedMapMod.dll') -PathType Leaf) 'On failed map move, mod DLL is still intact'
    Assert-Equal 'locked-map-bytes' ([System.IO.File]::ReadAllText($lockedMapPath)) 'On failed map move, map file is still intact'

    Write-Host '27. Gap 2: Export mislabelled mod (HasVersionMismatch) uses DLL version and checks link' -ForegroundColor Cyan
    $g2Game = Join-Path $tempRoot 'Gap2ExportGame'
    $g2ModA = Join-Path $g2Game 'BepInEx\plugins\MislabelledMatchingLink'
    $g2ModB = Join-Path $g2Game 'BepInEx\plugins\MislabelledWrongLink'
    New-Item -ItemType Directory -Path $g2ModA, $g2ModB -Force | Out-Null

    # Case A: meta 1.5.1, link 1.4.2, DLL 1.4.2 -> exports version 1.4.2 with 1.4.2 link and hasVersionMismatch=true
    New-SyntheticPluginDll -OutputPath (Join-Path $g2ModA 'ModA.dll') -Guid 'MislabelledMatchingLink' -PluginName 'ModA' -Version '1.4.2'
    Write-Utf8NoBom -Path (Join-Path $g2ModA 'meta.json') -Content '{"id":"MislabelledMatchingLink","artifact":{"fileName":"ModA_1.4.2.dll","version":"1.5.1","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/ModA/releases/download/v1.4.2/ModA_1.4.2.dll","hash":"sha256:a","extends":null,"dependencies":[],"incompatibilities":[]}}'

    # Case B: meta 1.5.1, fileName 1.4.2, link tag 1.5.1, DLL 1.4.2 -> exports version 1.4.2, blank link, sourceStatus=unverified
    New-SyntheticPluginDll -OutputPath (Join-Path $g2ModB 'ModB.dll') -Guid 'MislabelledWrongLink' -PluginName 'ModB' -Version '1.4.2'
    Write-Utf8NoBom -Path (Join-Path $g2ModB 'meta.json') -Content '{"id":"MislabelledWrongLink","artifact":{"fileName":"ModB_1.4.2.dll","version":"1.5.1","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/ModB/releases/download/v1.5.1/ModB_1.4.2.dll","hash":"sha256:b","extends":null,"dependencies":[],"incompatibilities":[]}}'

    $g2Pack = Export-ModPack -GameDir $g2Game -Config (Get-DefaultConfig)
    $g2A = @($g2Pack.mods | Where-Object { $_.id -eq 'MislabelledMatchingLink' })[0]
    $g2B = @($g2Pack.mods | Where-Object { $_.id -eq 'MislabelledWrongLink' })[0]

    Assert-Equal '1.4.2' $g2A.version 'Mislabelled mod with 1.4.2 link exports DLL version 1.4.2'
    Assert-Equal 'https://github.com/orig/ModA/releases/download/v1.4.2/ModA_1.4.2.dll' $g2A.downloadUrl 'Mislabelled mod keeps 1.4.2 link when link matches DLL'
    Assert-True ([bool](Get-ObjectProperty -Object $g2A -Name 'hasVersionMismatch' -Default $false)) 'Mislabelled mod exports hasVersionMismatch=true for export warning'

    Assert-Equal '1.4.2' $g2B.version 'Mislabelled mod with 1.5.1 link exports DLL version 1.4.2'
    Assert-Equal '' $g2B.downloadUrl 'Mislabelled mod with 1.5.1 link blanks downloadUrl'
    Assert-Equal '' $g2B.fileName 'Mislabelled mod with 1.5.1 link blanks fileName'
    Assert-Equal 'unverified' $g2B.sourceStatus 'Mislabelled mod with 1.5.1 link sets sourceStatus=unverified'

    Write-Host '28. Gap 3: Custom build never falls back to catalog or GitHub latest when link fails' -ForegroundColor Cyan
    $g3Game = Join-Path $tempRoot 'Gap3CustomFallbackGame'
    New-Item -ItemType Directory -Path (Join-Path $g3Game 'BepInEx\plugins') -Force | Out-Null
    $g3GoodDll = Join-Path $tempRoot 'g3_good.dll'
    $g3CatDll = Join-Path $tempRoot 'g3_cat_142.dll'
    New-SyntheticPluginDll -OutputPath $g3GoodDll -Guid 'OtherGoodMod' -PluginName 'OtherGoodMod' -Version '1.0.0'
    New-SyntheticPluginDll -OutputPath $g3CatDll -Guid 'CustomFailMod' -PluginName 'CustomFailMod' -Version '1.4.2'

    $g3Pack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'CustomFailMod'; displayName = 'CustomFailMod'; source = 'NOMM'; type = 'plugin'
                version = '1.5.1'; isCustomBuild = $true; sourceStatus = 'verified'
                fileName = 'CustomFailMod_1.5.1.dll'
                downloadUrl = 'https://github.com/fork/CustomFailMod/releases/download/v1.5.1/CustomFailMod_1.5.1.dll'
                repo = 'fork/CustomFailMod'
            },
            [pscustomobject]@{
                id = 'OtherGoodMod'; displayName = 'OtherGoodMod'; source = 'NOMM'; type = 'plugin'
                version = '1.0.0'; isCustomBuild = $false; sourceStatus = 'verified'
                fileName = 'OtherGoodMod_1.0.0.dll'
                downloadUrl = 'https://github.com/orig/OtherGoodMod/releases/download/v1.0.0/OtherGoodMod_1.0.0.dll'
                repo = 'orig/OtherGoodMod'
            }
        )
        unmanagedMods = @()
    }

    $origDownloadFn = (Get-Item Function:\Invoke-DownloadFile).ScriptBlock
    $origNomnomFn = (Get-Item Function:\Get-NomnomIndex).ScriptBlock
    try {
        $script:g3GoodDllRef = $g3GoodDll
        $script:g3CatDllRef = $g3CatDll
        function Invoke-DownloadFile {
            param([string]$Url, [string]$DestinationPath)
            if ($Url -like '*CustomFailMod_1.5.1*') { throw 'HTTP 404 Not Found' }
            if ($Url -like '*CustomFailMod_1.4.2*') { Copy-Item -LiteralPath $script:g3CatDllRef -Destination $DestinationPath -Force; return }
            if ($Url -like '*OtherGoodMod_1.0.0*') { Copy-Item -LiteralPath $script:g3GoodDllRef -Destination $DestinationPath -Force; return }
            throw "Unexpected URL: $Url"
        }
        function Get-NomnomIndex {
            param($Config, $State, [switch]$Quiet)
            return (Build-NomnomIndex -ManifestArray @(
                [pscustomobject]@{
                    id = 'CustomFailMod'; displayName = 'CustomFailMod'; githubOwner = 'orig'; githubRepoName = 'CustomFailMod'
                    artifacts = @(
                        [pscustomobject]@{ fileName = 'CustomFailMod_1.4.2.dll'; version = '1.4.2'; category = 'release'; type = 'plugin'; gameVersion = '0.35.0'; downloadUrl = 'https://github.com/orig/CustomFailMod/releases/download/v1.4.2/CustomFailMod_1.4.2.dll' }
                    )
                }
            ))
        }

        $g3State = [pscustomobject]@{ etags = [pscustomobject]@{} }
        $g3Res = Invoke-ModPackApply -Pack $g3Pack -GameDir $g3Game -Config (Get-DefaultConfig) -State $g3State -DisableOthers $false -SkipProcessCheck
        Assert-Equal 1 $g3Res.errors.Count 'Failed custom build link produces 1 error (no catalog fallback)'
        Assert-True ($g3Res.errors[0].error -match 'friend') 'Error tells user to get this from your friend'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $g3Game 'BepInEx\plugins\CustomFailMod'))) 'Catalog 1.4.2 was NOT installed for failed custom build'
        Assert-Equal 1 $g3Res.installed.Count 'Other mod still installs cleanly'
        Assert-Equal 'OtherGoodMod' $g3Res.installed[0].id 'OtherGoodMod installed despite custom build failure'
    } finally {
        Set-Item Function:\Invoke-DownloadFile -Value $origDownloadFn
        Set-Item Function:\Get-NomnomIndex -Value $origNomnomFn
    }

    Write-Host '29. Gap 4: Import protects existing folder without meta.json (requires confirmCustomBuild + backup)' -ForegroundColor Cyan
    $g4Game = Join-Path $tempRoot 'Gap4ExistingFolderGame'
    $g4Folder = Join-Path $g4Game 'BepInEx\plugins\HandInstalledMod'
    New-Item -ItemType Directory -Path $g4Folder -Force | Out-Null
    $g4OrigDll = Join-Path $g4Folder 'HandInstalledMod.dll'
    $g4OrigExtra = Join-Path $g4Folder 'notes.txt'
    New-SyntheticPluginDll -OutputPath $g4OrigDll -Guid 'HandInstalledMod' -PluginName 'HandInstalledMod' -Version '0.9.0'
    Write-Utf8NoBom -Path $g4OrigExtra -Content 'hand-installed-keep-me'
    $g4OrigDllBytes = [System.IO.File]::ReadAllBytes($g4OrigDll)
    $g4OrigExtraBytes = [System.IO.File]::ReadAllBytes($g4OrigExtra)

    $g4NewDll = Join-Path $tempRoot 'g4_new_100.dll'
    New-SyntheticPluginDll -OutputPath $g4NewDll -Guid 'HandInstalledMod' -PluginName 'HandInstalledMod' -Version '1.0.0'

    $g4Pack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'HandInstalledMod'; displayName = 'HandInstalledMod'; source = 'NOMM'; type = 'plugin'
                version = '1.0.0'; fileName = 'HandInstalledMod.dll'
                downloadUrl = 'https://github.com/orig/HandInstalledMod/releases/download/v1.0.0/HandInstalledMod.dll'
            }
        )
        unmanagedMods = @()
    }
    $g4Resolver = {
        param($packMod)
        return [pscustomobject]@{ Path = $g4NewDll; FileName = 'HandInstalledMod.dll'; Version = '1.0.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false }
    }

    $g4Plan = Get-ModPackPlan -Pack $g4Pack -GameDir $g4Game -Config (Get-DefaultConfig) -DisableOthers $false
    Assert-Equal 0 $g4Plan.install.Count 'Existing folder without meta.json is NOT listed as plain install'
    Assert-Equal 1 $g4Plan.customBuilds.Count 'Existing folder without meta.json is listed in customBuilds'
    Assert-Equal 'keep' $g4Plan.customBuilds[0].defaultAction 'Existing folder without meta.json defaults to keep'

    # Apply without confirmation -> every file byte-identical
    $g4ApplyNoConfirm = Invoke-ModPackApply -Pack $g4Pack -GameDir $g4Game -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $g4Resolver
    Assert-Equal 0 $g4ApplyNoConfirm.installed.Count 'Without confirmation, existing folder without meta.json is NOT overwritten'
    Assert-Equal ([System.BitConverter]::ToString($g4OrigDllBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($g4OrigDll))) 'Without confirmation, DLL is byte-identical'
    Assert-Equal ([System.BitConverter]::ToString($g4OrigExtraBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($g4OrigExtra))) 'Without confirmation, extra file is byte-identical'

    # Apply WITH confirmation -> backup exists first, then replaced
    $g4ApplyConfirm = Invoke-ModPackApply -Pack $g4Pack -GameDir $g4Game -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $g4Resolver -ConfirmCustomBuildIds @('HandInstalledMod')
    Assert-Equal 0 $g4ApplyConfirm.errors.Count 'With confirmation, existing folder replaced with 0 errors'
    $g4Backups = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'HandInstalledMod') -Directory -ErrorAction SilentlyContinue)
    Assert-True ($g4Backups.Count -ge 1) 'With confirmation, backup was created before replacing'
    Assert-True (Test-Path -LiteralPath (Join-Path $g4Backups[0].FullName 'notes.txt') -PathType Leaf) 'Backup contains original folder files'
    $g4AfterMeta = Get-PluginDllMetadata -FolderPath $g4Folder -ModId 'HandInstalledMod' -GameDir $g4Game
    Assert-Equal '1.0.0' $g4AfterMeta.PluginVersion 'Confirmed folder replaced with pack version 1.0.0'

    Write-Host '30. Gap 5: Locked file during clear restores all other files (pack import & normal update)' -ForegroundColor Cyan
    # Helper zip for v2
    $g5V2Stage = Join-Path $tempRoot 'g5_v2_stage'
    New-Item -ItemType Directory -Path $g5V2Stage -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $g5V2Stage 'LockMod.dll') -Guid 'LockMod' -PluginName 'LockMod' -Version '2.0.0'
    Write-Utf8NoBom -Path (Join-Path $g5V2Stage 'a_first.txt') -Content 'v2-a'
    Write-Utf8NoBom -Path (Join-Path $g5V2Stage 'z_locked.txt') -Content 'v2-z'
    $g5V2Zip = Join-Path $tempRoot 'LockMod_2.0.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($g5V2Stage, $g5V2Zip)

    # Case A: Normal update (Backup-ModFolder + Install-ModAsset -BackupPath) with z_locked.txt held open
    $g5NormDir = Join-Path $tempRoot 'Gap5NormalUpdateMod'
    New-Item -ItemType Directory -Path $g5NormDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $g5NormDir 'a_first.txt') -Content 'v1-a-keep'
    Write-Utf8NoBom -Path (Join-Path $g5NormDir 'b_second.bin') -Content 'v1-b-keep'
    Write-Utf8NoBom -Path (Join-Path $g5NormDir 'z_locked.txt') -Content 'v1-z-locked'
    $g5NormBak = Backup-ModFolder -ModId 'Gap5Normal' -FolderPath $g5NormDir -MaxBackups 3
    $g5NormLock = [System.IO.File]::Open((Join-Path $g5NormDir 'z_locked.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $g5NormErr = ''
    try {
        Install-ModAsset -AssetPath $g5V2Zip -AssetFileName 'LockMod_2.0.0.zip' -TargetFolder $g5NormDir -ModId 'Gap5Normal' -BackupPath $g5NormBak | Out-Null
    } catch {
        $g5NormErr = $_.Exception.Message
    } finally {
        $g5NormLock.Dispose()
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($g5NormErr)) 'Normal update fails when a file is locked during clear'
    Assert-True ($g5NormErr -match 'z_locked\.txt') 'Normal update error reports the locked file it could not restore'
    Assert-Equal 'v1-a-keep' ([System.IO.File]::ReadAllText((Join-Path $g5NormDir 'a_first.txt'))) 'Normal update restored a_first.txt byte-identical after partial clear'
    Assert-Equal 'v1-b-keep' ([System.IO.File]::ReadAllText((Join-Path $g5NormDir 'b_second.bin'))) 'Normal update restored b_second.bin byte-identical after partial clear'

    # Case B: Mod Pack import with z_locked.txt held open
    $g5PackGame = Join-Path $tempRoot 'Gap5PackGame'
    $g5PackModDir = Join-Path $g5PackGame 'BepInEx\plugins\LockMod'
    New-Item -ItemType Directory -Path $g5PackModDir -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $g5PackModDir 'LockMod.dll') -Guid 'LockMod' -PluginName 'LockMod' -Version '1.0.0'
    Write-Utf8NoBom -Path (Join-Path $g5PackModDir 'a_first.txt') -Content 'pack-v1-a'
    Write-Utf8NoBom -Path (Join-Path $g5PackModDir 'z_locked.txt') -Content 'pack-v1-z'
    Write-Utf8NoBom -Path (Join-Path $g5PackModDir 'meta.json') -Content '{"id":"LockMod","artifact":{"fileName":"LockMod_1.0.0.zip","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/LockMod/releases/download/v1.0.0/LockMod_1.0.0.zip","hash":"sha256:1","extends":null,"dependencies":[],"incompatibilities":[]}}'
    $g5OrigDllBytes = [System.IO.File]::ReadAllBytes((Join-Path $g5PackModDir 'LockMod.dll'))

    $g5Pack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'LockMod'; displayName = 'LockMod'; source = 'NOMM'; type = 'plugin'
                version = '2.0.0'; fileName = 'LockMod_2.0.0.zip'
                downloadUrl = 'https://github.com/orig/LockMod/releases/download/v2.0.0/LockMod_2.0.0.zip'
            }
        )
        unmanagedMods = @()
    }
    $g5Resolver = {
        param($packMod)
        return [pscustomobject]@{ Path = $g5V2Zip; FileName = 'LockMod_2.0.0.zip'; Version = '2.0.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false }
    }
    $g5PackLock = [System.IO.File]::Open((Join-Path $g5PackModDir 'z_locked.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $g5PackRes = Invoke-ModPackApply -Pack $g5Pack -GameDir $g5PackGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $g5Resolver
    } finally {
        $g5PackLock.Dispose()
    }
    Assert-Equal 1 $g5PackRes.errors.Count 'Pack import reports 1 error when a file is locked during clear'
    Assert-Equal 'pack-v1-a' ([System.IO.File]::ReadAllText((Join-Path $g5PackModDir 'a_first.txt'))) 'Pack import restored a_first.txt byte-identical after partial clear'
    Assert-Equal ([System.BitConverter]::ToString($g5OrigDllBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $g5PackModDir 'LockMod.dll')))) 'Pack import restored LockMod.dll byte-identical after partial clear'

    Write-Host '31. Gap 6: Bundled mod shows installed->bundled version & requires confirmCustomBuild for custom builds' -ForegroundColor Cyan
    # Source game exports bundled Zorduzd 0.4.5
    $g6SrcGame = Join-Path $tempRoot 'Gap6SrcGame'
    $g6SrcZor = Join-Path $g6SrcGame 'BepInEx\plugins\Zorduzd'
    New-Item -ItemType Directory -Path $g6SrcZor -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $g6SrcZor 'zorduzd.dll') -Guid 'Zorduzd' -PluginName 'zorduzd-friend' -Version '0.4.5' -ProductVersion '0.4.5-friend'
    Write-Utf8NoBom -Path (Join-Path $g6SrcZor 'meta.json') -Content '{"id":"Zorduzd","artifact":{"fileName":"zorduzd.dll","version":"0.4.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/Zorduzd/releases/download/v0.4.0/zorduzd.dll","hash":"sha256:z","extends":null,"dependencies":[],"incompatibilities":[]}}'
    $g6Zip = Join-Path $tempRoot 'g6_bundled.zip'
    Export-ModPackZip -GameDir $g6SrcGame -Config (Get-DefaultConfig) -DestinationZip $g6Zip -IncludeModIds @('Zorduzd') | Out-Null

    # Destination game has user's own custom build Zorduzd 0.4.3
    $g6DstGame = Join-Path $tempRoot 'Gap6DstGame'
    $g6DstZor = Join-Path $g6DstGame 'BepInEx\plugins\Zorduzd'
    New-Item -ItemType Directory -Path $g6DstZor -Force | Out-Null
    $g6DstDll = Join-Path $g6DstZor 'zorduzd.dll'
    New-SyntheticPluginDll -OutputPath $g6DstDll -Guid 'Zorduzd' -PluginName 'zorduzd-mine' -Version '0.4.3' -ProductVersion '0.4.3-mine'
    Write-Utf8NoBom -Path (Join-Path $g6DstZor 'meta.json') -Content '{"id":"Zorduzd","artifact":{"fileName":"zorduzd.dll","version":"0.4.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/orig/Zorduzd/releases/download/v0.4.0/zorduzd.dll","hash":"sha256:z","extends":null,"dependencies":[],"incompatibilities":[]}}'
    $g6MineBytes = [System.IO.File]::ReadAllBytes($g6DstDll)

    $g6Read = Read-ModPackZip -ZipPath $g6Zip
    $g6Plan = Get-ModPackPlan -Pack $g6Read.Pack -GameDir $g6DstGame -Config (Get-DefaultConfig) -DisableOthers $false
    Assert-Equal 1 @($g6Plan.bundledMods).Count 'Plan lists bundled Zorduzd'
    Assert-True ([bool](Get-ObjectProperty -Object $g6Plan.bundledMods[0] -Name 'isInstalled' -Default $false)) 'Bundled plan marks isInstalled=true'
    Assert-Equal '0.4.3' ([string](Get-ObjectProperty -Object $g6Plan.bundledMods[0] -Name 'installedVersion' -Default '')) 'Bundled plan records installedVersion 0.4.3'
    Assert-Equal '0.4.5' ([string]$g6Plan.bundledMods[0].version) 'Bundled plan records bundled version 0.4.5'
    Assert-True ([bool](Get-ObjectProperty -Object $g6Plan.bundledMods[0] -Name 'replacesCustomBuild' -Default $false)) 'Bundled plan flags replacesCustomBuild=true'

    # approvedBundledIds alone MUST NOT replace installed custom build
    $g6ApplyOnlyBundled = Invoke-ModPackApply -Pack $g6Read.Pack -GameDir $g6DstGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -PackZipPath $g6Zip -ApprovedBundledIds @('Zorduzd')
    Assert-Equal ([System.BitConverter]::ToString($g6MineBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($g6DstDll))) 'approvedBundledIds alone leaves installed custom build byte-identical'

    # approvedBundledIds + ConfirmCustomBuildIds replaces it after creating a backup
    $g6ApplyBoth = Invoke-ModPackApply -Pack $g6Read.Pack -GameDir $g6DstGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -PackZipPath $g6Zip -ApprovedBundledIds @('Zorduzd') -ConfirmCustomBuildIds @('Zorduzd')
    Assert-Equal 0 $g6ApplyBoth.errors.Count 'Bundled custom build replacement with confirmation completes with 0 errors'
    $g6AfterMeta = Get-PluginDllMetadata -FolderPath $g6DstZor -ModId 'Zorduzd' -GameDir $g6DstGame
    Assert-Equal '0.4.5' $g6AfterMeta.PluginVersion 'Confirmed bundled replacement installed 0.4.5'
    $g6Backups = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'Zorduzd') -Directory -ErrorAction SilentlyContinue)
    Assert-True ($g6Backups.Count -ge 1) 'Backup created before bundled custom build replacement'

    Write-Host '32. Bug 1: Mod Pack GitHub fallback uses -Assets, $rel.Version, and handles $rel.Error' -ForegroundColor Cyan
    $b1Game = Join-Path $tempRoot 'Bug1GhFallbackGame'
    New-Item -ItemType Directory -Path (Join-Path $b1Game 'BepInEx\plugins') -Force | Out-Null
    $b1DllA = Join-Path $tempRoot 'b1_A_120.dll'
    New-SyntheticPluginDll -OutputPath $b1DllA -Guid 'GhModA' -PluginName 'GhModA' -Version '1.2.0'

    $b1Pack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'GhModA'; displayName = 'GhModA'; source = 'GitHub'; type = 'plugin'
                version = '1.0.0'; fileName = 'A.dll'
                downloadUrl = 'https://github.com/owner/moda/releases/download/v1.0.0/A.dll'
                repo = 'owner/moda'
            },
            [pscustomobject]@{
                id = 'GhModErr'; displayName = 'GhModErr'; source = 'GitHub'; type = 'plugin'
                version = '1.0.0'; fileName = 'Err.dll'
                downloadUrl = 'https://github.com/owner/moderr/releases/download/v1.0.0/Err.dll'
                repo = 'owner/moderr'
            }
        )
        unmanagedMods = @()
    }

    $origDlB1 = (Get-Item Function:\Invoke-DownloadFile).ScriptBlock
    $origGhB1 = (Get-Item Function:\Get-LatestGitHubRelease).ScriptBlock
    try {
        $script:b1DllARef = $b1DllA
        function Invoke-DownloadFile {
            param([string]$Url, [string]$DestinationPath)
            if ($Url -like '*v1.0.0*') { throw 'HTTP 404 Not Found' }
            if ($Url -like '*v1.2.0/A.dll*') { Copy-Item -LiteralPath $script:b1DllARef -Destination $DestinationPath -Force; return }
            throw "Unexpected URL: $Url"
        }
        function Get-LatestGitHubRelease {
            param([string]$Owner, [string]$Repo, $State, [bool]$IncludePrereleases = $false, [scriptblock]$MockTransport = $null)
            if ($Repo -eq 'moda') {
                return [pscustomobject]@{
                    Release   = [pscustomobject]@{ tag_name = 'v1.2.0' }
                    Version   = '1.2.0'
                    TagName   = 'v1.2.0'
                    IsPre     = $false
                    Assets    = @([pscustomobject]@{ name = 'A.dll'; size = 1024; browser_download_url = 'https://github.com/owner/moda/releases/download/v1.2.0/A.dll' })
                    Error     = $null
                    FromCache = $false
                }
            }
            return [pscustomobject]@{ Error = 'GitHub API rate limit exceeded (403)' }
        }

        $b1State = [pscustomobject]@{ etags = [pscustomobject]@{} }
        $b1Cfg = Get-DefaultConfig
        $b1Res = Invoke-ModPackApply -Pack $b1Pack -GameDir $b1Game -Config $b1Cfg -State $b1State -DisableOthers $false -SkipProcessCheck
        Assert-Equal 1 $b1Res.installed.Count 'GhModA installed via GitHub fallback'
        Assert-Equal '1.2.0' $b1Res.installed[0].version 'GhModA installed fallback version 1.2.0'
        Assert-True (@($b1Res.warnings | Where-Object { $_ -match 'exact version 1\.0\.0 unavailable' -and $_ -match '1\.2\.0' }).Count -eq 1) 'Emits exact version unavailable fallback warning'
        Assert-Equal 1 $b1Res.errors.Count 'GhModErr reports 1 error while GhModA still installed'
        Assert-True ($b1Res.errors[0].error -match 'rate limit exceeded') 'GhModErr error includes $rel.Error message'
    } finally {
        Set-Item Function:\Invoke-DownloadFile -Value $origDlB1
        Set-Item Function:\Get-LatestGitHubRelease -Value $origGhB1
    }

    Write-Host '33. Bug 2: Mod Pack import saves includePrereleases & assetPattern via Set-ModOverride -Updates' -ForegroundColor Cyan
    $b2Game = Join-Path $tempRoot 'Bug2OverridesGame'
    New-Item -ItemType Directory -Path (Join-Path $b2Game 'BepInEx\plugins') -Force | Out-Null
    $b2PreDll = Join-Path $tempRoot 'b2_pre.dll'
    $b2PatDll = Join-Path $tempRoot 'b2_pat.dll'
    New-SyntheticPluginDll -OutputPath $b2PreDll -Guid 'PreMod' -PluginName 'PreMod' -Version '1.0.0-beta1'
    New-SyntheticPluginDll -OutputPath $b2PatDll -Guid 'PatMod' -PluginName 'PatMod' -Version '1.0.0'

    $b2Pack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'PreMod'; displayName = 'PreMod'; source = 'NOMM'; type = 'plugin'
                version = '1.0.0-beta1'; fileName = 'PreMod.dll'; category = 'preRelease'
                includePrereleases = $true; assetPattern = ''
                downloadUrl = 'https://github.com/orig/PreMod/releases/download/v1.0.0-beta1/PreMod.dll'
            },
            [pscustomobject]@{
                id = 'PatMod'; displayName = 'PatMod'; source = 'NOMM'; type = 'plugin'
                version = '1.0.0'; fileName = 'PatMod-nomm.dll'; category = 'release'
                includePrereleases = $false; assetPattern = '*-nomm.dll'
                downloadUrl = 'https://github.com/orig/PatMod/releases/download/v1.0.0/PatMod-nomm.dll'
            }
        )
        unmanagedMods = @()
    }
    $b2Resolver = {
        param($packMod)
        if ($packMod.id -eq 'PreMod') { return [pscustomobject]@{ Path = $b2PreDll; FileName = 'PreMod.dll'; Version = '1.0.0-beta1'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false } }
        return [pscustomobject]@{ Path = $b2PatDll; FileName = 'PatMod-nomm.dll'; Version = '1.0.0'; DownloadUrl = $packMod.downloadUrl; UsedFallback = $false }
    }
    $b2Cfg = Get-DefaultConfig
    $b2Res = Invoke-ModPackApply -Pack $b2Pack -GameDir $b2Game -Config $b2Cfg -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $b2Resolver
    Assert-Equal 0 $b2Res.errors.Count 'Pre-release and assetPattern NOMM mods import with 0 errors'
    Assert-Equal 2 $b2Res.installed.Count 'Both PreMod and PatMod are listed as installed'
    $ovPre = Get-ModOverride -Config $b2Cfg -ModId 'PreMod'
    $ovPat = Get-ModOverride -Config $b2Cfg -ModId 'PatMod'
    Assert-True ($null -ne $ovPre -and [bool](Get-ObjectProperty -Object $ovPre -Name 'includePrereleases' -Default $false)) 'PreMod includePrereleases=true saved in modOverrides'
    Assert-True ($null -ne $ovPat -and [string](Get-ObjectProperty -Object $ovPat -Name 'assetPattern' -Default '') -eq '*-nomm.dll') 'PatMod assetPattern saved in modOverrides'

    Write-Host '34. Bug 3: Running game guard (Assert-GameNotRunning) blocks updates, handoff, overwrite install & rollback' -ForegroundColor Cyan
    $b3Game = Join-Path $tempRoot 'Bug3RunningGame'
    $b3ModDir = Join-Path $b3Game 'BepInEx\plugins\RunGuardMod'
    New-Item -ItemType Directory -Path $b3ModDir -Force | Out-Null
    $b3DllPath = Join-Path $b3ModDir 'RunGuardMod.dll'
    Write-Utf8NoBom -Path $b3DllPath -Content 'original-v1-bytes'
    $b3OrigBytes = [System.IO.File]::ReadAllBytes($b3DllPath)
    $b3Bak = Backup-ModFolder -ModId 'RunGuardMod' -FolderPath $b3ModDir -MaxBackups 3
    $b3NewAsset = Join-Path $tempRoot 'b3_new.dll'
    Write-Utf8NoBom -Path $b3NewAsset -Content 'new-v2-bytes'

    $origIsRunningFn = if (Test-Path Function:\Test-IsGameRunning) { (Get-Item Function:\Test-IsGameRunning).ScriptBlock } else { $null }
    try {
        function Test-IsGameRunning { return $true }

        $assertErr = ''
        try { Assert-GameNotRunning -Action 'updating mods' } catch { $assertErr = $_.Exception.Message }
        Assert-Equal 'Close Nuclear Option before updating mods.' $assertErr 'Assert-GameNotRunning throws expected message'

        # Install-NomnomMod overwriting existing folder is blocked
        $b3Rec = [pscustomobject]@{
            Id = 'RunGuardMod'; DisplayName = 'RunGuardMod'; Type = 'plugin'; Extends = $null
            LatestStable = [pscustomobject]@{ fileName = 'RunGuardMod.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://example/RunGuardMod.dll' }
            LatestAny = $null
        }
        $b3InstErr = ''
        try {
            Install-NomnomMod -NomnomRecord $b3Rec -GameDir $b3Game -DownloadOverridePath $b3NewAsset | Out-Null
        } catch { $b3InstErr = $_.Exception.Message }
        Assert-True ($b3InstErr -match 'Close Nuclear Option') 'Install-NomnomMod blocks overwriting existing folder when game is running'
        Assert-Equal ([System.BitConverter]::ToString($b3OrigBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($b3DllPath))) 'Blocked overwrite leaves DLL byte-identical'

        # Invoke-NommHandoff is blocked
        $b3GhMod = [pscustomobject]@{ Id = 'RunGuardMod'; FolderPath = $b3ModDir; Version = '1.0.0'; FileName = 'RunGuardMod.dll'; DownloadUrl = ''; Category = 'release' }
        $b3HandoffErr = ''
        try {
            Invoke-NommHandoff -GitHubMod $b3GhMod -NomnomRecord $b3Rec -GameDir $b3Game -Config (Get-DefaultConfig) -DownloadOverridePath $b3NewAsset | Out-Null
        } catch { $b3HandoffErr = $_.Exception.Message }
        Assert-True ($b3HandoffErr -match 'Close Nuclear Option') 'Invoke-NommHandoff blocks when game is running'
        Assert-Equal ([System.BitConverter]::ToString($b3OrigBytes)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes($b3DllPath))) 'Blocked handoff leaves DLL byte-identical'

        # Invoke-ModRollback is blocked
        $b3RbErr = ''
        try {
            Invoke-ModRollback -Mod ([pscustomobject]@{ Id = 'RunGuardMod'; FolderPath = $b3ModDir; Source = 'NOMM' }) -BackupPath $b3Bak -Config (Get-DefaultConfig) -GameDir $b3Game | Out-Null
        } catch { $b3RbErr = $_.Exception.Message }
        Assert-True ($b3RbErr -match 'Close Nuclear Option') 'Invoke-ModRollback blocks when game is running'

        # Read-only export still works while game is running
        $b3Exp = Export-ModPack -GameDir $b3Game -Config (Get-DefaultConfig)
        Assert-True ($null -ne $b3Exp) 'Read-only Export-ModPack is NOT blocked while game is running'
    } finally {
        if ($null -ne $origIsRunningFn) {
            Set-Item Function:\Test-IsGameRunning -Value $origIsRunningFn
        } elseif (Test-Path Function:\Test-IsGameRunning) {
            Remove-Item Function:\Test-IsGameRunning
        }
    }

    Write-Host '35. Bug 4: Single-file local mod rollback restores file safely and validates backup contents' -ForegroundColor Cyan
    $b4Dir = Join-Path $tempRoot 'Bug4LooseRollback'
    New-Item -ItemType Directory -Path $b4Dir -Force | Out-Null
    $b4Loose = Join-Path $b4Dir 'Loose.dll'
    Write-Utf8NoBom -Path $b4Loose -Content 'loose-v1-content'
    $b4Bak = Backup-ModFolder -ModId 'Loose.dll' -FolderPath $b4Loose -MaxBackups 3
    Write-Utf8NoBom -Path $b4Loose -Content 'loose-v2-content'

    Restore-ModBackup -ModId 'Loose.dll' -BackupPath $b4Bak -TargetFolder $b4Loose
    Assert-True (Test-Path -LiteralPath $b4Loose -PathType Leaf) 'After rollback, Loose.dll is still a file (not deleted or turned into a folder)'
    Assert-Equal 'loose-v1-content' ([System.IO.File]::ReadAllText($b4Loose)) 'After rollback, Loose.dll content is restored to v1'

    # Wrongly named or missing file in backup -> throws and leaves v2 untouched
    Write-Utf8NoBom -Path $b4Loose -Content 'loose-v2-keep'
    $b4BadBak = Join-Path $tempRoot 'b4_bad_backup'
    New-Item -ItemType Directory -Path $b4BadBak -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $b4BadBak 'OtherName.dll') -Content 'wrong-file'
    $b4BadErr = ''
    try {
        Restore-ModBackup -ModId 'Loose.dll' -BackupPath $b4BadBak -TargetFolder $b4Loose
    } catch {
        $b4BadErr = $_.Exception.Message
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($b4BadErr)) 'Backup with wrongly named file throws an error'
    Assert-True (Test-Path -LiteralPath $b4Loose -PathType Leaf) 'On bad backup, Loose.dll is still a file'
    Assert-Equal 'loose-v2-keep' ([System.IO.File]::ReadAllText($b4Loose)) 'On bad backup, Loose.dll v2 is untouched'

    Write-Host '36. Bug 5: GitHub-tracked mod rollback restores config metadata (and handles old backups & pruning)' -ForegroundColor Cyan
    $b5Game = Join-Path $tempRoot 'Bug5GhRollbackGame'
    $b5ModDir = Join-Path $b5Game 'BepInEx\plugins\TrackedGhMod'
    New-Item -ItemType Directory -Path $b5ModDir -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $b5ModDir 'TrackedGhMod.dll') -Guid 'TrackedGhMod' -PluginName 'TrackedGhMod' -Version '1.0.0'

    $b5Cfg = Get-DefaultConfig
    $b5Entry = [pscustomobject]@{
        name               = 'TrackedGhMod'
        repo               = 'owner/trackedgh'
        type               = 'plugin'
        includePrereleases = $false
        assetPattern       = '*.dll'
        installedVersion   = '1.0.0'
        installedTag       = 'v1.0.0'
        installedAsset     = 'TrackedGhMod_1.0.0.dll'
        downloadUrl        = 'https://github.com/owner/trackedgh/releases/download/v1.0.0/TrackedGhMod_1.0.0.dll'
    }
    $b5Cfg.githubMods = @($b5Entry)
    Save-Config -Config $b5Cfg

    # Backup 1.0.0 with GitHub metadata sidecar
    $b5Bak1 = Backup-ModFolder -ModId 'TrackedGhMod' -FolderPath $b5ModDir -MaxBackups 2 -GitHubMetadata $b5Entry
    Assert-True (Test-Path -LiteralPath "$b5Bak1.json" -PathType Leaf) 'Sidecar <stamp>.json created beside backup folder'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $b5Bak1 'metadata.json'))) 'No sidecar placed inside backup folder'

    # Simulate update to 2.0.0
    New-SyntheticPluginDll -OutputPath (Join-Path $b5ModDir 'TrackedGhMod.dll') -Guid 'TrackedGhMod' -PluginName 'TrackedGhMod' -Version '2.0.0'
    $b5Entry.installedVersion = '2.0.0'
    $b5Entry.installedTag = 'v2.0.0'
    $b5Entry.installedAsset = 'TrackedGhMod_2.0.0.dll'
    $b5Entry.downloadUrl = 'https://github.com/owner/trackedgh/releases/download/v2.0.0/TrackedGhMod_2.0.0.dll'
    Save-Config -Config $b5Cfg

    # Roll back to 1.0.0 via shared Invoke-ModRollback
    $b5ScanBefore = Get-InstalledMods -GameDir $b5Game -Config $b5Cfg
    $b5ModBefore = @($b5ScanBefore.GitHubMods | Where-Object { $_.Id -eq 'TrackedGhMod' })[0]
    $b5RbRes = Invoke-ModRollback -Mod $b5ModBefore -BackupPath $b5Bak1 -Config $b5Cfg -GameDir $b5Game -SkipProcessCheck
    Assert-Equal '1.0.0' $b5Cfg.githubMods[0].installedVersion 'Rollback restored installedVersion=1.0.0 in config'
    Assert-Equal 'v1.0.0' $b5Cfg.githubMods[0].installedTag 'Rollback restored installedTag=v1.0.0 in config'
    Assert-Equal 'TrackedGhMod_1.0.0.dll' $b5Cfg.githubMods[0].installedAsset 'Rollback restored installedAsset in config'
    Assert-Equal 'https://github.com/owner/trackedgh/releases/download/v1.0.0/TrackedGhMod_1.0.0.dll' $b5Cfg.githubMods[0].downloadUrl 'Rollback restored downloadUrl in config'
    Assert-True (@(Get-ChildItem -LiteralPath $b5ModDir -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) 'Sidecar json never appears in the mod folder'
    Assert-Equal 2 @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'TrackedGhMod') -Directory).Count 'Sidecar json is not counted as a backup directory'

    # Scan with fake 2.0.0 release must show UPDATE again
    $b5ScanAfter = Get-InstalledMods -GameDir $b5Game -Config $b5Cfg
    $b5ModAfter = @($b5ScanAfter.GitHubMods | Where-Object { $_.Id -eq 'TrackedGhMod' })[0]
    Assert-Equal 1 (Compare-ModVersion -VersionA '2.0.0' -VersionB $b5ModAfter.Version) 'After rollback, 2.0.0 release is ahead of restored 1.0.0 (shows UPDATE)'

    # Old backup without sidecar: uses restored DLL version and clears tag/asset/url
    $b5OldBak = Join-Path $tempRoot 'b5_old_backup_no_sidecar'
    New-Item -ItemType Directory -Path $b5OldBak -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $b5OldBak 'TrackedGhMod.dll') -Guid 'TrackedGhMod' -PluginName 'TrackedGhMod' -Version '0.9.0'
    $b5Cfg.githubMods[0].installedVersion = '2.0.0'
    $b5Cfg.githubMods[0].installedTag = 'v2.0.0'
    $b5Cfg.githubMods[0].installedAsset = 'TrackedGhMod_2.0.0.dll'
    $b5Cfg.githubMods[0].downloadUrl = 'https://example/2.0.0.dll'
    Invoke-ModRollback -Mod $b5ModAfter -BackupPath $b5OldBak -Config $b5Cfg -GameDir $b5Game -SkipProcessCheck | Out-Null
    Assert-Equal '0.9.0' $b5Cfg.githubMods[0].installedVersion 'Old backup without sidecar uses restored DLL version 0.9.0'
    Assert-Equal '' $b5Cfg.githubMods[0].installedTag 'Old backup without sidecar clears installedTag'
    Assert-Equal '' $b5Cfg.githubMods[0].installedAsset 'Old backup without sidecar clears installedAsset'
    Assert-Equal '' $b5Cfg.githubMods[0].downloadUrl 'Old backup without sidecar clears downloadUrl'

    # Old backup without sidecar AND no readable DLL -> leaves entry unchanged and warns version is unknown
    $b5UnkBak = Join-Path $tempRoot 'b5_old_backup_unreadable'
    New-Item -ItemType Directory -Path $b5UnkBak -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $b5UnkBak 'readme.txt') -Content 'no-dll'
    $b5Cfg.githubMods[0].installedVersion = '2.0.0'
    $b5UnkRes = Invoke-ModRollback -Mod $b5ModAfter -BackupPath $b5UnkBak -Config $b5Cfg -GameDir $b5Game -SkipProcessCheck
    Assert-Equal '2.0.0' $b5Cfg.githubMods[0].installedVersion 'Unreadable old backup leaves installedVersion unchanged'
    Assert-True ($b5UnkRes.Warning -match 'unknown') 'Unreadable old backup warns user that version is unknown'

    # Failed restore does NOT change config
    $b5Cfg.githubMods[0].installedVersion = '3.0.0'
    $b5FailThrew = $false
    try {
        Invoke-ModRollback -Mod $b5ModAfter -BackupPath (Join-Path $tempRoot 'does_not_exist_backup') -Config $b5Cfg -GameDir $b5Game -SkipProcessCheck | Out-Null
    } catch { $b5FailThrew = $true }
    Assert-True $b5FailThrew 'Failed restore throws'
    Assert-Equal '3.0.0' $b5Cfg.githubMods[0].installedVersion 'Failed restore leaves config unchanged'

    # Backup pruning deletes pruned sidecar .json too
    Start-Sleep -Milliseconds 15
    $b5Bak2 = Backup-ModFolder -ModId 'TrackedGhMod' -FolderPath $b5ModDir -MaxBackups 2 -GitHubMetadata $b5Entry
    Start-Sleep -Milliseconds 15
    $b5Bak3 = Backup-ModFolder -ModId 'TrackedGhMod' -FolderPath $b5ModDir -MaxBackups 2 -GitHubMetadata $b5Entry
    Assert-True (-not (Test-Path -LiteralPath "$b5Bak1.json")) 'Pruned backup sidecar <stamp>.json is also deleted'
    Assert-True (Test-Path -LiteralPath "$b5Bak3.json" -PathType Leaf) 'Kept backup sidecar <stamp>.json remains'

    Write-Host '37. Gap 1: Install-NomnomMod over existing folder creates backup and restores on locked file' -ForegroundColor Cyan
    $g1InstGame = Join-Path $tempRoot 'Gap1InstallBackupGame'
    $g1ModDir = Join-Path $g1InstGame 'BepInEx\plugins\ExistingInstallMod'
    New-Item -ItemType Directory -Path $g1ModDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $g1ModDir 'a_old.txt') -Content 'old-file-a'
    Write-Utf8NoBom -Path (Join-Path $g1ModDir 'z_locked.txt') -Content 'old-file-z'
    Write-Utf8NoBom -Path (Join-Path $g1ModDir 'OldMod.dll') -Content 'old-dll-bytes'

    $g1Stage = Join-Path $tempRoot 'g1_new_stage'
    New-Item -ItemType Directory -Path $g1Stage -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $g1Stage 'NewMod.dll') -Content 'new-dll-bytes'
    $g1NewZip = Join-Path $tempRoot 'ExistingInstallMod_2.0.0.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($g1Stage, $g1NewZip)

    $g1Rec = [pscustomobject]@{
        Id = 'ExistingInstallMod'; DisplayName = 'ExistingInstallMod'; Type = 'plugin'; Extends = $null
        LatestStable = [pscustomobject]@{ fileName = 'ExistingInstallMod_2.0.0.zip'; version = '2.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://example/ExistingInstallMod_2.0.0.zip' }
        LatestAny = $null
    }

    # Case A: With one file locked (FileShare.Read allows backup, blocks delete), install fails, backup exists, and every other old file is restored byte-identical
    $g1Lock = [System.IO.File]::Open((Join-Path $g1ModDir 'z_locked.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    $g1LockErr = ''
    try {
        Install-NomnomMod -NomnomRecord $g1Rec -GameDir $g1InstGame -DownloadOverridePath $g1NewZip -SkipProcessCheck | Out-Null
    } catch {
        $g1LockErr = $_.Exception.Message
    } finally {
        $g1Lock.Dispose()
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($g1LockErr)) 'Install over existing folder fails when a file is locked'
    $g1Baks = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'ExistingInstallMod') -Directory -ErrorAction SilentlyContinue)
    Assert-True ($g1Baks.Count -ge 1) 'Backup folder created before overwriting existing folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $g1Baks[0].FullName 'a_old.txt') -PathType Leaf) 'Backup holds old files'
    Assert-Equal 'old-file-a' ([System.IO.File]::ReadAllText((Join-Path $g1ModDir 'a_old.txt'))) 'On locked-file failure, a_old.txt is restored byte-identical'
    Assert-Equal 'old-dll-bytes' ([System.IO.File]::ReadAllText((Join-Path $g1ModDir 'OldMod.dll'))) 'On locked-file failure, OldMod.dll is restored byte-identical'

    # Case B: Unlocked install over existing folder succeeds and returns BackupPath
    $g1OkRes = Install-NomnomMod -NomnomRecord $g1Rec -GameDir $g1InstGame -DownloadOverridePath $g1NewZip -SkipProcessCheck
    Assert-True (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty -Object $g1OkRes -Name 'BackupPath' -Default ''))) 'Install-NomnomMod reports BackupPath when overwriting existing folder'
    Assert-True (Test-Path -LiteralPath (Join-Path $g1ModDir 'NewMod.dll') -PathType Leaf) 'NewMod.dll installed cleanly'

    Write-Host '38. Gap 2: Preflight lock check prevents half-deleted mod on rollback and uninstall' -ForegroundColor Cyan
    $g2LockGame = Join-Path $tempRoot 'Gap2LockPreflightGame'
    $g2ModDir = Join-Path $g2LockGame 'BepInEx\plugins\PreflightLockMod'
    $g2MapsDir = Join-Path $g2ModDir 'maps'
    New-Item -ItemType Directory -Path $g2MapsDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $g2ModDir 'a_file.txt') -Content 'v1-a'
    Write-Utf8NoBom -Path (Join-Path $g2ModDir 'z_locked.dll') -Content 'v1-z'
    Write-Utf8NoBom -Path (Join-Path $g2MapsDir 'my.nomapz') -Content 'my-map-data'
    $g2Bak = Backup-ModFolder -ModId 'PreflightLockMod' -FolderPath $g2ModDir -MaxBackups 3

    # Update files to v2, then lock z_locked.dll
    Write-Utf8NoBom -Path (Join-Path $g2ModDir 'a_file.txt') -Content 'v2-a'
    Write-Utf8NoBom -Path (Join-Path $g2ModDir 'z_locked.dll') -Content 'v2-z'
    $g2ModObj = [pscustomobject]@{ Id = 'PreflightLockMod'; FolderPath = $g2ModDir; Source = 'NOMM'; RepoKey = $null }

    $g2Handle = [System.IO.File]::Open((Join-Path $g2ModDir 'z_locked.dll'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    $g2RbErr = ''
    $g2UninstErr = ''
    try {
        try {
            Invoke-ModRollback -Mod $g2ModObj -BackupPath $g2Bak -Config (Get-DefaultConfig) -GameDir $g2LockGame -SkipProcessCheck | Out-Null
        } catch {
            $g2RbErr = $_.Exception.Message
        }
        Assert-True ($g2RbErr -match 'z_locked\.dll') 'Rollback fails and names the locked file z_locked.dll'
        Assert-Equal 'v2-a' ([System.IO.File]::ReadAllText((Join-Path $g2ModDir 'a_file.txt'))) 'Failed rollback leaves a_file.txt completely unchanged (not deleted or half-restored)'
        Assert-Equal 'my-map-data' ([System.IO.File]::ReadAllText((Join-Path $g2MapsDir 'my.nomapz'))) 'Failed rollback leaves maps\my.nomapz unchanged'

        try {
            Remove-InstalledMod -Mod $g2ModObj -GameDir $g2LockGame -Config (Get-DefaultConfig) -SkipProcessCheck | Out-Null
        } catch {
            $g2UninstErr = $_.Exception.Message
        }
        Assert-True ($g2UninstErr -match 'z_locked\.dll') 'Uninstall fails and names the locked file z_locked.dll'
        Assert-Equal 'v2-a' ([System.IO.File]::ReadAllText((Join-Path $g2ModDir 'a_file.txt'))) 'Failed uninstall leaves a_file.txt completely unchanged'
        Assert-True (Test-Path -LiteralPath (Join-Path $g2MapsDir 'my.nomapz') -PathType Leaf) 'Failed uninstall leaves maps\my.nomapz in place (not moved away)'
        Assert-Equal 'my-map-data' ([System.IO.File]::ReadAllText((Join-Path $g2MapsDir 'my.nomapz'))) 'Failed uninstall leaves maps\my.nomapz byte-identical'
    } finally {
        $g2Handle.Dispose()
    }

    Write-Host '39. Auto-restore kept maps on reinstall, mod pack import, bundled mod & rollback' -ForegroundColor Cyan
    $kmGame = Join-Path $tempRoot 'KeptMapsRestoreGame'
    $kmModDir = Join-Path $kmGame 'BepInEx\plugins\MapRestoreMod'
    $kmOtherKept = Join-Path $script:LocalDir 'kept-maps\OtherUnrelatedMod\20260101-000000-000\maps'
    New-Item -ItemType Directory -Path (Join-Path $kmModDir 'maps\sub'), $kmOtherKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmOtherKept 'untouched.nomapz') -Content 'other-mod-map'
    Write-Utf8NoBom -Path (Join-Path $kmModDir 'MapRestoreMod.dll') -Content 'dll-v1'
    Write-Utf8NoBom -Path (Join-Path $kmModDir 'meta.json') -Content '{"id":"MapRestoreMod","artifact":{"version":"1.0.0"}}'
    $kmBytesA = [byte[]](11, 22, 33, 44)
    $kmBytesB = [byte[]](55, 66, 77, 88)
    $kmBytesC = [byte[]](99, 100, 101, 102)
    $kmBytesTxt = [byte[]](72, 105, 33)
    [System.IO.File]::WriteAllBytes((Join-Path $kmModDir 'maps\a.nomapz'), $kmBytesA)
    [System.IO.File]::WriteAllBytes((Join-Path $kmModDir 'b.nomapz'), $kmBytesB)
    [System.IO.File]::WriteAllBytes((Join-Path $kmModDir 'maps\sub\c.nomapz'), $kmBytesC)
    [System.IO.File]::WriteAllBytes((Join-Path $kmModDir 'maps\readme.txt'), $kmBytesTxt)

    # Test 1: Uninstall -> reinstall via Install-NomnomMod restores all maps & removes empty kept folder
    $kmModObj = [pscustomobject]@{ Id = 'MapRestoreMod'; FolderPath = $kmModDir; Source = 'NOMM'; RepoKey = $null }
    $kmUninst = Remove-InstalledMod -Mod $kmModObj -GameDir $kmGame -Config (Get-DefaultConfig) -SkipProcessCheck
    Assert-True (-not (Test-Path -LiteralPath $kmModDir)) 'MapRestoreMod uninstalled cleanly'

    $kmAssetDll = Join-Path $tempRoot 'km_reinstall.dll'
    New-SyntheticPluginDll -OutputPath $kmAssetDll -Guid 'MapRestoreMod' -PluginName 'MapRestoreMod' -Version '1.0.0'
    $kmRec = [pscustomobject]@{
        Id = 'MapRestoreMod'; DisplayName = 'MapRestoreMod'; Type = 'plugin'; Extends = $null
        LatestStable = [pscustomobject]@{ fileName = 'MapRestoreMod.dll'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://example/MapRestoreMod.dll' }
        LatestAny = $null
    }
    $kmReinst = Install-NomnomMod -NomnomRecord $kmRec -GameDir $kmGame -DownloadOverridePath $kmAssetDll -SkipProcessCheck
    Assert-Equal ([System.BitConverter]::ToString($kmBytesA)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $kmModDir 'maps\a.nomapz')))) 'Test 1: maps\a.nomapz restored byte-identical via Install-NomnomMod'
    Assert-Equal ([System.BitConverter]::ToString($kmBytesB)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $kmModDir 'b.nomapz')))) 'Test 1: root b.nomapz restored byte-identical via Install-NomnomMod'
    Assert-Equal ([System.BitConverter]::ToString($kmBytesC)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $kmModDir 'maps\sub\c.nomapz')))) 'Test 1: nested maps\sub\c.nomapz restored byte-identical'
    Assert-Equal ([System.BitConverter]::ToString($kmBytesTxt)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $kmModDir 'maps\readme.txt')))) 'Test 1: non-.nomapz file inside maps\ restored byte-identical'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:LocalDir 'kept-maps\MapRestoreMod'))) 'Test 1: empty kept-maps\MapRestoreMod folder removed'
    Assert-True ([string]$kmReinst.KeptMaps.Message -match 'Put back') 'Test 1: Install-NomnomMod reports restored maps message'

    # Test 2a: Mod Pack import restores kept maps
    Remove-InstalledMod -Mod $kmModObj -GameDir $kmGame -Config (Get-DefaultConfig) -SkipProcessCheck | Out-Null
    $kmPack = [pscustomobject]@{
        schemaVersion = 1
        mods = @(
            [pscustomobject]@{
                id = 'MapRestoreMod'; displayName = 'MapRestoreMod'; source = 'NOMM'; type = 'plugin'
                version = '1.0.0'; fileName = 'MapRestoreMod.dll'
                downloadUrl = 'https://github.com/orig/MapRestoreMod/releases/download/v1.0.0/MapRestoreMod.dll'
            }
        )
        unmanagedMods = @()
    }
    $kmResolver = { param($pm) return [pscustomobject]@{ Path = $kmAssetDll; FileName = 'MapRestoreMod.dll'; Version = '1.0.0'; DownloadUrl = $pm.downloadUrl; UsedFallback = $false } }
    $kmPackRes = Invoke-ModPackApply -Pack $kmPack -GameDir $kmGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -LocalAssetResolver $kmResolver
    Assert-Equal 0 $kmPackRes.errors.Count 'Test 2a: Mod pack import succeeds'
    Assert-True (Test-Path -LiteralPath (Join-Path $kmModDir 'maps\a.nomapz') -PathType Leaf) 'Test 2a: Mod pack import restored maps\a.nomapz'
    Assert-True (@($kmPackRes.warnings | Where-Object { $_ -match 'Put back' }).Count -ge 1) 'Test 2a: Mod pack result reports restored maps'

    # Test 2b: Bundled folder mod restores kept maps
    $kmBunSrc = Join-Path $tempRoot 'KmBundledSrc'
    $kmBunMod = Join-Path $kmBunSrc 'BepInEx\plugins\BunMapMod'
    New-Item -ItemType Directory -Path $kmBunMod -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmBunMod 'BunMapMod.dll') -Content 'bun-dll'
    $kmBunZip = Join-Path $tempRoot 'km_bun.zip'
    Export-ModPackZip -GameDir $kmBunSrc -Config (Get-DefaultConfig) -DestinationZip $kmBunZip -IncludeModIds @('BunMapMod') | Out-Null
    $kmBunKept = Join-Path $script:LocalDir 'kept-maps\BunMapMod\20260102-000000-000\maps'
    New-Item -ItemType Directory -Path $kmBunKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmBunKept 'bun.nomapz') -Content 'bun-map-bytes'
    $kmBunRead = Read-ModPackZip -ZipPath $kmBunZip
    $kmBunRes = Invoke-ModPackApply -Pack $kmBunRead.Pack -GameDir $kmGame -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck -PackZipPath $kmBunZip -ApprovedBundledIds @('BunMapMod')
    Assert-Equal 0 $kmBunRes.errors.Count 'Test 2b: Bundled folder mod import succeeds'
    Assert-Equal 'bun-map-bytes' ([System.IO.File]::ReadAllText((Join-Path $kmGame 'BepInEx\plugins\BunMapMod\maps\bun.nomapz'))) 'Test 2b: Bundled folder mod restored kept map'

    # Test 2c: Invoke-ModRollback restores kept maps
    $kmRbBak = Backup-ModFolder -ModId 'MapRestoreMod' -FolderPath $kmModDir -MaxBackups 3
    $kmRbKept = Join-Path $script:LocalDir 'kept-maps\MapRestoreMod\20260103-000000-000\maps'
    New-Item -ItemType Directory -Path $kmRbKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmRbKept 'rb_extra.nomapz') -Content 'rb-kept-map'
    $kmRbRes = Invoke-ModRollback -Mod $kmModObj -BackupPath $kmRbBak -Config (Get-DefaultConfig) -GameDir $kmGame -SkipProcessCheck
    Assert-Equal 'rb-kept-map' ([System.IO.File]::ReadAllText((Join-Path $kmModDir 'maps\rb_extra.nomapz'))) 'Test 2c: Invoke-ModRollback restored kept map'

    # Test 3: Existing map in mod folder is NOT overwritten; kept one stays with warning including path
    $kmExistKept = Join-Path $script:LocalDir 'kept-maps\MapRestoreMod\20260104-000000-000\maps'
    New-Item -ItemType Directory -Path $kmExistKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmExistKept 'a.nomapz') -Content 'older-kept-version'
    $kmT3 = Restore-KeptMaps -ModId 'MapRestoreMod' -TargetFolder $kmModDir
    Assert-Equal ([System.BitConverter]::ToString($kmBytesA)) ([System.BitConverter]::ToString([System.IO.File]::ReadAllBytes((Join-Path $kmModDir 'maps\a.nomapz')))) 'Test 3: Existing maps\a.nomapz is NOT overwritten'
    Assert-True (Test-Path -LiteralPath (Join-Path $kmExistKept 'a.nomapz') -PathType Leaf) 'Test 3: Conflicting kept map stays in kept-maps'
    Assert-True ($kmT3.Warning -match 'a\.nomapz' -and $kmT3.Warning -match 'kept-maps') 'Test 3: Warning names left-behind file and kept-maps path'
    Remove-Item -LiteralPath (Join-Path $script:LocalDir 'kept-maps\MapRestoreMod') -Recurse -Force -ErrorAction SilentlyContinue

    # Test 4: Two kept stamps -> newest wins, older duplicate stays, older unique map is restored
    $kmMultiTarget = Join-Path $tempRoot 'KmMultiTarget'
    New-Item -ItemType Directory -Path $kmMultiTarget -Force | Out-Null
    $kmOldStamp = Join-Path $script:LocalDir 'kept-maps\MultiStampMod\20260101-100000-000\maps'
    $kmNewStamp = Join-Path $script:LocalDir 'kept-maps\MultiStampMod\20260102-100000-000\maps'
    New-Item -ItemType Directory -Path $kmOldStamp, $kmNewStamp -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmOldStamp 'shared.nomapz') -Content 'old-shared'
    Write-Utf8NoBom -Path (Join-Path $kmOldStamp 'older_only.nomapz') -Content 'old-unique'
    Write-Utf8NoBom -Path (Join-Path $kmNewStamp 'shared.nomapz') -Content 'new-shared'
    $kmT4 = Restore-KeptMaps -ModId 'MultiStampMod' -TargetFolder $kmMultiTarget
    Assert-Equal 'new-shared' ([System.IO.File]::ReadAllText((Join-Path $kmMultiTarget 'maps\shared.nomapz'))) 'Test 4: Newest kept copy of shared.nomapz wins'
    Assert-Equal 'old-unique' ([System.IO.File]::ReadAllText((Join-Path $kmMultiTarget 'maps\older_only.nomapz'))) 'Test 4: Older unique map older_only.nomapz is also restored'
    Assert-True (Test-Path -LiteralPath (Join-Path $kmOldStamp 'shared.nomapz') -PathType Leaf) 'Test 4: Older duplicate shared.nomapz stays in kept-maps'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:LocalDir 'kept-maps\MultiStampMod\20260102-100000-000'))) 'Test 4: Empty newest stamp folder cleaned up'

    # Test 5: One kept file locked -> install still succeeds, locked file stays, others restored, warning shown
    $kmLockKept = Join-Path $script:LocalDir 'kept-maps\LockKeptMod\20260105-000000-000\maps'
    New-Item -ItemType Directory -Path $kmLockKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmLockKept 'good.nomapz') -Content 'good-map'
    $kmLockedFile = Join-Path $kmLockKept 'locked.nomapz'
    Write-Utf8NoBom -Path $kmLockedFile -Content 'locked-map'
    $kmLockRec = [pscustomobject]@{
        Id = 'LockKeptMod'; DisplayName = 'LockKeptMod'; Type = 'plugin'; Extends = $null
        LatestStable = [pscustomobject]@{ fileName = 'LockKeptMod.dll'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://example/LockKeptMod.dll' }
        LatestAny = $null
    }
    $kmLockH = [System.IO.File]::Open($kmLockedFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $kmLockInst = Install-NomnomMod -NomnomRecord $kmLockRec -GameDir $kmGame -DownloadOverridePath $kmAssetDll -SkipProcessCheck
    } finally {
        $kmLockH.Dispose()
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $kmGame 'BepInEx\plugins\LockKeptMod\LockKeptMod.dll') -PathType Leaf) 'Test 5: Install still succeeds when a kept map is locked'
    Assert-Equal 'good-map' ([System.IO.File]::ReadAllText((Join-Path $kmGame 'BepInEx\plugins\LockKeptMod\maps\good.nomapz'))) 'Test 5: Unlocked kept map is restored'
    Assert-True (Test-Path -LiteralPath $kmLockedFile -PathType Leaf) 'Test 5: Locked kept map stays in kept-maps'
    Assert-True ($kmLockInst.KeptMaps.Warning -match 'locked\.nomapz') 'Test 5: Warning names locked kept map'

    # Test 6: Failed install leaves kept-maps unchanged
    $kmFailKept = Join-Path $script:LocalDir 'kept-maps\FailInstMod\20260106-000000-000\maps'
    New-Item -ItemType Directory -Path $kmFailKept -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $kmFailKept 'stay.nomapz') -Content 'must-stay'
    $kmFailRec = [pscustomobject]@{
        Id = 'FailInstMod'; DisplayName = 'FailInstMod'; Type = 'plugin'; Extends = $null
        LatestStable = [pscustomobject]@{ fileName = 'FailInstMod.unsupported'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://example/FailInstMod.unsupported' }
        LatestAny = $null
    }
    $kmBadAsset = Join-Path $tempRoot 'FailInstMod.unsupported'
    Write-Utf8NoBom -Path $kmBadAsset -Content 'bad'
    $kmFailThrew = $false
    try {
        Install-NomnomMod -NomnomRecord $kmFailRec -GameDir $kmGame -DownloadOverridePath $kmBadAsset -SkipProcessCheck | Out-Null
    } catch { $kmFailThrew = $true }
    Assert-True $kmFailThrew 'Test 6: Unsupported asset install fails'
    Assert-True (Test-Path -LiteralPath (Join-Path $kmFailKept 'stay.nomapz') -PathType Leaf) 'Test 6: Failed install leaves kept-maps untouched'

    # Test 7: Another mod's kept maps are never touched
    Assert-Equal 'other-mod-map' ([System.IO.File]::ReadAllText((Join-Path $kmOtherKept 'untouched.nomapz'))) 'Test 7: Other mod kept maps are never touched'

    Write-Host 'Get-UninstalledModBackups (read-only backup discovery)' -ForegroundColor Cyan
    $ubGame = Join-Path $tempRoot 'UbGame'
    $ubBackups = Join-Path $tempRoot 'UbBackups'
    New-Item -ItemType Directory -Path (Join-Path $ubGame 'BepInEx\plugins'), (Join-Path $ubGame 'BepInEx\disabledPlugins'), $ubBackups -Force | Out-Null

    $prevBackupsDir = $script:BackupsDir
    $script:BackupsDir = $ubBackups
    try {
        # Enabled mod with backup (must NOT be listed)
        $ubEnDir = Join-Path $ubGame 'BepInEx\plugins\EnMod'
        New-Item -ItemType Directory -Path $ubEnDir -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubEnDir 'meta.json') -Content '{"id":"EnMod","artifact":{"fileName":"EnMod.dll","version":"1.0.0","type":"plugin","downloadUrl":"https://github.com/a/b/releases/download/v1.0.0/EnMod.dll"}}'
        $ubEnBak = Join-Path $ubBackups 'EnMod\20260110-100000-000'
        New-Item -ItemType Directory -Path $ubEnBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubEnBak 'meta.json') -Content '{"id":"EnMod","artifact":{"version":"1.0.0","type":"plugin"}}'

        # Disabled mod with backup (must NOT be listed even when includeDisabledPlugins is off)
        $ubDisDir = Join-Path $ubGame 'BepInEx\disabledPlugins\DisMod'
        New-Item -ItemType Directory -Path $ubDisDir -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubDisDir 'meta.json') -Content '{"id":"DisMod","artifact":{"fileName":"DisMod.dll","version":"1.1.0","type":"plugin","downloadUrl":"https://github.com/a/c/releases/download/v1.1.0/DisMod.dll"}}'
        $ubDisBak = Join-Path $ubBackups 'DisMod\20260111-100000-000'
        New-Item -ItemType Directory -Path $ubDisBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubDisBak 'meta.json') -Content '{"id":"DisMod","artifact":{"version":"1.1.0","type":"plugin"}}'

        # Case-insensitive installed mod (CaseMod installed, backup folder casemod with meta.json CASEMOD)
        $ubCaseDir = Join-Path $ubGame 'BepInEx\plugins\CaseMod'
        New-Item -ItemType Directory -Path $ubCaseDir -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubCaseDir 'meta.json') -Content '{"id":"CaseMod","artifact":{"fileName":"CaseMod.dll","version":"1.0.0","type":"plugin","downloadUrl":"https://github.com/a/case/releases/download/v1.0.0/CaseMod.dll"}}'
        $ubCaseBak = Join-Path $ubBackups 'casemod\20260112-100000-000'
        New-Item -ItemType Directory -Path $ubCaseBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubCaseBak 'meta.json') -Content '{"id":"CASEMOD","artifact":{"version":"1.0.0","type":"plugin"}}'

        # Uninstalled NOMM mod with 2 backups
        $ubNommOld = Join-Path $ubBackups 'OldNomm\20260101-080000-000'
        $ubNommNew = Join-Path $ubBackups 'OldNomm\20260202-123045-123'
        New-Item -ItemType Directory -Path $ubNommOld, $ubNommNew -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubNommOld 'meta.json') -Content '{"id":"OldNomm","artifact":{"version":"1.0.0","type":"plugin"}}'
        Write-Utf8NoBom -Path (Join-Path $ubNommNew 'meta.json') -Content '{"id":"OldNomm","artifact":{"version":"1.4.0","type":"plugin"}}'

        # Uninstalled GitHub mod with <stamp>.json sidecar
        $ubGhBak = Join-Path $ubBackups 'OldGhMod\20260205-091500-500'
        New-Item -ItemType Directory -Path $ubGhBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubGhBak 'OldGhMod.dll') -Content 'gh-dll'
        Write-Utf8NoBom -Path "$ubGhBak.json" -Content '{"installedVersion":"2.1.0","installedTag":"v2.1.0","installedAsset":"OldGhMod.dll","downloadUrl":"https://github.com/ghdev/oldgh/releases/download/v2.1.0/OldGhMod.dll"}'

        # Uninstalled loose .dll backup
        $ubLooseBak = Join-Path $ubBackups 'LooseMod.dll\20260120-110000-000'
        New-Item -ItemType Directory -Path $ubLooseBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubLooseBak 'LooseMod.dll') -Content 'loose-dll'

        # Uninstalled .nobp addon folder backup
        $ubNobpBak = Join-Path $ubBackups 'OldPlane\20260125-140000-000'
        New-Item -ItemType Directory -Path $ubNobpBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubNobpBak 'plane.nobp') -Content 'nobp-bytes'

        # Empty backup folder (no timestamped subfolders) -> skipped
        New-Item -ItemType Directory -Path (Join-Path $ubBackups 'EmptyBackupMod') -Force | Out-Null

        # Broken meta.json backup -> logged and skipped, no crash
        $ubBrokenBak = Join-Path $ubBackups 'BrokenMetaMod\20260130-150000-000'
        New-Item -ItemType Directory -Path $ubBrokenBak -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $ubBrokenBak 'meta.json') -Content '{broken json'

        # Snapshot all backup files & hashes BEFORE scanning
        $beforeHashes = @{}
        Get-ChildItem -LiteralPath $ubBackups -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($ubBackups.Length)
            $beforeHashes[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }

        $mockNomnom = [pscustomobject]@{
            ById = @{
                'oldnomm' = [pscustomobject]@{
                    Id          = 'OldNomm'
                    DisplayName = 'Old NOMM Display'
                    Authors     = @('Alice', 'Bob')
                }
            }
        }

        $ubCfgOff = Get-DefaultConfig
        $ubCfgOff.includeDisabledPlugins = $false
        $ubRes = Get-UninstalledModBackups -GameDir $ubGame -Config $ubCfgOff -NomnomIndex $mockNomnom

        Assert-True ($ubRes -is [System.Array]) 'Get-UninstalledModBackups returns an array'
        Assert-Equal 4 $ubRes.Count 'Lists exactly 4 uninstalled mods (excludes enabled, disabled, case-match, empty, broken)'

        $rNomm = @($ubRes | Where-Object { $_['id'] -eq 'OldNomm' }) | Select-Object -First 1
        Assert-True ($null -ne $rNomm) 'OldNomm listed'
        Assert-Equal 'Old NOMM Display' $rNomm['displayName'] 'OldNomm displayName from NOMNOM index'
        Assert-Equal 'Alice, Bob' $rNomm['authors'] 'OldNomm authors from NOMNOM index'
        Assert-Equal 'plugin' $rNomm['type'] 'OldNomm type is plugin'
        Assert-Equal 'NOMM' $rNomm['source'] 'OldNomm source is NOMM'
        Assert-Equal '1.4.0' $rNomm['version'] 'OldNomm version from newest meta.json'
        Assert-Equal 2 $rNomm['backupCount'] 'OldNomm backupCount is 2'
        Assert-Equal '2026-02-02T12:30:45.123' $rNomm['lastBackup'] 'OldNomm lastBackup ISO timestamp'

        $rGh = @($ubRes | Where-Object { $_['id'] -eq 'OldGhMod' }) | Select-Object -First 1
        Assert-True ($null -ne $rGh) 'OldGhMod listed'
        Assert-Equal 'plugin' $rGh['type'] 'OldGhMod type is plugin'
        Assert-Equal 'GitHub' $rGh['source'] 'OldGhMod source is GitHub from sidecar'
        Assert-Equal '2.1.0' $rGh['version'] 'OldGhMod version from sidecar'
        Assert-Equal '2026-02-05T09:15:00.500' $rGh['lastBackup'] 'OldGhMod lastBackup ISO timestamp'

        $rLoose = @($ubRes | Where-Object { $_['id'] -eq 'LooseMod.dll' }) | Select-Object -First 1
        Assert-True ($null -ne $rLoose) 'LooseMod.dll listed'
        Assert-Equal 'plugin' $rLoose['type'] 'LooseMod.dll type is plugin'
        Assert-Equal 'Unknown' $rLoose['source'] 'LooseMod.dll source is Unknown (does not guess Local)'
        Assert-Equal '' $rLoose['version'] 'LooseMod.dll version is blank'

        $rNobp = @($ubRes | Where-Object { $_['id'] -eq 'OldPlane' }) | Select-Object -First 1
        Assert-True ($null -ne $rNobp) 'OldPlane listed'
        Assert-Equal 'addon' $rNobp['type'] 'OldPlane detected as addon from .nobp file'
        Assert-Equal 'Unknown' $rNobp['source'] 'OldPlane source is Unknown'
        Assert-Equal '' $rNobp['version'] 'OldPlane version is blank'

        Assert-True ($null -eq (@($ubRes | Where-Object { $_['id'] -ieq 'EnMod' -or $_['id'] -ieq 'DisMod' -or $_['id'] -ieq 'CaseMod' -or $_['id'] -ieq 'EmptyBackupMod' -or $_['id'] -ieq 'BrokenMetaMod' }) | Select-Object -First 1)) 'Installed (enabled/disabled/case-match), empty, and broken backups are excluded'

        # Verify backup files and SHA-256 hashes are completely unchanged after scan
        $afterHashes = @{}
        Get-ChildItem -LiteralPath $ubBackups -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($ubBackups.Length)
            $afterHashes[$rel] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
        $hashesMatch = ($beforeHashes.Count -eq $afterHashes.Count)
        if ($hashesMatch) {
            foreach ($k in $beforeHashes.Keys) {
                if (-not $afterHashes.ContainsKey($k) -or $afterHashes[$k] -ne $beforeHashes[$k]) {
                    $hashesMatch = $false
                    break
                }
            }
        }
        Assert-True $hashesMatch 'Backup file list and SHA-256 hashes are identical before and after Get-UninstalledModBackups'
    } finally {
        $script:BackupsDir = $prevBackupsDir
    }

    Write-Host '40. Safety Fix 1: Rollback saves current version first, protects target, recovers on partway failure' -ForegroundColor Cyan
    $rb1Game = Join-Path $tempRoot 'SafetyFix1RollbackGame'
    $rb1ModDir = Join-Path $rb1Game 'BepInEx\plugins\RbCustomMod'
    New-Item -ItemType Directory -Path $rb1ModDir -Force | Out-Null

    # 40a. Rollback while a custom build is installed saves custom build bytes + GitHub sidecar
    Write-Utf8NoBom -Path (Join-Path $rb1ModDir 'RbCustomMod.dll') -Content 'v1-official-bytes'
    Write-Utf8NoBom -Path (Join-Path $rb1ModDir 'meta.json') -Content '{"id":"RbCustomMod","artifact":{"version":"1.0.0"}}'
    $rb1GhCfg = Get-DefaultConfig
    $rb1GhCfg.maxBackupsPerMod = 3
    $rb1GhEntry = [pscustomobject]@{
        name               = 'RbCustomMod'
        repo               = 'owner/rbcustom'
        type               = 'plugin'
        includePrereleases = $false
        assetPattern       = ''
        installedVersion   = '1.0.0'
        installedTag       = 'v1.0.0'
        installedAsset     = 'RbCustomMod.dll'
        downloadUrl        = 'https://github.com/owner/rbcustom/releases/download/v1.0.0/RbCustomMod.dll'
    }
    $rb1GhCfg.githubMods = @($rb1GhEntry)
    $rb1OldBak = Backup-ModFolder -ModId 'RbCustomMod' -FolderPath $rb1ModDir -MaxBackups 3 -GitHubMetadata $rb1GhEntry
    Start-Sleep -Milliseconds 15

    # Replace installed mod with custom build bytes and updated config entry
    Write-Utf8NoBom -Path (Join-Path $rb1ModDir 'RbCustomMod.dll') -Content 'custom-build-unique-bytes-XYZ'
    $rb1GhEntry.installedVersion = '1.2.0-custom'
    $rb1GhEntry.installedTag = 'v1.2.0-custom'
    $rb1ModObj = [pscustomobject]@{ Id = 'RbCustomMod'; FolderPath = $rb1ModDir; Source = 'GitHub'; ConfigEntry = $rb1GhEntry; RepoKey = 'owner/rbcustom' }

    $rb1Res = Invoke-ModRollback -Mod $rb1ModObj -BackupPath $rb1OldBak -Config $rb1GhCfg -GameDir $rb1Game -SkipProcessCheck
    $rb1SavedPath = [string](Get-ObjectProperty -Object $rb1Res -Name 'SavedBackupPath' -Default '')
    $rb1SavedName = [string](Get-ObjectProperty -Object $rb1Res -Name 'SavedBackupName' -Default '')
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb1SavedPath) -and (Test-Path -LiteralPath $rb1SavedPath -PathType Container)) '40a: Rollback returns SavedBackupPath of current version'
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb1SavedName)) '40a: Rollback returns SavedBackupName'
    Assert-Equal 'custom-build-unique-bytes-XYZ' ([System.IO.File]::ReadAllText((Join-Path $rb1SavedPath 'RbCustomMod.dll'))) '40a: Custom build bytes preserved in new backup'
    Assert-True (Test-Path -LiteralPath "$rb1SavedPath.json" -PathType Leaf) '40a: GitHub mod gets sidecar .json for saved current version'
    $rb1SavedSidecar = Read-JsonFile -Path "$rb1SavedPath.json"
    Assert-Equal '1.2.0-custom' ([string](Get-ObjectProperty -Object $rb1SavedSidecar -Name 'installedVersion' -Default '')) '40a: Saved sidecar records previous installedVersion 1.2.0-custom'
    Assert-Equal 'v1-official-bytes' ([System.IO.File]::ReadAllText((Join-Path $rb1ModDir 'RbCustomMod.dll'))) '40a: Target backup bytes restored to mod folder'

    # 40b. Rollback to the oldest backup when limit (maxBackupsPerMod=2) is already reached
    $rb2ModDir = Join-Path $rb1Game 'BepInEx\plugins\RbOldestLimitMod'
    New-Item -ItemType Directory -Path $rb2ModDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'Mod.dll') -Content 'oldest-v1-bytes'
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'meta.json') -Content '{"id":"RbOldestLimitMod","artifact":{"version":"1.0.0"}}'
    $rb2Oldest = Backup-ModFolder -ModId 'RbOldestLimitMod' -FolderPath $rb2ModDir -MaxBackups 2
    Start-Sleep -Milliseconds 15
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'Mod.dll') -Content 'mid-v2-bytes'
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'meta.json') -Content '{"id":"RbOldestLimitMod","artifact":{"version":"2.0.0"}}'
    $rb2Mid = Backup-ModFolder -ModId 'RbOldestLimitMod' -FolderPath $rb2ModDir -MaxBackups 2
    Start-Sleep -Milliseconds 15
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'Mod.dll') -Content 'current-v3-bytes'
    Write-Utf8NoBom -Path (Join-Path $rb2ModDir 'meta.json') -Content '{"id":"RbOldestLimitMod","artifact":{"version":"3.0.0"}}'
    $rb2Cfg = Get-DefaultConfig
    $rb2Cfg.maxBackupsPerMod = 2
    $rb2ModObj = [pscustomobject]@{ Id = 'RbOldestLimitMod'; FolderPath = $rb2ModDir; Source = 'NOMM'; RepoKey = $null }
    $rb2Res = Invoke-ModRollback -Mod $rb2ModObj -BackupPath $rb2Oldest -Config $rb2Cfg -GameDir $rb1Game -SkipProcessCheck
    Assert-True (Test-Path -LiteralPath $rb2Oldest -PathType Container) '40b: Oldest target backup was not pruned during pre-rollback backup'
    Assert-Equal 'oldest-v1-bytes' ([System.IO.File]::ReadAllText((Join-Path $rb2ModDir 'Mod.dll'))) '40b: Oldest backup content restored correctly'
    $rb2SavedPath = [string](Get-ObjectProperty -Object $rb2Res -Name 'SavedBackupPath' -Default '')
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb2SavedPath) -and (Test-Path -LiteralPath (Join-Path $rb2SavedPath 'Mod.dll') -PathType Leaf)) '40b: Current v3 was saved in a new backup'
    Assert-Equal 'current-v3-bytes' ([System.IO.File]::ReadAllText((Join-Path $rb2SavedPath 'Mod.dll'))) '40b: Saved backup holds v3 bytes'

    # 40c. Locked file or missing backup: nothing changes and NO new backup appears
    $rb3ModDir = Join-Path $rb1Game 'BepInEx\plugins\RbNoNewBakMod'
    New-Item -ItemType Directory -Path $rb3ModDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $rb3ModDir 'Mod.dll') -Content 'v1-data'
    Write-Utf8NoBom -Path (Join-Path $rb3ModDir 'meta.json') -Content '{"id":"RbNoNewBakMod","artifact":{"version":"1.0.0"}}'
    $rb3Bak1 = Backup-ModFolder -ModId 'RbNoNewBakMod' -FolderPath $rb3ModDir -MaxBackups 3
    Write-Utf8NoBom -Path (Join-Path $rb3ModDir 'Mod.dll') -Content 'v2-data'
    $rb3ModObj = [pscustomobject]@{ Id = 'RbNoNewBakMod'; FolderPath = $rb3ModDir; Source = 'NOMM'; RepoKey = $null }
    $rb3Root = Join-Path $script:BackupsDir 'RbNoNewBakMod'
    $rb3CountBefore = @(Get-ChildItem -LiteralPath $rb3Root -Directory).Count

    $rb3MissingErr = ''
    try {
        Invoke-ModRollback -Mod $rb3ModObj -BackupPath (Join-Path $rb3Root '20990101-000000-000') -Config (Get-DefaultConfig) -GameDir $rb1Game -SkipProcessCheck | Out-Null
    } catch { $rb3MissingErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb3MissingErr)) '40c: Missing backup throws error'
    Assert-Equal $rb3CountBefore @(Get-ChildItem -LiteralPath $rb3Root -Directory).Count '40c: Missing backup creates NO new backup'
    Assert-Equal 'v2-data' ([System.IO.File]::ReadAllText((Join-Path $rb3ModDir 'Mod.dll'))) '40c: Missing backup leaves mod untouched'

    $rb3Lock = [System.IO.File]::Open((Join-Path $rb3ModDir 'Mod.dll'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    $rb3LockErr = ''
    try {
        Invoke-ModRollback -Mod $rb3ModObj -BackupPath $rb3Bak1 -Config (Get-DefaultConfig) -GameDir $rb1Game -SkipProcessCheck | Out-Null
    } catch { $rb3LockErr = $_.Exception.Message } finally { $rb3Lock.Dispose() }
    Assert-True ($rb3LockErr -match 'Mod\.dll') '40c: Locked file throws error naming locked file'
    Assert-Equal $rb3CountBefore @(Get-ChildItem -LiteralPath $rb3Root -Directory).Count '40c: Locked file creates NO new backup'
    Assert-Equal 'v2-data' ([System.IO.File]::ReadAllText((Join-Path $rb3ModDir 'Mod.dll'))) '40c: Locked file leaves mod untouched'

    # 40d. Rollback that fails partway: current version is put back in place and error includes new backup path
    $rb4ModDir = Join-Path $rb1Game 'BepInEx\plugins\RbPartwayFailMod'
    New-Item -ItemType Directory -Path $rb4ModDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $rb4ModDir 'a_first.txt') -Content 'v1-first'
    Write-Utf8NoBom -Path (Join-Path $rb4ModDir 'z_second.txt') -Content 'v1-second'
    Write-Utf8NoBom -Path (Join-Path $rb4ModDir 'meta.json') -Content '{"id":"RbPartwayFailMod","artifact":{"version":"1.0.0"}}'
    $rb4OldBak = Backup-ModFolder -ModId 'RbPartwayFailMod' -FolderPath $rb4ModDir -MaxBackups 3
    Start-Sleep -Milliseconds 15
    Write-Utf8NoBom -Path (Join-Path $rb4ModDir 'a_first.txt') -Content 'v2-current-first'
    Write-Utf8NoBom -Path (Join-Path $rb4ModDir 'z_second.txt') -Content 'v2-current-second'
    $rb4ModObj = [pscustomobject]@{ Id = 'RbPartwayFailMod'; FolderPath = $rb4ModDir; Source = 'NOMM'; RepoKey = $null }
    # Lock a file inside the OLD backup with FileShare.None so Restore-ModBackup deletes current files and then fails while copying from the old backup
    $rb4BakLock = [System.IO.File]::Open((Join-Path $rb4OldBak 'z_second.txt'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $rb4PartwayErr = ''
    try {
        Invoke-ModRollback -Mod $rb4ModObj -BackupPath $rb4OldBak -Config (Get-DefaultConfig) -GameDir $rb1Game -SkipProcessCheck | Out-Null
    } catch { $rb4PartwayErr = $_.Exception.Message } finally { $rb4BakLock.Dispose() }
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb4PartwayErr)) '40d: Partway rollback failure throws'
    Assert-Equal 'v2-current-first' ([System.IO.File]::ReadAllText((Join-Path $rb4ModDir 'a_first.txt'))) '40d: Current version a_first.txt is back in place after partway failure'
    Assert-Equal 'v2-current-second' ([System.IO.File]::ReadAllText((Join-Path $rb4ModDir 'z_second.txt'))) '40d: Current version z_second.txt is back in place after partway failure'
    $rb4NewestBak = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'RbPartwayFailMod') -Directory | Sort-Object Name -Descending | Select-Object -First 1)[0]
    Assert-True ($rb4PartwayErr -like "*$($rb4NewestBak.FullName)*") '40d: Error message includes the new backup path'

    # 40e. Loose single-file mod rollback saves current version first
    $rb5LooseFile = Join-Path $rb1Game 'BepInEx\plugins\LooseRb.dll'
    Write-Utf8NoBom -Path $rb5LooseFile -Content 'loose-v1'
    $rb5OldBak = Backup-ModFolder -ModId 'LooseRb.dll' -FolderPath $rb5LooseFile -MaxBackups 3
    Start-Sleep -Milliseconds 15
    Write-Utf8NoBom -Path $rb5LooseFile -Content 'loose-v2-custom'
    $rb5ModObj = [pscustomobject]@{ Id = 'LooseRb.dll'; FolderPath = $rb5LooseFile; Source = 'Local'; Kind = 'file'; RepoKey = $null }
    $rb5Res = Invoke-ModRollback -Mod $rb5ModObj -BackupPath $rb5OldBak -Config (Get-DefaultConfig) -GameDir $rb1Game -SkipProcessCheck
    $rb5SavedPath = [string](Get-ObjectProperty -Object $rb5Res -Name 'SavedBackupPath' -Default '')
    Assert-True (-not [string]::IsNullOrWhiteSpace($rb5SavedPath) -and (Test-Path -LiteralPath (Join-Path $rb5SavedPath 'LooseRb.dll') -PathType Leaf)) '40e: Loose single-file mod rollback saves current file in new backup'
    Assert-Equal 'loose-v2-custom' ([System.IO.File]::ReadAllText((Join-Path $rb5SavedPath 'LooseRb.dll'))) '40e: Loose single-file saved backup has v2 bytes'
    Assert-Equal 'loose-v1' ([System.IO.File]::ReadAllText($rb5LooseFile)) '40e: Loose single-file mod restored to v1'

    Write-Host '41. Safety Fix 2: Custom builds protected from backup pruning, deduped, failed copy cleans up' -ForegroundColor Cyan
    $cb2Game = Join-Path $tempRoot 'SafetyFix2BackupPruningGame'

    # 41a. One custom build followed by 6 ordinary updates (limit 3) -> custom build still there + 3 ordinary backups
    $cb2ModDir = Join-Path $cb2Game 'BepInEx\plugins\CbPruneMod'
    New-Item -ItemType Directory -Path $cb2ModDir -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $cb2ModDir 'CbPruneMod.dll') -Guid 'CbPruneMod' -PluginName 'CbPruneMod' -Version '1.5.0' -ProductVersion '1.5.0-eran'
    Write-Utf8NoBom -Path (Join-Path $cb2ModDir 'meta.json') -Content '{"id":"CbPruneMod","artifact":{"version":"1.0.0"}}'
    $cb2CustomBak = Backup-ModFolder -ModId 'CbPruneMod' -FolderPath $cb2ModDir -MaxBackups 3
    for ($i = 1; $i -le 6; $i++) {
        Start-Sleep -Milliseconds 15
        $ordVer = "1.$i.0"
        New-SyntheticPluginDll -OutputPath (Join-Path $cb2ModDir 'CbPruneMod.dll') -Guid 'CbPruneMod' -PluginName 'CbPruneMod' -Version $ordVer
        Write-Utf8NoBom -Path (Join-Path $cb2ModDir 'meta.json') -Content "{`"id`":`"CbPruneMod`",`"artifact`":{`"version`":`"$ordVer`"}}"
        Backup-ModFolder -ModId 'CbPruneMod' -FolderPath $cb2ModDir -MaxBackups 3 | Out-Null
    }
    $cb2Dirs = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbPruneMod') -Directory)
    Assert-True (Test-Path -LiteralPath $cb2CustomBak -PathType Container) '41a: Custom build backup survived 6 ordinary updates'
    Assert-Equal 4 $cb2Dirs.Count '41a: Total backups is 4 (1 custom build + 3 ordinary)'

    # 41b. 6 different custom builds with limit 3 -> at most 3 own-build backups
    $cb6ModDir = Join-Path $cb2Game 'BepInEx\plugins\CbSixCustomMod'
    New-Item -ItemType Directory -Path $cb6ModDir -Force | Out-Null
    $cb6Baks = @()
    for ($i = 1; $i -le 6; $i++) {
        Start-Sleep -Milliseconds 15
        New-SyntheticPluginDll -OutputPath (Join-Path $cb6ModDir 'CbSixCustomMod.dll') -Guid 'CbSixCustomMod' -PluginName 'CbSixCustomMod' -Version "2.$i.0" -ProductVersion "2.$i.0-eran"
        Write-Utf8NoBom -Path (Join-Path $cb6ModDir 'meta.json') -Content '{"id":"CbSixCustomMod","artifact":{"version":"1.0.0"}}'
        $cb6Baks += Backup-ModFolder -ModId 'CbSixCustomMod' -FolderPath $cb6ModDir -MaxBackups 3
    }
    $cb6Dirs = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbSixCustomMod') -Directory | Sort-Object Name)
    Assert-Equal 3 $cb6Dirs.Count '41b: 6 different custom builds capped at 3 own-build backups'
    Assert-True (Test-Path -LiteralPath $cb6Baks[5] -PathType Container) '41b: Newest custom build kept'
    Assert-True (-not (Test-Path -LiteralPath $cb6Baks[0])) '41b: Oldest custom build pruned'

    # 41c. Same custom build backed up 4 times -> only 1 copy kept (newest)
    $cbDupDir = Join-Path $cb2Game 'BepInEx\plugins\CbDupCustomMod'
    New-Item -ItemType Directory -Path $cbDupDir -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $cbDupDir 'CbDupCustomMod.dll') -Guid 'CbDupCustomMod' -PluginName 'CbDupCustomMod' -Version '3.0.0' -ProductVersion '3.0.0-custom'
    Write-Utf8NoBom -Path (Join-Path $cbDupDir 'meta.json') -Content '{"id":"CbDupCustomMod","artifact":{"version":"1.0.0"}}'
    $cbDupBaks = @()
    for ($i = 1; $i -le 4; $i++) {
        Start-Sleep -Milliseconds 15
        $cbDupBaks += Backup-ModFolder -ModId 'CbDupCustomMod' -FolderPath $cbDupDir -MaxBackups 3
    }
    $cbDupDirs = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbDupCustomMod') -Directory)
    Assert-Equal 1 $cbDupDirs.Count '41c: Same custom build backed up 4 times deduplicated to 1 copy'
    Assert-True (Test-Path -LiteralPath $cbDupBaks[3] -PathType Container) '41c: Newest duplicate copy is the one kept'

    # 41d. Old backup with no marker but a custom DLL is recognised and kept across ordinary updates
    $cbOldModDir = Join-Path $cb2Game 'BepInEx\plugins\CbLegacyOldMod'
    New-Item -ItemType Directory -Path $cbOldModDir -Force | Out-Null
    $cbOldSnap = Join-Path $script:BackupsDir 'CbLegacyOldMod\20250101-120000-000'
    New-Item -ItemType Directory -Path $cbOldSnap -Force | Out-Null
    New-SyntheticPluginDll -OutputPath (Join-Path $cbOldSnap 'CbLegacyOldMod.dll') -Guid 'CbLegacyOldMod' -PluginName 'CbLegacyOldMod' -Version '1.9.0'
    Write-Utf8NoBom -Path (Join-Path $cbOldSnap 'meta.json') -Content '{"id":"CbLegacyOldMod","artifact":{"version":"1.0.0"}}'
    for ($i = 1; $i -le 4; $i++) {
        Start-Sleep -Milliseconds 15
        $ordVer = "1.$i.0"
        New-SyntheticPluginDll -OutputPath (Join-Path $cbOldModDir 'CbLegacyOldMod.dll') -Guid 'CbLegacyOldMod' -PluginName 'CbLegacyOldMod' -Version $ordVer
        Write-Utf8NoBom -Path (Join-Path $cbOldModDir 'meta.json') -Content "{`"id`":`"CbLegacyOldMod`",`"artifact`":{`"version`":`"$ordVer`"}}"
        Backup-ModFolder -ModId 'CbLegacyOldMod' -FolderPath $cbOldModDir -MaxBackups 3 | Out-Null
    }
    Assert-True (Test-Path -LiteralPath $cbOldSnap -PathType Container) '41d: Pre-existing unmarked backup with custom DLL is recognised and kept'
    Assert-Equal 4 @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbLegacyOldMod') -Directory).Count '41d: 1 old custom backup + 3 ordinary backups = 4'

    # 41e. Mod with no custom builds still keeps exactly 3
    $cbOrdDir = Join-Path $cb2Game 'BepInEx\plugins\CbOrdinaryOnlyMod'
    New-Item -ItemType Directory -Path $cbOrdDir -Force | Out-Null
    for ($i = 1; $i -le 5; $i++) {
        Start-Sleep -Milliseconds 15
        $ordVer = "1.$i.0"
        New-SyntheticPluginDll -OutputPath (Join-Path $cbOrdDir 'CbOrdinaryOnlyMod.dll') -Guid 'CbOrdinaryOnlyMod' -PluginName 'CbOrdinaryOnlyMod' -Version $ordVer
        Write-Utf8NoBom -Path (Join-Path $cbOrdDir 'meta.json') -Content "{`"id`":`"CbOrdinaryOnlyMod`",`"artifact`":{`"version`":`"$ordVer`"}}"
        Backup-ModFolder -ModId 'CbOrdinaryOnlyMod' -FolderPath $cbOrdDir -MaxBackups 3 | Out-Null
    }
    Assert-Equal 3 @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbOrdinaryOnlyMod') -Directory).Count '41e: Mod with no custom builds keeps exactly 3 backups'

    # 41f. Backup that fails while copying: no unfinished folder is left and nothing is pruned
    $cbFailDir = Join-Path $cb2Game 'BepInEx\plugins\CbFailCopyMod'
    New-Item -ItemType Directory -Path $cbFailDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $cbFailDir 'a_ok.txt') -Content 'ok'
    Write-Utf8NoBom -Path (Join-Path $cbFailDir 'meta.json') -Content '{"id":"CbFailCopyMod","artifact":{"version":"1.0.0"}}'
    $cbFailB1 = Backup-ModFolder -ModId 'CbFailCopyMod' -FolderPath $cbFailDir -MaxBackups 2
    Start-Sleep -Milliseconds 15
    $cbFailB2 = Backup-ModFolder -ModId 'CbFailCopyMod' -FolderPath $cbFailDir -MaxBackups 2
    Start-Sleep -Milliseconds 15
    Write-Utf8NoBom -Path (Join-Path $cbFailDir 'z_locked.bin') -Content 'locked-data'
    $cbFailLock = [System.IO.File]::Open((Join-Path $cbFailDir 'z_locked.bin'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $cbFailErr = ''
    try {
        Backup-ModFolder -ModId 'CbFailCopyMod' -FolderPath $cbFailDir -MaxBackups 2 | Out-Null
    } catch { $cbFailErr = $_.Exception.Message } finally { $cbFailLock.Dispose() }
    Assert-True (-not [string]::IsNullOrWhiteSpace($cbFailErr)) '41f: Backup failing while copying throws error'
    $cbFailDirsAfter = @(Get-ChildItem -LiteralPath (Join-Path $script:BackupsDir 'CbFailCopyMod') -Directory)
    Assert-Equal 2 $cbFailDirsAfter.Count '41f: No unfinished backup folder left behind'
    Assert-True ((Test-Path -LiteralPath $cbFailB1 -PathType Container) -and (Test-Path -LiteralPath $cbFailB2 -PathType Container)) '41f: Neither existing backup was pruned on failed copy'

    Write-Host '42. Safety Fix 4: Invoke-DownloadFile verifies non-empty, Content-Length, ExpectedSize, and ExpectedSha256' -ForegroundColor Cyan
    $dlPayloadBytes = [System.Text.Encoding]::UTF8.GetBytes('ValidModPayloadBytes-1234567890-ABCDEF')
    $dlPayloadTmp = Join-Path $tempRoot 'dl_expected_src.dll'
    [System.IO.File]::WriteAllBytes($dlPayloadTmp, $dlPayloadBytes)
    $dlGoodHash = Get-Sha256HashString -FilePath $dlPayloadTmp
    $dlWrongHash = 'sha256:' + ('0' * 64)

    $dlListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $dlListener.Start()
    $dlPort = ([System.Net.IPEndPoint]$dlListener.LocalEndpoint).Port
    $dlBaseUrl = "http://127.0.0.1:$dlPort"

    $dlPs = [powershell]::Create()
    $dlPs.AddScript({
        param($listener, $payload)
        while ($true) {
            try {
                $client = $listener.AcceptTcpClient()
            } catch { break }
            try {
                $stream = $client.GetStream()
                $buf = New-Object byte[] 4096
                $n = $stream.Read($buf, 0, $buf.Length)
                $reqText = [System.Text.Encoding]::ASCII.GetString($buf, 0, [Math]::Max(0, $n))
                $path = '/'
                $m = [regex]::Match($reqText, '^GET\s+(\S+)\s+HTTP/')
                if ($m.Success) { $path = $m.Groups[1].Value }

                if ($path -eq '/truncated') {
                    $hdr = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 10000`r`nConnection: close`r`n`r`n")
                    $stream.Write($hdr, 0, $hdr.Length)
                    $part = [System.Text.Encoding]::ASCII.GetBytes('only-a-few-bytes')
                    $stream.Write($part, 0, $part.Length)
                    $stream.Flush()
                } elseif ($path -eq '/empty') {
                    $hdr = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
                    $stream.Write($hdr, 0, $hdr.Length)
                    $stream.Flush()
                } elseif ($path -eq '/no-cl') {
                    $hdr = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nConnection: close`r`n`r`n")
                    $stream.Write($hdr, 0, $hdr.Length)
                    $stream.Write($payload, 0, $payload.Length)
                    $stream.Flush()
                } else {
                    $hdr = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($hdr, 0, $hdr.Length)
                    $stream.Write($payload, 0, $payload.Length)
                    $stream.Flush()
                }
            } catch {
            } finally {
                try { $client.Close() } catch { }
            }
        }
    }).AddArgument($dlListener).AddArgument($dlPayloadBytes) | Out-Null
    $dlAsync = $dlPs.BeginInvoke()

    try {
        # 42a. Truncated download rejected and partial file deleted
        $dlOut1 = Join-Path $tempRoot 'dl_trunc.dll'
        $dlErr1 = ''
        try { Invoke-DownloadFile -Url "$dlBaseUrl/truncated" -DestinationPath $dlOut1 } catch { $dlErr1 = $_.Exception.Message }
        Assert-True (-not [string]::IsNullOrWhiteSpace($dlErr1)) '42a: Truncated download (Content-Length mismatch) is rejected'
        Assert-True (-not (Test-Path -LiteralPath $dlOut1)) '42a: Partial truncated file is deleted'

        # 42b. Empty download rejected and partial file deleted
        $dlOut2 = Join-Path $tempRoot 'dl_empty.dll'
        $dlErr2 = ''
        try { Invoke-DownloadFile -Url "$dlBaseUrl/empty" -DestinationPath $dlOut2 } catch { $dlErr2 = $_.Exception.Message }
        Assert-True (-not [string]::IsNullOrWhiteSpace($dlErr2)) '42b: Empty download is rejected'
        Assert-True (-not (Test-Path -LiteralPath $dlOut2)) '42b: Empty file is deleted'

        # 42c. Wrong ExpectedSize rejected and partial file deleted
        $dlOut3 = Join-Path $tempRoot 'dl_wrongsize.dll'
        $dlErr3 = ''
        try { Invoke-DownloadFile -Url "$dlBaseUrl/good" -DestinationPath $dlOut3 -ExpectedSize ($dlPayloadBytes.Length + 50) } catch { $dlErr3 = $_.Exception.Message }
        Assert-True (-not [string]::IsNullOrWhiteSpace($dlErr3)) '42c: Wrong ExpectedSize is rejected'
        Assert-True (-not (Test-Path -LiteralPath $dlOut3)) '42c: File with wrong ExpectedSize is deleted'

        # 42d. Wrong ExpectedSha256 rejected and partial file deleted
        $dlOut4 = Join-Path $tempRoot 'dl_wronghash.dll'
        $dlErr4 = ''
        try { Invoke-DownloadFile -Url "$dlBaseUrl/good" -DestinationPath $dlOut4 -ExpectedSha256 $dlWrongHash } catch { $dlErr4 = $_.Exception.Message }
        Assert-True ($dlErr4 -match 'checksum') '42d: Wrong ExpectedSha256 is rejected with checksum message'
        Assert-True (-not (Test-Path -LiteralPath $dlOut4)) '42d: File with wrong ExpectedSha256 is deleted'

        # 42e. Install-NomnomMod with wrong catalog hash leaves installed mod untouched and creates no backup
        $dlInstGame = Join-Path $tempRoot 'DlVerifyInstallGame'
        $dlInstModDir = Join-Path $dlInstGame 'BepInEx\plugins\DlVerifyMod'
        New-Item -ItemType Directory -Path $dlInstModDir -Force | Out-Null
        Write-Utf8NoBom -Path (Join-Path $dlInstModDir 'DlVerifyMod.dll') -Content 'original-installed-bytes'
        $dlBadRec = [pscustomobject]@{
            Id = 'DlVerifyMod'; DisplayName = 'DlVerifyMod'; Type = 'plugin'; Extends = $null
            LatestStable = [pscustomobject]@{
                fileName = 'DlVerifyMod.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'
                downloadUrl = "$dlBaseUrl/good"; hash = $dlWrongHash
            }
            LatestAny = $null
        }
        $dlInstErr = ''
        try { Install-NomnomMod -NomnomRecord $dlBadRec -GameDir $dlInstGame -SkipProcessCheck | Out-Null } catch { $dlInstErr = $_.Exception.Message }
        Assert-True ($dlInstErr -match 'checksum') '42e: Install-NomnomMod rejects mismatched catalog hash'
        Assert-Equal 'original-installed-bytes' ([System.IO.File]::ReadAllText((Join-Path $dlInstModDir 'DlVerifyMod.dll'))) '42e: Installed mod untouched after failed hash check'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:BackupsDir 'DlVerifyMod'))) '42e: No backup created when download verification fails'

        # 42f. Correct ExpectedSize and ExpectedSha256 (uppercase) accepted
        $dlOut5 = Join-Path $tempRoot 'dl_good.dll'
        Invoke-DownloadFile -Url "$dlBaseUrl/good" -DestinationPath $dlOut5 -ExpectedSize $dlPayloadBytes.Length -ExpectedSha256 ($dlGoodHash.ToUpperInvariant())
        Assert-True (Test-Path -LiteralPath $dlOut5 -PathType Leaf) '42f: Correct size and uppercase sha256 hash accepted'

        # 42g. No Content-Length header accepted
        $dlOut6 = Join-Path $tempRoot 'dl_nocl.dll'
        Invoke-DownloadFile -Url "$dlBaseUrl/no-cl" -DestinationPath $dlOut6
        Assert-True ((Test-Path -LiteralPath $dlOut6 -PathType Leaf) -and (Get-Item -LiteralPath $dlOut6).Length -eq $dlPayloadBytes.Length) '42g: Download with no Content-Length accepted'

        # 42h. Missing or malformed ExpectedSha256 treated as unknown and accepted
        $dlOut7 = Join-Path $tempRoot 'dl_malformedhash.dll'
        Invoke-DownloadFile -Url "$dlBaseUrl/good" -DestinationPath $dlOut7 -ExpectedSha256 'sha256:not-64-hex'
        Assert-True (Test-Path -LiteralPath $dlOut7 -PathType Leaf) '42h: Malformed ExpectedSha256 treated as unknown and accepted'
        $dlOut8 = Join-Path $tempRoot 'dl_emptyhash.dll'
        Invoke-DownloadFile -Url "$dlBaseUrl/good" -DestinationPath $dlOut8 -ExpectedSha256 ''
        Assert-True (Test-Path -LiteralPath $dlOut8 -PathType Leaf) '42h: Missing ExpectedSha256 treated as unknown and accepted'
    } finally {
        try { $dlListener.Stop() } catch { }
        try { $dlPs.EndInvoke($dlAsync) | Out-Null } catch { }
        try { $dlPs.Dispose() } catch { }
    }

    Write-Host '43. Safety Fix 5: Atomic Write-Utf8NoBom & damaged config/state/secrets recovery' -ForegroundColor Cyan
    $sf5Dir = Join-Path $tempRoot 'SafetyFix5Recovery'
    New-Item -ItemType Directory -Path $sf5Dir -Force | Out-Null
    $sf5OrigCfg = $script:ConfigPath
    $sf5OrigLocal = $script:LocalDir
    $sf5OrigState = $script:StatePath
    $sf5OrigSecrets = $script:SecretsPath
    $sf5OrigLogs = $script:LogsDir
    try {
        $script:ConfigPath = Join-Path $sf5Dir 'config.json'
        $script:LocalDir = Join-Path $sf5Dir 'local'
        $script:StatePath = Join-Path $script:LocalDir 'state.json'
        $script:SecretsPath = Join-Path $script:LocalDir 'secrets.json'
        $script:LogsDir = Join-Path $script:LocalDir 'logs'
        Ensure-LocalDirs

        # 43a. Atomic Write-Utf8NoBom: failed save leaves old file intact and leaves no .tmp file behind
        $sf5AtomFile = Join-Path $sf5Dir 'atomic_test.json'
        Write-Utf8NoBom -Path $sf5AtomFile -Content '{"original":true}'
        $sf5Lock = [System.IO.File]::Open($sf5AtomFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $sf5AtomErr = ''
        try {
            Write-Utf8NoBom -Path $sf5AtomFile -Content '{"new":true}'
        } catch { $sf5AtomErr = $_.Exception.Message } finally { $sf5Lock.Dispose() }
        Assert-True (-not [string]::IsNullOrWhiteSpace($sf5AtomErr)) '43a: Write-Utf8NoBom throws when target is locked'
        Assert-Equal '{"original":true}' ([System.IO.File]::ReadAllText($sf5AtomFile)) '43a: Failed atomic save leaves old file intact'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $sf5Dir -Filter '*.tmp' -Force).Count '43a: Failed atomic save leaves no temporary file behind'

        # 43b. Good config saved -> creates local\config.last-good.json; cut-off, empty, and wrong-shape config.json restore good copy
        $goodCfg = Get-DefaultConfig
        $goodCfg.maxBackupsPerMod = 7
        $goodCfg.pinnedMods = @('KeepMePin')
        Save-Config -Config $goodCfg
        $lastGoodPath = Join-Path $script:LocalDir 'config.last-good.json'
        Assert-True (Test-Path -LiteralPath $lastGoodPath -PathType Leaf) '43b: Save-Config writes local\config.last-good.json'

        foreach ($badCase in @(
            @{ Name = 'cut-off'; Content = '{"maxBackupsPerMod": 7, "pinnedMods": [' },
            @{ Name = 'empty'; Content = '   ' },
            @{ Name = 'wrong-shape'; Content = '[1, 2, 3]' }
        )) {
            [System.IO.File]::WriteAllText($script:ConfigPath, $badCase.Content, (New-Object System.Text.UTF8Encoding($false)))
            $recovered = Load-Config
            Assert-Equal 7 $recovered.maxBackupsPerMod "43b ($($badCase.Name)): Restored maxBackupsPerMod=7 from last-good copy"
            Assert-True (@($recovered.pinnedMods) -contains 'KeepMePin') "43b ($($badCase.Name)): Restored pinnedMods from last-good copy"
            $notices = @(Pop-RecoveryNotices)
            Assert-True ($notices.Count -ge 1 -and ($notices[0] -match 'last good copy was restored')) "43b ($($badCase.Name)): Emits plain-English restored notice once"
            Assert-Equal 0 @(Pop-RecoveryNotices).Count "43b ($($badCase.Name)): Notice does not repeat after popping"
        }
        $damagedDir = Join-Path $script:LocalDir 'damaged'
        Assert-True (@(Get-ChildItem -LiteralPath $damagedDir -Filter 'config.json*' -File).Count -ge 3) '43b: Damaged config files preserved in local\damaged\'

        # 43c. Damaged config.json with NO good copy -> defaults used, last-good NOT created with fallback defaults
        Remove-Item -LiteralPath $lastGoodPath -Force
        [System.IO.File]::WriteAllText($script:ConfigPath, '{broken json', (New-Object System.Text.UTF8Encoding($false)))
        $fallbackCfg = Load-Config
        Assert-Equal 3 $fallbackCfg.maxBackupsPerMod '43c: Falls back to default maxBackupsPerMod=3 when no good copy exists'
        Assert-True (-not (Test-Path -LiteralPath $lastGoodPath)) '43c: Does NOT overwrite/create config.last-good.json with fallback defaults'
        $fbNotices = @(Pop-RecoveryNotices)
        Assert-True ($fbNotices.Count -ge 1 -and ($fbNotices[0] -match 'no good copy')) '43c: Emits no-good-copy notice once'

        # 43d. Locked config.json is NOT treated as damaged and is NOT replaced
        Save-Config -Config $goodCfg
        $cfgLock = [System.IO.File]::Open($script:ConfigPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $cfgLockErr = ''
        $dmgBefore = @(Get-ChildItem -LiteralPath $damagedDir -Filter 'config.json*' -File).Count
        try {
            Load-Config | Out-Null
        } catch { $cfgLockErr = $_.Exception.Message } finally { $cfgLock.Dispose() }
        Assert-True (-not [string]::IsNullOrWhiteSpace($cfgLockErr)) '43d: Locked config.json throws read error instead of resetting'
        Assert-Equal $dmgBefore @(Get-ChildItem -LiteralPath $damagedDir -Filter 'config.json*' -File).Count '43d: Locked config.json is NOT moved to local\damaged\'
        Assert-True (([System.IO.File]::ReadAllText($script:ConfigPath)) -match 'KeepMePin') '43d: Locked config.json stays intact'

        # 43e. Cut-off state.json -> moved to local\damaged\, empty cache returned
        [System.IO.File]::WriteAllText($script:StatePath, '{"httpCache": {"broken', (New-Object System.Text.UTF8Encoding($false)))
        $stRec = Load-State
        Assert-True ($null -ne $stRec -and $stRec.httpCache.Count -eq 0) '43e: Damaged state.json recovers with empty cache'
        Assert-True (@(Get-ChildItem -LiteralPath $damagedDir -Filter 'state.json*' -File).Count -ge 1) '43e: Damaged state.json moved to local\damaged\'
        Pop-RecoveryNotices | Out-Null

        # 43f. Cut-off made-up secrets.json -> moved to local\damaged\, returns null, NEVER leaks secret text
        $secretSentinel = 'FAKE_SECRET_SENTINEL_998877'
        [System.IO.File]::WriteAllText($script:SecretsPath, "{`"githubToken`":`"$secretSentinel`", broken", (New-Object System.Text.UTF8Encoding($false)))
        $prevEnvTok = $env:GITHUB_TOKEN
        $env:GITHUB_TOKEN = $null
        try {
            $tokVal = Get-GitHubToken
            Assert-True ($null -eq $tokVal) '43f: Damaged secrets.json returns null token'
            Assert-True (@(Get-ChildItem -LiteralPath $damagedDir -Filter 'secrets.json*' -File).Count -ge 1) '43f: Damaged secrets.json moved to local\damaged\'
            $secNotices = (@(Pop-RecoveryNotices) -join ' ')
            Assert-True ($secNotices -notlike "*$secretSentinel*") '43f: Secret text never appears in recovery notices'
            $logBlob = (@(Get-ChildItem -LiteralPath $script:LogsDir -File -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n")
            Assert-True ($logBlob -notlike "*$secretSentinel*") '43f: Secret text never appears in log files'
        } finally {
            $env:GITHUB_TOKEN = $prevEnvTok
        }
    } finally {
        $script:ConfigPath = $sf5OrigCfg
        $script:LocalDir = $sf5OrigLocal
        $script:StatePath = $sf5OrigState
        $script:SecretsPath = $sf5OrigSecrets
        $script:LogsDir = $sf5OrigLogs
    }

    Write-Host '44. Safety Fix 6: Disabled-aware NOMM handoff & rollback on failure (simple move + merge + conflict)' -ForegroundColor Cyan
    $sf6Game = Join-Path $tempRoot 'SafetyFix6HandoffGame'
    $sf6Plugins = Join-Path $sf6Game 'BepInEx\plugins'
    $sf6Addons = Join-Path $sf6Plugins "$script:BlueprinterId\addons"
    $sf6Disabled = Join-Path $sf6Game 'BepInEx\disabledPlugins'
    New-Item -ItemType Directory -Path $sf6Plugins, $sf6Addons, $sf6Disabled -Force | Out-Null

    # 44a. Disabled plugin (no upgrade) stays in disabledPlugins
    $dPlugOld = Join-Path $sf6Disabled 'gh-dis-plug'
    New-Item -ItemType Directory -Path $dPlugOld -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $dPlugOld 'DisPlug.dll') -Content 'dis-plug-v2'
    $dPlugCfg = Get-DefaultConfig
    $dPlugEntry = [pscustomobject]@{ name = 'gh-dis-plug'; repo = 'o/displug'; type = 'plugin'; installedVersion = '2.0.0' }
    $dPlugCfg.githubMods = @($dPlugEntry)
    $dPlugMod = [pscustomobject]@{ Id = 'gh-dis-plug'; FolderPath = $dPlugOld; Location = 'disabled'; Type = 'plugin'; Source = 'GitHub'; Version = '2.0.0'; FileName = 'DisPlug.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $dPlugEntry; RepoKey = 'o/displug' }
    $dPlugRec = [pscustomobject]@{ Id = 'com.o.displug'; DisplayName = 'DisPlug'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '1.0.0'; fileName = 'DisPlug.dll'; downloadUrl = 'http://127.0.0.1:1/x.dll'; category = 'release' }; LatestAny = $null }
    $dPlugRes = Invoke-NommHandoff -GitHubMod $dPlugMod -NomnomRecord $dPlugRec -GameDir $sf6Game -Config $dPlugCfg -SkipProcessCheck
    Assert-True (Test-Path -LiteralPath (Join-Path $sf6Disabled 'com.o.displug\meta.json') -PathType Leaf) '44a: Disabled plugin (no upgrade) stays in disabledPlugins\com.o.displug'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf6Plugins 'com.o.displug'))) '44a: Nothing appears in enabled plugins folder'
    Assert-True ([bool](Get-ObjectProperty -Object $dPlugRes -Name 'KeptDisabled' -Default $false)) '44a: Result marks KeptDisabled=true'

    # 44b. Disabled addon (with upgrade) stays in disabledPlugins
    $dAddonOld = Join-Path $sf6Disabled 'gh-dis-addon'
    New-Item -ItemType Directory -Path $dAddonOld -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $dAddonOld 'Jet.nobp') -Content 'old-nobp'
    $dAddonNewFile = Join-Path $tempRoot 'sf6_jet_v2.nobp'
    Write-Utf8NoBom -Path $dAddonNewFile -Content 'new-nobp-v2'
    $dAddonCfg = Get-DefaultConfig
    $dAddonEntry = [pscustomobject]@{ name = 'gh-dis-addon'; repo = 'o/disaddon'; type = 'addon'; installedVersion = '1.0.0' }
    $dAddonCfg.githubMods = @($dAddonEntry)
    $dAddonMod = [pscustomobject]@{ Id = 'gh-dis-addon'; FolderPath = $dAddonOld; Location = 'disabled'; Type = 'addon'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'Jet.nobp'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $dAddonEntry; RepoKey = 'o/disaddon' }
    $dAddonRec = [pscustomobject]@{ Id = 'com.o.disaddon'; DisplayName = 'DisAddon'; Type = 'addon'; Extends = [pscustomobject]@{ id = $script:BlueprinterId }; LatestStable = [pscustomobject]@{ version = '2.0.0'; fileName = 'Jet.nobp'; downloadUrl = 'http://127.0.0.1:1/Jet.nobp'; category = 'release' }; LatestAny = $null }
    $dAddonRes = Invoke-NommHandoff -GitHubMod $dAddonMod -NomnomRecord $dAddonRec -GameDir $sf6Game -Config $dAddonCfg -DownloadOverridePath $dAddonNewFile -SkipProcessCheck
    Assert-True (Test-Path -LiteralPath (Join-Path $sf6Disabled 'com.o.disaddon\meta.json') -PathType Leaf) '44b: Disabled addon (with upgrade) stays in disabledPlugins\com.o.disaddon'
    Assert-Equal 'new-nobp-v2' ([System.IO.File]::ReadAllText((Join-Path $sf6Disabled 'com.o.disaddon\Jet.nobp'))) '44b: Disabled addon upgraded in place inside disabledPlugins'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf6Addons 'com.o.disaddon'))) '44b: Nothing appears in enabled addons folder'
    Assert-True ([bool](Get-ObjectProperty -Object $dAddonRes -Name 'KeptDisabled' -Default $false)) '44b: Addon result marks KeptDisabled=true'

    # 44c. Download fails -> folder, maps, .cfg, and githubMods untouched
    $dlFailOld = Join-Path $sf6Plugins 'gh-dlfail'
    New-Item -ItemType Directory -Path (Join-Path $dlFailOld 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $dlFailOld 'DlFail.dll') -Content 'orig-dll'
    Write-Utf8NoBom -Path (Join-Path $dlFailOld 'user.cfg') -Content 'cfg=keep'
    Write-Utf8NoBom -Path (Join-Path $dlFailOld 'maps\m.nomapz') -Content 'map=keep'
    $dlFailCfg = Get-DefaultConfig
    $dlFailEntry = [pscustomobject]@{ name = 'gh-dlfail'; repo = 'o/dlfail'; type = 'plugin'; installedVersion = '1.0.0' }
    $dlFailCfg.githubMods = @($dlFailEntry)
    $dlFailMod = [pscustomobject]@{ Id = 'gh-dlfail'; FolderPath = $dlFailOld; Location = 'enabled-plugin'; Type = 'plugin'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'DlFail.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $dlFailEntry; RepoKey = 'o/dlfail' }
    $dlFailRec = [pscustomobject]@{ Id = 'com.o.dlfail'; DisplayName = 'DlFail'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '2.0.0'; fileName = 'DlFail.dll'; downloadUrl = 'http://127.0.0.1:1/unreachable.dll'; category = 'release' }; LatestAny = $null }
    $dlFailErr = ''
    try { Invoke-NommHandoff -GitHubMod $dlFailMod -NomnomRecord $dlFailRec -GameDir $sf6Game -Config $dlFailCfg -SkipProcessCheck | Out-Null } catch { $dlFailErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($dlFailErr)) '44c: Failed download throws'
    Assert-True (Test-Path -LiteralPath (Join-Path $dlFailOld 'DlFail.dll') -PathType Leaf) '44c: Original GitHub folder still intact after failed download'
    Assert-Equal 'cfg=keep' ([System.IO.File]::ReadAllText((Join-Path $dlFailOld 'user.cfg'))) '44c: .cfg intact after failed download'
    Assert-Equal 'map=keep' ([System.IO.File]::ReadAllText((Join-Path $dlFailOld 'maps\m.nomapz'))) '44c: map intact after failed download'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf6Plugins 'com.o.dlfail'))) '44c: Official target folder was not created'
    Assert-Equal 1 @($dlFailCfg.githubMods).Count '44c: githubMods entry unchanged after failed download'

    # 44d. Simple move fails during install (corrupt zip) -> folder, maps, .cfg, and githubMods put back exactly as before
    $corruptZip = Join-Path $tempRoot 'sf6_corrupt.zip'
    Write-Utf8NoBom -Path $corruptZip -Content 'not-a-valid-zip-file'
    $smOld = Join-Path $sf6Plugins 'gh-simplefail'
    New-Item -ItemType Directory -Path (Join-Path $smOld 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $smOld 'Simple.dll') -Content 'simple-orig'
    Write-Utf8NoBom -Path (Join-Path $smOld 'simple.cfg') -Content 'simple=cfg'
    Write-Utf8NoBom -Path (Join-Path $smOld 'maps\s.nomapz') -Content 'simple=map'
    $smCfg = Get-DefaultConfig
    $smEntry = [pscustomobject]@{ name = 'gh-simplefail'; repo = 'o/simplefail'; type = 'plugin'; installedVersion = '1.0.0' }
    $smCfg.githubMods = @($smEntry)
    $smMod = [pscustomobject]@{ Id = 'gh-simplefail'; FolderPath = $smOld; Location = 'enabled-plugin'; Type = 'plugin'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'Simple.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $smEntry; RepoKey = 'o/simplefail' }
    $smRec = [pscustomobject]@{ Id = 'com.o.simplefail'; DisplayName = 'SimpleFail'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '2.0.0'; fileName = 'Simple.zip'; downloadUrl = 'http://127.0.0.1:1/Simple.zip'; category = 'release' }; LatestAny = $null }
    $smErr = ''
    try { Invoke-NommHandoff -GitHubMod $smMod -NomnomRecord $smRec -GameDir $sf6Game -Config $smCfg -DownloadOverridePath $corruptZip -SkipProcessCheck | Out-Null } catch { $smErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($smErr)) '44d: Simple move install failure throws'
    Assert-Equal 'simple-orig' ([System.IO.File]::ReadAllText((Join-Path $smOld 'Simple.dll'))) '44d: Simple move failure restores original DLL in original folder'
    Assert-Equal 'simple=cfg' ([System.IO.File]::ReadAllText((Join-Path $smOld 'simple.cfg'))) '44d: Simple move failure preserves .cfg'
    Assert-Equal 'simple=map' ([System.IO.File]::ReadAllText((Join-Path $smOld 'maps\s.nomapz'))) '44d: Simple move failure preserves map'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf6Plugins 'com.o.simplefail'))) '44d: Target folder removed on simple move rollback'
    Assert-Equal 1 @($smCfg.githubMods).Count '44d: githubMods unchanged on simple move failure'

    # 44e. Merge fails during install (corrupt zip) -> BOTH folders (including maps and .cfg) and githubMods unchanged
    $mgOld = Join-Path $sf6Plugins 'gh-mergefail'
    $mgTarget = Join-Path $sf6Plugins 'com.o.mergefail'
    New-Item -ItemType Directory -Path (Join-Path $mgOld 'maps'), (Join-Path $mgTarget 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $mgOld 'GhMerge.dll') -Content 'gh-merge-dll'
    Write-Utf8NoBom -Path (Join-Path $mgOld 'gh.cfg') -Content 'gh-cfg'
    Write-Utf8NoBom -Path (Join-Path $mgOld 'maps\gh.nomapz') -Content 'gh-map'
    Write-Utf8NoBom -Path (Join-Path $mgTarget 'OffMerge.dll') -Content 'off-merge-dll'
    Write-Utf8NoBom -Path (Join-Path $mgTarget 'off.cfg') -Content 'off-cfg'
    Write-Utf8NoBom -Path (Join-Path $mgTarget 'maps\off.nomapz') -Content 'off-map'
    $mgCfg = Get-DefaultConfig
    $mgEntry = [pscustomobject]@{ name = 'gh-mergefail'; repo = 'o/mergefail'; type = 'plugin'; installedVersion = '1.0.0' }
    $mgCfg.githubMods = @($mgEntry)
    $mgMod = [pscustomobject]@{ Id = 'gh-mergefail'; FolderPath = $mgOld; Location = 'enabled-plugin'; Type = 'plugin'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'GhMerge.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $mgEntry; RepoKey = 'o/mergefail' }
    $mgRec = [pscustomobject]@{ Id = 'com.o.mergefail'; DisplayName = 'MergeFail'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '2.0.0'; fileName = 'Merge.zip'; downloadUrl = 'http://127.0.0.1:1/Merge.zip'; category = 'release' }; LatestAny = $null }
    $mgErr = ''
    try { Invoke-NommHandoff -GitHubMod $mgMod -NomnomRecord $mgRec -GameDir $sf6Game -Config $mgCfg -DownloadOverridePath $corruptZip -SkipProcessCheck | Out-Null } catch { $mgErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($mgErr)) '44e: Merge install failure throws'
    Assert-Equal 'gh-merge-dll' ([System.IO.File]::ReadAllText((Join-Path $mgOld 'GhMerge.dll'))) '44e: Old GitHub folder DLL untouched after failed merge'
    Assert-Equal 'gh-cfg' ([System.IO.File]::ReadAllText((Join-Path $mgOld 'gh.cfg'))) '44e: Old GitHub folder .cfg untouched after failed merge'
    Assert-Equal 'gh-map' ([System.IO.File]::ReadAllText((Join-Path $mgOld 'maps\gh.nomapz'))) '44e: Old GitHub folder map untouched after failed merge'
    Assert-Equal 'off-merge-dll' ([System.IO.File]::ReadAllText((Join-Path $mgTarget 'OffMerge.dll'))) '44e: Existing official folder DLL restored after failed merge'
    Assert-Equal 'off-cfg' ([System.IO.File]::ReadAllText((Join-Path $mgTarget 'off.cfg'))) '44e: Existing official folder .cfg preserved after failed merge'
    Assert-Equal 'off-map' ([System.IO.File]::ReadAllText((Join-Path $mgTarget 'maps\off.nomapz'))) '44e: Existing official folder map preserved after failed merge'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $mgTarget 'gh.cfg'))) '44e: Merged-in gh.cfg removed from official folder on rollback'
    Assert-Equal 1 @($mgCfg.githubMods).Count '44e: githubMods unchanged after failed merge'

    # 44f. Same mod in both states (disabled GitHub mod + enabled official mod) -> stopped with nothing changed
    $cfOld = Join-Path $sf6Disabled 'gh-conflict'
    $cfOther = Join-Path $sf6Plugins 'com.o.conflict'
    New-Item -ItemType Directory -Path $cfOld, $cfOther -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $cfOld 'Conflict.dll') -Content 'disabled-copy'
    Write-Utf8NoBom -Path (Join-Path $cfOther 'Conflict.dll') -Content 'enabled-copy'
    $cfCfg = Get-DefaultConfig
    $cfEntry = [pscustomobject]@{ name = 'gh-conflict'; repo = 'o/conflict'; type = 'plugin'; installedVersion = '1.0.0' }
    $cfCfg.githubMods = @($cfEntry)
    $cfMod = [pscustomobject]@{ Id = 'gh-conflict'; FolderPath = $cfOld; Location = 'disabled'; Type = 'plugin'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'Conflict.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $cfEntry; RepoKey = 'o/conflict' }
    $cfRec = [pscustomobject]@{ Id = 'com.o.conflict'; DisplayName = 'Conflict'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '1.0.0'; fileName = 'Conflict.dll'; downloadUrl = 'http://127.0.0.1:1/c.dll'; category = 'release' }; LatestAny = $null }
    $cfErr = ''
    try { Invoke-NommHandoff -GitHubMod $cfMod -NomnomRecord $cfRec -GameDir $sf6Game -Config $cfCfg -SkipProcessCheck | Out-Null } catch { $cfErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($cfErr)) '44f: Same mod in both states is blocked'
    Assert-True (Test-Path -LiteralPath (Join-Path $cfOld 'Conflict.dll') -PathType Leaf) '44f: Disabled GitHub copy untouched'
    Assert-True (Test-Path -LiteralPath (Join-Path $cfOther 'Conflict.dll') -PathType Leaf) '44f: Enabled official copy untouched'
    Assert-Equal 1 @($cfCfg.githubMods).Count '44f: githubMods unchanged on state conflict'

    Write-Host '45. Safety Fix 7: Disabled-copy guard blocks duplicate install before download (and mod pack still enables)' -ForegroundColor Cyan
    $sf7Game = Join-Path $tempRoot 'SafetyFix7DisabledGuardGame'
    $sf7Plugins = Join-Path $sf7Game 'BepInEx\plugins'
    $sf7Addons = Join-Path $sf7Plugins "$script:BlueprinterId\addons"
    $sf7Disabled = Join-Path $sf7Game 'BepInEx\disabledPlugins'
    New-Item -ItemType Directory -Path $sf7Plugins, $sf7Addons, $sf7Disabled -Force | Out-Null

    # Seed 3 disabled mods: (a) by folder name, (b) by meta.json id, (c) by tracked GitHub repo
    $disByName = Join-Path $sf7Disabled 'DisByFolderMod'
    $disByMeta = Join-Path $sf7Disabled 'SomeCustomFolderName'
    $disByRepo = Join-Path $sf7Disabled 'MyCustomGhDir'
    New-Item -ItemType Directory -Path $disByName, $disByMeta, $disByRepo -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $disByName 'DisByFolderMod.dll') -Content 'dis-a'
    Write-Utf8NoBom -Path (Join-Path $disByMeta 'DisByMeta.dll') -Content 'dis-b'
    Write-Utf8NoBom -Path (Join-Path $disByMeta 'meta.json') -Content '{"id":"com.test.disbymeta","artifact":{"version":"1.0.0","type":"plugin"}}'
    Write-Utf8NoBom -Path (Join-Path $disByRepo 'RepoMod.dll') -Content 'dis-c'

    $sf7CfgOff = Get-DefaultConfig
    $sf7CfgOff.includeDisabledPlugins = $false
    $sf7CfgOff.githubMods = @([pscustomobject]@{ name = 'MyCustomGhDir'; repo = 'author/repomod'; type = 'plugin'; installedVersion = '1.0.0' })
    $sf7CfgOn = Get-DefaultConfig
    $sf7CfgOn.includeDisabledPlugins = $true
    $sf7CfgOn.githubMods = @([pscustomobject]@{ name = 'MyCustomGhDir'; repo = 'author/repomod'; type = 'plugin'; installedVersion = '1.0.0' })

    # Spin up a tiny loopback counter server to prove ZERO downloads occur when blocked
    $sf7Hits = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
    $sf7Listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $sf7Listener.Start()
    $sf7Port = ([System.Net.IPEndPoint]$sf7Listener.LocalEndpoint).Port
    $sf7Url = "http://127.0.0.1:$sf7Port/mod.dll"
    $sf7Ps = [powershell]::Create()
    $sf7Ps.AddScript({
        param($listener, $hits)
        while ($true) {
            try { $c = $listener.AcceptTcpClient() } catch { break }
            try {
                $hits.Add('hit')
                $s = $c.GetStream()
                $b = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 4`r`nConnection: close`r`n`r`nDATA")
                $s.Write($b, 0, $b.Length); $s.Flush()
            } catch { } finally { try { $c.Close() } catch { } }
        }
    }).AddArgument($sf7Listener).AddArgument($sf7Hits) | Out-Null
    $sf7Async = $sf7Ps.BeginInvoke()

    try {
        foreach ($cfgCase in @(
            @{ Label = 'IncludeDisabled=false'; Cfg = $sf7CfgOff },
            @{ Label = 'IncludeDisabled=true';  Cfg = $sf7CfgOn }
        )) {
            # 45a. Match by folder name
            $recName = [pscustomobject]@{ Id = 'DisByFolderMod'; DisplayName = 'DisByFolderMod'; Type = 'plugin'; Extends = $null; RepoKey = ''; LatestStable = [pscustomobject]@{ fileName = 'DisByFolderMod.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'; downloadUrl = $sf7Url }; LatestAny = $null }
            $errA = ''
            try { Install-NomnomMod -NomnomRecord $recName -GameDir $sf7Game -Config $cfgCase.Cfg -SkipProcessCheck | Out-Null } catch { $errA = $_.Exception.Message }
            Assert-True ($errA -match 'already installed but disabled\. Enable it, then update it\.') "45a ($($cfgCase.Label)): Folder-name match blocked with exact message"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf7Plugins 'DisByFolderMod'))) "45a ($($cfgCase.Label)): No second copy created in plugins"

            # 45b. Match by meta.json id
            $recMeta = [pscustomobject]@{ Id = 'com.test.disbymeta'; DisplayName = 'DisByMeta'; Type = 'plugin'; Extends = $null; RepoKey = ''; LatestStable = [pscustomobject]@{ fileName = 'DisByMeta.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'; downloadUrl = $sf7Url }; LatestAny = $null }
            $errB = ''
            try { Install-NomnomMod -NomnomRecord $recMeta -GameDir $sf7Game -Config $cfgCase.Cfg -SkipProcessCheck | Out-Null } catch { $errB = $_.Exception.Message }
            Assert-True ($errB -match 'already installed but disabled\. Enable it, then update it\.') "45b ($($cfgCase.Label)): meta.json id match blocked with exact message"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf7Plugins 'com.test.disbymeta'))) "45b ($($cfgCase.Label)): No second copy created in plugins"

            # 45c. Match by tracked GitHub repo (even when modId differs from folder name)
            $recRepo = [pscustomobject]@{ Id = 'com.author.repomod'; DisplayName = 'RepoMod'; Type = 'plugin'; Extends = $null; RepoKey = 'author/repomod'; LatestStable = [pscustomobject]@{ fileName = 'RepoMod.dll'; version = '2.0.0'; category = 'release'; type = 'plugin'; downloadUrl = $sf7Url }; LatestAny = $null }
            $errC = ''
            try { Install-NomnomMod -NomnomRecord $recRepo -GameDir $sf7Game -Config $cfgCase.Cfg -SkipProcessCheck | Out-Null } catch { $errC = $_.Exception.Message }
            Assert-True ($errC -match 'already installed but disabled\. Enable it, then update it\.') "45c ($($cfgCase.Label)): GitHub repo match blocked with exact message"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $sf7Plugins 'com.author.repomod'))) "45c ($($cfgCase.Label)): No second copy created in plugins"
        }
        Assert-Equal 0 $sf7Hits.Count '45: Zero download requests made when disabled copy exists'
    } finally {
        try { $sf7Listener.Stop() } catch { }
        try { $sf7Ps.EndInvoke($sf7Async) | Out-Null } catch { }
        try { $sf7Ps.Dispose() } catch { }
    }

    # 45d. Mod pack import still enables a disabled mod (behavior preserved)
    $mpDisModDir = Join-Path $sf7Disabled 'PackEnableMod'
    New-Item -ItemType Directory -Path $mpDisModDir -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $mpDisModDir 'PackEnableMod.dll') -Content 'v1-bytes'
    Write-Utf8NoBom -Path (Join-Path $mpDisModDir 'meta.json') -Content '{"id":"PackEnableMod","artifact":{"fileName":"PackEnableMod.dll","version":"1.0.0","category":"release","type":"plugin"}}'
    $mpDisPack = [pscustomobject]@{
        schemaVersion = 1
        mods = @([pscustomobject]@{ id = 'PackEnableMod'; displayName = 'PackEnableMod'; source = 'NOMM'; type = 'plugin'; version = '1.0.0'; fileName = 'PackEnableMod.dll'; downloadUrl = 'https://github.com/o/r/releases/download/v1.0.0/PackEnableMod.dll' })
        unmanagedMods = @()
    }
    $mpDisRes = Invoke-ModPackApply -Pack $mpDisPack -GameDir $sf7Game -Config (Get-DefaultConfig) -DisableOthers $false -SkipProcessCheck
    Assert-Equal 0 $mpDisRes.errors.Count '45d: Mod pack import succeeds for disabled mod'
    Assert-True (Test-Path -LiteralPath (Join-Path $sf7Plugins 'PackEnableMod\PackEnableMod.dll') -PathType Leaf) '45d: Mod pack import still enables the disabled mod'
    Assert-True (-not (Test-Path -LiteralPath $mpDisModDir)) '45d: Disabled copy moved to enabled plugins by mod pack import'

    Write-Host '46. Follow-up 1: Multi-mod repo disabled mod does not block sibling mod; single-mod repo still blocks' -ForegroundColor Cyan
    $fu1Game = Join-Path $tempRoot 'FollowUp1MultiRepoGame'
    $fu1Plugins = Join-Path $fu1Game 'BepInEx\plugins'
    $fu1Disabled = Join-Path $fu1Game 'BepInEx\disabledPlugins'
    New-Item -ItemType Directory -Path $fu1Plugins, $fu1Disabled -Force | Out-Null

    # Multi-mod repo: jptecr2314/fs-20-vortex-family hosts 2 catalog mods
    $fu1VortexDis = Join-Path $fu1Disabled 'fs20vortexfamily'
    New-Item -ItemType Directory -Path $fu1VortexDis -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $fu1VortexDis 'Vortex.dll') -Content 'vortex-dis'
    Write-Utf8NoBom -Path (Join-Path $fu1VortexDis 'meta.json') -Content '{"id":"fs20vortexfamily","artifact":{"fileName":"Vortex.dll","version":"1.0.0","category":"release","type":"plugin","downloadUrl":"https://github.com/jptecr2314/fs-20-vortex-family/releases/download/v1.0.0/Vortex.dll"}}'

    # Single-mod repo: singleowner/singlerepo hosts 1 catalog mod, disabled copy has different id/folder
    $fu1SingleDis = Join-Path $fu1Disabled 'OldSingleFolder'
    New-Item -ItemType Directory -Path $fu1SingleDis -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $fu1SingleDis 'Single.dll') -Content 'single-dis'
    Write-Utf8NoBom -Path (Join-Path $fu1SingleDis 'meta.json') -Content '{"id":"OldSingleId","artifact":{"fileName":"Single.dll","version":"1.0.0","category":"release","type":"plugin","downloadUrl":"https://github.com/singleowner/singlerepo/releases/download/v1.0.0/Single.dll"}}'

    $fu1Manifest = @(
        [pscustomobject]@{
            id = 'fs20vortexfamily'; displayName = 'FS-20 Vortex Family'; githubOwner = 'jptecr2314'; githubRepoName = 'fs-20-vortex-family'
            artifacts = @([pscustomobject]@{ fileName = 'Vortex.dll'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://github.com/jptecr2314/fs-20-vortex-family/releases/download/v1.0.0/Vortex.dll' })
        },
        [pscustomobject]@{
            id = 'br.japensou.nuclearoption.vortexctol'; displayName = 'Vortex CTOL'; githubOwner = 'jptecr2314'; githubRepoName = 'fs-20-vortex-family'
            artifacts = @([pscustomobject]@{ fileName = 'VortexCtol.dll'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://github.com/jptecr2314/fs-20-vortex-family/releases/download/v1.0.0/VortexCtol.dll' })
        },
        [pscustomobject]@{
            id = 'com.single.mod'; displayName = 'Single Mod'; githubOwner = 'singleowner'; githubRepoName = 'singlerepo'
            artifacts = @([pscustomobject]@{ fileName = 'Single.dll'; version = '1.0.0'; category = 'release'; type = 'plugin'; downloadUrl = 'https://github.com/singleowner/singlerepo/releases/download/v1.0.0/Single.dll' })
        }
    )
    $fu1Idx = Build-NomnomIndex -ManifestArray $fu1Manifest
    $fu1SiblingFile = Join-Path $tempRoot 'fu1_vortexctol.dll'
    Write-Utf8NoBom -Path $fu1SiblingFile -Content 'vortex-ctol-bytes'

    # 46a. Sibling mod in multi-mod repo installs cleanly even though fs20vortexfamily is disabled
    $fu1SibRec = $fu1Idx.ById['br.japensou.nuclearoption.vortexctol']
    $fu1SibErr = ''
    try {
        Install-NomnomMod -NomnomRecord $fu1SibRec -GameDir $fu1Game -DownloadOverridePath $fu1SiblingFile -NomnomIndex $fu1Idx -SkipProcessCheck | Out-Null
    } catch { $fu1SibErr = $_.Exception.Message }
    Assert-Equal '' $fu1SibErr '46a: Sibling mod from same multi-mod repo installs without being blocked'
    Assert-True (Test-Path -LiteralPath (Join-Path $fu1Plugins 'br.japensou.nuclearoption.vortexctol\VortexCtol.dll') -PathType Leaf) '46a: Sibling mod DLL installed cleanly'

    # 46b. The disabled mod itself (fs20vortexfamily) is STILL refused and message names fs20vortexfamily
    $fu1DisRec = $fu1Idx.ById['fs20vortexfamily']
    $fu1DisErr = ''
    try {
        Install-NomnomMod -NomnomRecord $fu1DisRec -GameDir $fu1Game -DownloadOverridePath $fu1SiblingFile -NomnomIndex $fu1Idx -SkipProcessCheck | Out-Null
    } catch { $fu1DisErr = $_.Exception.Message }
    Assert-True ($fu1DisErr -match 'fs20vortexfamily is already installed but disabled\. Enable it, then update it\.') '46b: Disabled mod itself is refused and message uses its own name'

    # 46c. Single-mod repo STILL refuses when only meta.json repo matches, and message uses disabled mod's own name (OldSingleId)
    $fu1SingleRec = $fu1Idx.ById['com.single.mod']
    $fu1SingleErr = ''
    try {
        Install-NomnomMod -NomnomRecord $fu1SingleRec -GameDir $fu1Game -DownloadOverridePath $fu1SiblingFile -NomnomIndex $fu1Idx -SkipProcessCheck | Out-Null
    } catch { $fu1SingleErr = $_.Exception.Message }
    Assert-True ($fu1SingleErr -match 'OldSingleId is already installed but disabled\. Enable it, then update it\.') '46c: Single-mod repo still refuses on metaRepo match and names disabled mod OldSingleId'

    Write-Host '47. Follow-up 2: NOMM handoff merge copies file-by-file without nesting maps\maps and preserves conflicting maps' -ForegroundColor Cyan
    $fu2Game = Join-Path $tempRoot 'FollowUp2MergeGame'
    $fu2Plugins = Join-Path $fu2Game 'BepInEx\plugins'
    New-Item -ItemType Directory -Path $fu2Plugins -Force | Out-Null

    # 47a. Successful merge with different maps + conflicting maps (in maps\ and root *.nomapz)
    $fu2Gh = Join-Path $fu2Plugins 'gh-mapmerge'
    $fu2Off = Join-Path $fu2Plugins 'com.o.mapmerge'
    New-Item -ItemType Directory -Path (Join-Path $fu2Gh 'maps'), (Join-Path $fu2Off 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $fu2Gh 'MapMerge.dll') -Content 'gh-dll-v2'
    Write-Utf8NoBom -Path (Join-Path $fu2Gh 'maps\gh_only.nomapz') -Content 'gh-only-map'
    Write-Utf8NoBom -Path (Join-Path $fu2Gh 'maps\shared.nomapz') -Content 'github-shared-bytes'
    Write-Utf8NoBom -Path (Join-Path $fu2Gh 'root.nomapz') -Content 'github-root-bytes'
    Write-Utf8NoBom -Path (Join-Path $fu2Off 'MapMerge.dll') -Content 'off-dll-v1'
    Write-Utf8NoBom -Path (Join-Path $fu2Off 'maps\off_only.nomapz') -Content 'off-only-map'
    Write-Utf8NoBom -Path (Join-Path $fu2Off 'maps\shared.nomapz') -Content 'official-shared-bytes'
    Write-Utf8NoBom -Path (Join-Path $fu2Off 'root.nomapz') -Content 'official-root-bytes'

    $fu2Cfg = Get-DefaultConfig
    $fu2Entry = [pscustomobject]@{ name = 'gh-mapmerge'; repo = 'o/mapmerge'; type = 'plugin'; installedVersion = '2.0.0' }
    $fu2Cfg.githubMods = @($fu2Entry)
    $fu2Mod = [pscustomobject]@{ Id = 'gh-mapmerge'; FolderPath = $fu2Gh; Location = 'enabled-plugin'; Type = 'plugin'; Source = 'GitHub'; Version = '2.0.0'; FileName = 'MapMerge.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $fu2Entry; RepoKey = 'o/mapmerge' }
    $fu2Rec = [pscustomobject]@{ Id = 'com.o.mapmerge'; DisplayName = 'MapMerge'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '1.0.0'; fileName = 'MapMerge.dll'; downloadUrl = 'http://127.0.0.1:1/MapMerge.dll'; category = 'release' }; LatestAny = $null }

    Invoke-NommHandoff -GitHubMod $fu2Mod -NomnomRecord $fu2Rec -GameDir $fu2Game -Config $fu2Cfg -SkipProcessCheck | Out-Null
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fu2Off 'maps\maps'))) '47a: No nested maps\maps subfolder created'
    Assert-Equal 'off-only-map' ([System.IO.File]::ReadAllText((Join-Path $fu2Off 'maps\off_only.nomapz'))) '47a: Official unique map preserved'
    Assert-Equal 'gh-only-map' ([System.IO.File]::ReadAllText((Join-Path $fu2Off 'maps\gh_only.nomapz'))) '47a: GitHub unique map merged into maps\'
    Assert-Equal 'official-shared-bytes' ([System.IO.File]::ReadAllText((Join-Path $fu2Off 'maps\shared.nomapz'))) '47a: Official shared.nomapz kept untouched'
    $fu2ExtraShared = @(Get-ChildItem -LiteralPath (Join-Path $fu2Off 'maps') -File | Where-Object { $_.Name -ne 'off_only.nomapz' -and $_.Name -ne 'gh_only.nomapz' -and $_.Name -ne 'shared.nomapz' })
    Assert-Equal 1 $fu2ExtraShared.Count '47a: Conflicting GitHub map saved beside official map under a new name'
    Assert-Equal 'github-shared-bytes' ([System.IO.File]::ReadAllText($fu2ExtraShared[0].FullName)) '47a: Renamed conflicting map preserves GitHub map bytes'
    Assert-Equal 'official-root-bytes' ([System.IO.File]::ReadAllText((Join-Path $fu2Off 'root.nomapz'))) '47a: Official root.nomapz kept untouched'
    $fu2ExtraRoot = @(Get-ChildItem -LiteralPath $fu2Off -File -Filter '*.nomapz' | Where-Object { $_.Name -ne 'root.nomapz' })
    Assert-Equal 1 $fu2ExtraRoot.Count '47a: Conflicting root *.nomapz saved beside official copy under a new name'
    Assert-Equal 'github-root-bytes' ([System.IO.File]::ReadAllText($fu2ExtraRoot[0].FullName)) '47a: Renamed root *.nomapz preserves GitHub bytes'

    # 47b. Failed merge with conflicting maps restores BOTH folders cleanly (no leftover renamed maps, no maps\maps)
    $fu2CorruptZip = Join-Path $tempRoot 'fu2_corrupt.zip'
    Write-Utf8NoBom -Path $fu2CorruptZip -Content 'corrupt-zip'
    $fu2FailGh = Join-Path $fu2Plugins 'gh-mapfail'
    $fu2FailOff = Join-Path $fu2Plugins 'com.o.mapfail'
    New-Item -ItemType Directory -Path (Join-Path $fu2FailGh 'maps'), (Join-Path $fu2FailOff 'maps') -Force | Out-Null
    Write-Utf8NoBom -Path (Join-Path $fu2FailGh 'MapFail.dll') -Content 'gh-fail-dll'
    Write-Utf8NoBom -Path (Join-Path $fu2FailGh 'maps\gh_only.nomapz') -Content 'gh-only'
    Write-Utf8NoBom -Path (Join-Path $fu2FailGh 'maps\shared.nomapz') -Content 'gh-shared'
    Write-Utf8NoBom -Path (Join-Path $fu2FailOff 'MapFail.dll') -Content 'off-fail-dll'
    Write-Utf8NoBom -Path (Join-Path $fu2FailOff 'maps\shared.nomapz') -Content 'off-shared'

    $fu2FailCfg = Get-DefaultConfig
    $fu2FailEntry = [pscustomobject]@{ name = 'gh-mapfail'; repo = 'o/mapfail'; type = 'plugin'; installedVersion = '1.0.0' }
    $fu2FailCfg.githubMods = @($fu2FailEntry)
    $fu2FailMod = [pscustomobject]@{ Id = 'gh-mapfail'; FolderPath = $fu2FailGh; Location = 'enabled-plugin'; Type = 'plugin'; Source = 'GitHub'; Version = '1.0.0'; FileName = 'MapFail.dll'; DownloadUrl = ''; Category = 'release'; IncludePrereleases = $false; ConfigEntry = $fu2FailEntry; RepoKey = 'o/mapfail' }
    $fu2FailRec = [pscustomobject]@{ Id = 'com.o.mapfail'; DisplayName = 'MapFail'; Type = 'plugin'; Extends = $null; LatestStable = [pscustomobject]@{ version = '2.0.0'; fileName = 'MapFail.zip'; downloadUrl = 'http://127.0.0.1:1/MapFail.zip'; category = 'release' }; LatestAny = $null }

    $fu2FailErr = ''
    try { Invoke-NommHandoff -GitHubMod $fu2FailMod -NomnomRecord $fu2FailRec -GameDir $fu2Game -Config $fu2FailCfg -DownloadOverridePath $fu2CorruptZip -SkipProcessCheck | Out-Null } catch { $fu2FailErr = $_.Exception.Message }
    Assert-True (-not [string]::IsNullOrWhiteSpace($fu2FailErr)) '47b: Failed merge throws'
    Assert-Equal 'off-shared' ([System.IO.File]::ReadAllText((Join-Path $fu2FailOff 'maps\shared.nomapz'))) '47b: Official maps\shared.nomapz intact after failed merge'
    Assert-Equal 1 @(Get-ChildItem -LiteralPath (Join-Path $fu2FailOff 'maps') -File).Count '47b: No extra/renamed maps left in official maps\ after failed merge'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fu2FailOff 'maps\maps'))) '47b: No maps\maps after failed merge'
    Assert-Equal 'gh-shared' ([System.IO.File]::ReadAllText((Join-Path $fu2FailGh 'maps\shared.nomapz'))) '47b: GitHub maps\shared.nomapz intact after failed merge'
    Assert-Equal 'gh-only' ([System.IO.File]::ReadAllText((Join-Path $fu2FailGh 'maps\gh_only.nomapz'))) '47b: GitHub maps\gh_only.nomapz intact after failed merge'

    Write-Host ''
    Write-Host ("=== Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
    if ($failed -gt 0) { exit 1 }
} finally {
    $script:ConfigPath = $origConfigPath
    $script:LocalDir = $origLocalDir
    $script:BackupsDir = $origBackupsDir
    $script:LogsDir = $origLogsDir
    $script:StatePath = $origStatePath
    $script:SecretsPath = $origSecretsPath
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
