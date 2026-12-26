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
    $resA = Invoke-NommHandoff -GitHubMod $scanA.GitHubMods[0] -NomnomRecord $idx.ByRepo['author/mynewmod'][0] -GameDir $mockGame -Config $cfg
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
    $resB = Invoke-NommHandoff -GitHubMod $scanB.GitHubMods[0] -NomnomRecord $idxB.ByRepo['author/upgrademod'][0] -GameDir $mockGame -Config $cfg -DownloadOverridePath $upgradeAsset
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

    Write-Host '13. Remove-InstalledMod (safe uninstall + backup + Blueprinter guard)' -ForegroundColor Cyan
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
    Assert-True ($null -ne $rmRes.BackupPath -and (Test-Path -LiteralPath $rmRes.BackupPath)) 'Uninstall created safety backup first'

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

    # Uninstall loose DLL creates backup and deletes file
    $mLooseDll.FolderPath = $enLoose.FolderPath
    $uninstRes = Remove-InstalledMod -Mod $mLooseDll -GameDir $locGame -Config $locCfg -SkipProcessCheck
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $locPlugins 'LooseLocal.dll'))) 'Uninstalled loose DLL removed from plugins'
    Assert-True ($null -ne $uninstRes.BackupPath -and (Test-Path -LiteralPath (Join-Path $uninstRes.BackupPath 'LooseLocal.dll') -PathType Leaf)) 'Uninstalled loose DLL backed up before removal'

    # Export-ModPack includes enabled local mods in unmanagedMods (and excludes disabled ones)
    $locPack = Export-ModPack -GameDir $locGame -Config $locCfg
    Assert-Equal 3 @($locPack.unmanagedMods).Count 'Export-ModPack lists the 3 currently enabled local mods (MyLocalPlugin, LocalJetAddon, LooseAddon.nobp)'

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
