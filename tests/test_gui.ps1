<#
.SYNOPSIS
    End-to-end local HTTP tests for nomm_gh_gui.ps1 (isolated temp game & data dirs).
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolDir = Split-Path -Parent $scriptDir
$guiScript = Join-Path $toolDir 'nomm_gh_gui.ps1'

$passed = 0
$failed = 0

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

# Pick free port
$tcp = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$tcp.Start()
$port = $tcp.LocalEndpoint.Port
$tcp.Stop()

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gui-tests-" + [guid]::NewGuid().ToString('N'))
$mockGame = Join-Path $tempRoot 'MockGame'
$mockData = Join-Path $tempRoot 'MockData'
$modDir = Join-Path $mockGame 'BepInEx\plugins\TestMod'
New-Item -ItemType Directory -Path $modDir, $mockData -Force | Out-Null

# Create mock mod (pinned so offline status check stays instant and deterministic)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $modDir 'meta.json'), '{"id":"TestMod","artifact":{"fileName":"TestMod.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/testmod/releases/download/v1.0.0/TestMod.dll","downloadURL":null,"hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}', $utf8NoBom)

# Create isolated config with unreachable nomnom URL -> fast fallback + empty cache + TestMod pinned
$cfgJson = @'
{
  "nomnomManifestUrl": "http://127.0.0.1:1/manifest.json",
  "includeDisabledPlugins": true,
  "autoHandoffToNomm": true,
  "maxBackupsPerMod": 3,
  "pinnedMods": ["TestMod", "SampleGhMod"],
  "modOverrides": {},
  "githubMods": [
    {
      "name": "SampleGhMod",
      "repo": "owner/sample",
      "type": "plugin",
      "includePrereleases": false,
      "assetPattern": "*.dll",
      "installedVersion": "0.1.0"
    }
  ]
}
'@
[System.IO.File]::WriteAllText((Join-Path $mockData 'config.json'), $cfgJson, $utf8NoBom)

# Pre-seed local\state.json cache for NOMNOM so /api/status doesn't wait on network
$localDir = Join-Path $mockData 'local'
New-Item -ItemType Directory -Path $localDir -Force | Out-Null
$stateJson = @'
{
  "httpCache": {
    "http://127.0.0.1:1/manifest.json": {
      "etag": "\"mock\"",
      "body": "[{\"id\":\"TestMod\",\"displayName\":\"Test Mod\",\"imageUrl\":\"https://raw.githubusercontent.com/example/testmod/main/preview.png\",\"urls\":[{\"name\":\"info\",\"url\":\"https://github.com/example/testmod/blob/main/README.md\"}],\"githubOwner\":\"example\",\"githubRepoName\":\"testmod\",\"artifacts\":[{\"fileName\":\"TestMod.dll\",\"version\":\"1.0.0\",\"category\":\"release\",\"type\":\"plugin\",\"downloadUrl\":\"https://github.com/example/testmod/releases/download/v1.0.0/TestMod.dll\"}]}]",
      "fetchedAt": "2026-12-20T00:00:00Z"
    }
  }
}
'@
[System.IO.File]::WriteAllText((Join-Path $localDir 'state.json'), $stateJson, $utf8NoBom)

$proc = $null
try {
    Write-Host "Starting GUI server on http://127.0.0.1:$port/..." -ForegroundColor Cyan
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$guiScript`"",
        '-GameDir', "`"$mockGame`"",
        '-ToolDataDir', "`"$mockData`"",
        '-Port', "$port",
        '-NoBrowser'
    ) -PassThru -WindowStyle Hidden

    $baseUrl = "http://127.0.0.1:$port"

    # Wait for server to respond
    $html = $null
    for ($i = 0; $i -lt 30; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing -TimeoutSec 2
            if ($resp.StatusCode -eq 200) {
                $html = $resp.Content
                break
            }
        } catch {
            Start-Sleep -Milliseconds 200
        }
    }
    Assert-True ($null -ne $html) 'GET / returns HTTP 200 HTML'
    $token = ''
    if ($html -match "SESSION_TOKEN = '([0-9a-f]{32})'") {
        $token = $Matches[1]
    }
    Assert-True ($token.Length -eq 32) 'Injected 32-hex session token into ui.html'
    Assert-True ($html -notmatch '__SESSION_TOKEN__') 'Placeholder token completely replaced'
    Assert-True ($html -notmatch '__INITIAL_CONFIG__' -and $html -match '"hasToken"\s*:\s*false') 'Injected initial config JSON with hasToken=false before scan'
    Assert-True ($html -match 'prefers-color-scheme:\s*light') 'Served ui.html includes system light mode media query'
    Assert-True ($html -match 'color-scheme:\s*light\s*dark' -or $html -match 'content="light dark"') 'Served ui.html declares light dark color-scheme'
    Assert-True ($html -match 'id="setThemeSelect"') 'Served ui.html includes theme override selector'
    Assert-True ($html -match 'id="browseViewGrid"' -and $html -match 'id="browseViewList"') 'Served ui.html includes Browse Grid/List toggle'
    Assert-True ($html -match 'id="detailsDialog"') 'Served ui.html includes Mod Details modal'
    Assert-True ($html -match '\[hidden\]\s*\{\s*display:\s*none\s*!important;\s*\}') 'Served ui.html enforces [hidden] display:none !important'
    Assert-True ($html -match 'id="detailsUninstallBtn"') 'Served ui.html includes Uninstall button in details modal'
    Assert-True ($html -match '\.readme-table-wrap') 'Served ui.html includes GFM table styles for README'
    Assert-True ($html -match 'function appendSafeHtml' -and $html -match 'DOMParser') 'Served ui.html includes allowlisted DOMParser HTML sanitizer for README'

    Write-Host 'Testing auth enforcement...' -ForegroundColor Cyan
    $got403 = $false
    try {
        Invoke-RestMethod -Uri "$baseUrl/api/ping" -TimeoutSec 3 | Out-Null
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 403) {
            $got403 = $true
        }
    }
    Assert-True $got403 'GET /api/ping without token returns 403'

    $hdr = @{ 'X-Session-Token' = $token }
    $ping = Invoke-RestMethod -Uri "$baseUrl/api/ping" -Headers $hdr -TimeoutSec 3
    Assert-True ([bool]$ping.ok) 'GET /api/ping with token returns ok=true'

    Write-Host 'Testing /api/status...' -ForegroundColor Cyan
    $status = Invoke-RestMethod -Uri "$baseUrl/api/status" -Headers $hdr -TimeoutSec 10
    Assert-True ([bool]$status.ok) 'GET /api/status returns ok=true'
    Assert-Equal 2 @($status.mods).Count 'Status returns 2 mods (1 NOMM + 1 GH-only)'
    $tm = @($status.mods | Where-Object { $_.id -eq 'TestMod' })[0]
    Assert-Equal 'PINNED' $tm.status 'TestMod reported as PINNED'
    Assert-Equal 'Test Mod' $tm.displayName 'TestMod includes human-readable displayName from NOMNOM'

    Write-Host 'Testing /api/catalog...' -ForegroundColor Cyan
    $catRes = Invoke-RestMethod -Uri "$baseUrl/api/catalog" -Headers $hdr -TimeoutSec 10
    Assert-True ([bool]$catRes.ok -and $catRes.count -ge 1) 'GET /api/catalog returns ok=true with catalog items'
    $catTm = @($catRes.items | Where-Object { $_.id -eq 'TestMod' })[0]
    Assert-True ($null -ne $catTm -and [bool]$catTm.installed -and $catTm.displayName -eq 'Test Mod') 'Catalog flags TestMod as installed with displayName'
    Assert-Equal 'https://raw.githubusercontent.com/example/testmod/main/preview.png' $catTm.imageUrl 'Catalog includes imageUrl'
    Assert-Equal 1 @($catTm.urls).Count 'Catalog includes urls array'
    $catDlUrl = if ($null -ne $catTm.PSObject.Properties['downloadUrl']) { [string]$catTm.downloadUrl } else { '' }
    Assert-Equal 'https://github.com/example/testmod/releases/download/v1.0.0/TestMod.dll' $catDlUrl 'Catalog includes downloadUrl for compatibility scanning'
    Assert-True ($null -ne $catTm.PSObject.Properties['extends']) 'Catalog includes extends array property'
    Assert-True ($null -ne $catTm.PSObject.Properties['incompatibilities']) 'Catalog includes incompatibilities array property'

    Write-Host 'Testing /api/readme validation...' -ForegroundColor Cyan
    $readme400 = $false
    try {
        Invoke-RestMethod -Uri "$baseUrl/api/readme" -Headers $hdr -TimeoutSec 5 | Out-Null
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 400) {
            $readme400 = $true
        }
    }
    Assert-True $readme400 'GET /api/readme without params returns 400'

    Write-Host 'Testing /api/status/stream (NDJSON)...' -ForegroundColor Cyan
    $streamResp = Invoke-WebRequest -Uri "$baseUrl/api/status/stream" -Headers $hdr -UseBasicParsing -TimeoutSec 10
    $streamText = if ($streamResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($streamResp.Content) } else { [string]$streamResp.Content }
    $streamLines = @($streamText -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $events = @($streamLines | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True (@($events | Where-Object { $_.type -eq 'progress' }).Count -ge 1) 'Status stream emits progress events'
    $doneEv = @($events | Where-Object { $_.type -eq 'done' }) | Select-Object -Last 1
    Assert-True ($null -ne $doneEv -and [bool]$doneEv.data.ok) 'Status stream ends with done event ok=true'

    Write-Host 'Testing /api/mod/toggle...' -ForegroundColor Cyan
    $togOff = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"TestMod","enabled":false}' -TimeoutSec 5
    Assert-True ([bool]$togOff.ok -and $togOff.location -eq 'disabled') 'POST /api/mod/toggle disables TestMod'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\disabledPlugins\TestMod\meta.json')) 'TestMod folder moved to disabledPlugins'
    $togOn = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"TestMod","enabled":true}' -TimeoutSec 5
    Assert-True ([bool]$togOn.ok -and $togOn.location -eq 'enabled-plugin') 'POST /api/mod/toggle re-enables TestMod'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\plugins\TestMod\meta.json')) 'TestMod folder moved back to plugins'

    $uninstModDir = Join-Path $mockGame 'BepInEx\plugins\RemoveMe'
    New-Item -ItemType Directory -Path $uninstModDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $uninstModDir 'meta.json'), '{"id":"RemoveMe","artifact":{"fileName":"RemoveMe.dll","version":"1.0.0","category":"release","type":"plugin","downloadUrl":"https://github.com/ex/rm/releases/download/v1.0.0/RemoveMe.dll","downloadURL":null,"hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}', $utf8NoBom)
    $uninstRes = Invoke-RestMethod -Uri "$baseUrl/api/mod/uninstall" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"RemoveMe"}' -TimeoutSec 5
    Assert-True ([bool]$uninstRes.ok -and -not (Test-Path -LiteralPath $uninstModDir)) 'POST /api/mod/uninstall removes mod folder'
    Assert-True ([string]::IsNullOrWhiteSpace([string]$uninstRes.backupPath) -and -not (Test-Path -LiteralPath (Join-Path $localDir 'backups\RemoveMe'))) 'POST /api/mod/uninstall does not create a backup'

    Write-Host 'Testing uninstalled backup in /api/status and /api/status/stream...' -ForegroundColor Cyan
    # Seed a prior backup (e.g. from an earlier update) for RemoveMe to verify uninstalled backup listing
    $priorRmBak = Join-Path $localDir 'backups\RemoveMe\20260101-120000-000'
    New-Item -ItemType Directory -Path $priorRmBak -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $priorRmBak 'meta.json'), '{"id":"RemoveMe","artifact":{"fileName":"RemoveMe.dll","version":"1.0.0","category":"release","type":"plugin"}}', $utf8NoBom)
    $stAfterUninstRaw = (Invoke-WebRequest -Uri "$baseUrl/api/status" -Headers $hdr -UseBasicParsing -TimeoutSec 10).Content
    Assert-True ($stAfterUninstRaw -match '"uninstalled"\s*:\s*\[') 'GET /api/status serializes single uninstalled mod as JSON array'
    $stAfterUninst = $stAfterUninstRaw | ConvertFrom-Json
    Assert-Equal 1 @($stAfterUninst.uninstalled).Count 'GET /api/status reports 1 uninstalled mod'
    Assert-Equal 'RemoveMe' (@($stAfterUninst.uninstalled)[0].id) 'RemoveMe appears in status.uninstalled'
    Assert-True ($null -eq (@($stAfterUninst.mods | Where-Object { $_.id -eq 'RemoveMe' }) | Select-Object -First 1)) 'RemoveMe does not appear in status.mods'

    $streamUninstResp = Invoke-WebRequest -Uri "$baseUrl/api/status/stream" -Headers $hdr -UseBasicParsing -TimeoutSec 10
    $streamUninstRaw = if ($streamUninstResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($streamUninstResp.Content) } else { [string]$streamUninstResp.Content }
    Assert-True ($streamUninstRaw -match '"uninstalled"\s*:\s*\[') 'GET /api/status/stream serializes single uninstalled mod as JSON array'
    $streamUninstDone = @($streamUninstRaw -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'done' }) | Select-Object -Last 1
    Assert-True ($null -ne $streamUninstDone -and @($streamUninstDone.data.uninstalled).Count -eq 1 -and @($streamUninstDone.data.uninstalled)[0].id -eq 'RemoveMe') 'Status stream done event includes RemoveMe in uninstalled'
    Assert-True ($null -eq (@($streamUninstDone.data.mods | Where-Object { $_.id -eq 'RemoveMe' }) | Select-Object -First 1)) 'Status stream done event excludes RemoveMe from mods'

    Write-Host 'Testing /api/mod/pin...' -ForegroundColor Cyan
    $pinBody = '{"id":"TestMod","pinned":false}'
    $pinRes = Invoke-RestMethod -Uri "$baseUrl/api/mod/pin" -Method Post -Headers $hdr -ContentType 'application/json' -Body $pinBody -TimeoutSec 5
    Assert-True ([bool]$pinRes.ok -and -not [bool]$pinRes.pinned) 'POST /api/mod/pin unpinned TestMod'
    $savedCfg = [System.IO.File]::ReadAllText((Join-Path $mockData 'config.json')) | ConvertFrom-Json
    Assert-Equal 1 @($savedCfg.pinnedMods).Count 'Unpin persisted to config.json (only SampleGhMod remains)'

    Write-Host 'Testing /api/settings...' -ForegroundColor Cyan
    $setBody = '{"includeDisabledPlugins":false,"autoHandoffToNomm":true,"maxBackupsPerMod":5,"githubToken":"ghp_TEST_SECRET"}'
    $setRes = Invoke-RestMethod -Uri "$baseUrl/api/settings" -Method Post -Headers $hdr -ContentType 'application/json' -Body $setBody -TimeoutSec 5
    Assert-True ([bool]$setRes.ok -and [bool]$setRes.config.hasToken -and -not [bool]$setRes.config.includeDisabledPlugins) 'POST /api/settings saved config and token'
    $htmlAfter = (Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing -TimeoutSec 3).Content
    Assert-True ($htmlAfter -match '"hasToken"\s*:\s*true') 'GET / after saving token injects hasToken=true immediately'

    Write-Host 'Testing /api/export...' -ForegroundColor Cyan
    $expRes = Invoke-RestMethod -Uri "$baseUrl/api/export" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"includeGithubMods":true}' -TimeoutSec 10
    Assert-True ([bool]$expRes.ok -and (Test-Path -LiteralPath $expRes.path)) 'POST /api/export created zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [System.IO.Compression.ZipFile]::OpenRead($expRes.path)
    try {
        $names = @($z.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
        Assert-True ($names -contains 'Erans-Nuclear-Manager/nomm_gh_gui.ps1') 'Export zip contains nomm_gh_gui.ps1'
        Assert-True ($names -contains 'Erans-Nuclear-Manager/ui.html') 'Export zip contains ui.html'
        Assert-True (@($names | Where-Object { $_ -match 'local/|secrets\.json|state\.json|backups' }).Count -eq 0) 'Export zip excludes local/ and secrets.json'
    } finally {
        $z.Dispose()
    }

    $expTokRes = Invoke-RestMethod -Uri "$baseUrl/api/export" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"includeGithubMods":true,"includeToken":true}' -TimeoutSec 10
    Assert-True ([bool]$expTokRes.ok -and (Test-Path -LiteralPath $expTokRes.path)) 'POST /api/export with includeToken=true created zip'
    $zt = [System.IO.Compression.ZipFile]::OpenRead($expTokRes.path)
    try {
        $tNames = @($zt.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
        Assert-True ($tNames -contains 'Erans-Nuclear-Manager/local/secrets.json') 'Opt-in GUI export zip contains local/secrets.json'
        Assert-True (@($tNames | Where-Object { $_ -match 'state\.json|backups|AGENTS\.md' }).Count -eq 0) 'Opt-in GUI export zip still excludes state.json, backups, AGENTS.md'
    } finally {
        $zt.Dispose()
    }

    Write-Host 'Testing Compatibility Scanner GUI endpoints...' -ForegroundColor Cyan
    # Seed Mono.Cecil.dll + a tiny real TestMod.dll with [BepInPlugin] + synthetic LogOutput.log for /api/compat/log-health
    $realCecilGui = Join-Path (Split-Path -Parent $toolDir) 'BepInEx\core\Mono.Cecil.dll'
    if (Test-Path -LiteralPath $realCecilGui) {
        $mockCoreDir = Join-Path $mockGame 'BepInEx\core'
        New-Item -ItemType Directory -Path $mockCoreDir -Force | Out-Null
        Copy-Item -LiteralPath $realCecilGui -Destination (Join-Path $mockCoreDir 'Mono.Cecil.dll') -Force
    }
    $guiStubDll = Join-Path $tempRoot 'GuiBepStub.dll'
    Add-Type -OutputAssembly $guiStubDll -OutputType Library -TypeDefinition @"
using System;
namespace BepInEx {
    [AttributeUsage(AttributeTargets.Class)]
    public class BepInPlugin : Attribute {
        public BepInPlugin(string guid, string name, string version) {}
    }
}
"@
    Add-Type -OutputAssembly (Join-Path $modDir 'TestMod.dll') -OutputType Library -ReferencedAssemblies @($guiStubDll) -TypeDefinition @"
using BepInEx;
[BepInPlugin("com.test.mod", "TestMod", "1.0.0")]
public class TestModPlugin { public void Awake() {} }
"@
    Start-Sleep -Milliseconds 50
    $fakeLogPath = Join-Path $mockGame 'BepInEx\LogOutput.log'
    [System.IO.File]::WriteAllText($fakeLogPath, "[Message:   BepInEx] BepInEx 5.4.23.4 - NuclearOption`n[Info   :   BepInEx] Running under Unity v6000.3.28.9373741`n[Info   :   BepInEx] Loading [TestMod 1.0.0]`n[Error  : TestMod] System.MissingMethodException: Method not found`n  at BepInEx.Bootstrap.Chainloader:Start()`n", $utf8NoBom)

    $aiSetRes = Invoke-RestMethod -Uri "$baseUrl/api/settings" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"aiProvider":"commandcode","aiBaseUrl":"https://api.commandcode.ai/provider/v1","aiModel":"goat-fast","aiApiKey":"cc_gui_secret_123"}' -TimeoutSec 5
    Assert-True ([bool]$aiSetRes.ok) 'POST /api/settings saved AI settings'
    Assert-Equal 'commandcode' $aiSetRes.config.aiProvider 'Settings response includes aiProvider'
    Assert-Equal 'goat-fast' $aiSetRes.config.aiModel 'Settings response includes aiModel'
    Assert-Equal $true ([bool]$aiSetRes.config.hasAiKey) 'Settings response reports hasAiKey=true'
    Assert-Equal $true ([bool]$aiSetRes.config.hasToken) 'Saving AI key preserves hasToken=true'

    $htmlWithAi = (Invoke-WebRequest -Uri $baseUrl -UseBasicParsing -TimeoutSec 5).Content
    Assert-True ($htmlWithAi -match '"hasAiKey"\s*:\s*true') 'GET / hydrates hasAiKey=true in __INITIAL_CONFIG__'
    Assert-True ($htmlWithAi -notmatch 'cc_gui_secret_123') 'GET / never leaks raw aiApiKey into HTML'
    Assert-True ($htmlWithAi -match 'id="settingAiProvider"' -and $htmlWithAi -match 'id="settingAiBaseUrl"' -and $htmlWithAi -match 'id="settingAiModel"' -and $htmlWithAi -match 'id="settingAiKey"' -and $htmlWithAi -match 'id="btnLoadAiModels"' -and $htmlWithAi -match 'id="btnClearAiKey"') 'Served ui.html includes AI Compatibility Settings controls'
    Assert-True ($htmlWithAi -match 'id="btnCheckCompat"' -and $htmlWithAi -match 'id="btnScanInstalledCompat"' -and $htmlWithAi -match 'id="detailsCompatPanel"' -and $htmlWithAi -match 'id="btnCheckAllUnchecked"') 'Served ui.html includes Mod Details and batch compatibility controls'
    Assert-True ($htmlWithAi -match 'id="btnAddCheckCompat"' -and $htmlWithAi -match 'id="addCompatPanel"') 'Served ui.html includes Add GitHub Mod compatibility controls'
    Assert-True ($htmlWithAi -match 'compat-badge-ok' -and $htmlWithAi -match 'compat-badge-caution' -and $htmlWithAi -match 'compat-badge-broken') 'Served ui.html includes compatibility verdict badge styles'

    $aiClrRes = Invoke-RestMethod -Uri "$baseUrl/api/settings" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"clearAiKey":true}' -TimeoutSec 5
    Assert-Equal $false ([bool]$aiClrRes.config.hasAiKey) 'clearAiKey clears hasAiKey'
    Assert-Equal $true ([bool]$aiClrRes.config.hasToken) 'clearAiKey preserves GitHub token'

    $modelsRes = Invoke-RestMethod -Uri "$baseUrl/api/ai/models" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-Equal $false ([bool]$modelsRes.ok) 'GET /api/ai/models returns ok=false cleanly when no AI key'

    $logRes = Invoke-RestMethod -Uri "$baseUrl/api/compat/log-health" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-True ([bool]$logRes.ok) 'GET /api/compat/log-health returns ok=true'
    Assert-True ([bool]$logRes.logPresent) 'GET /api/compat/log-health detects LogOutput.log'
    Assert-True ($null -ne $logRes.byModId.TestMod -and [bool]$logRes.byModId.TestMod.hasRuntimeErrors) 'Log health flags TestMod runtime error'

    $scanBody = '{"modId":"TestMod","targetMode":"installed","displayName":"Test Mod"}'
    $scanResp = Invoke-WebRequest -Uri "$baseUrl/api/compat/scan/stream" -Method Post -Headers $hdr -ContentType 'application/json' -Body $scanBody -UseBasicParsing -TimeoutSec 15
    $scanText = if ($scanResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($scanResp.Content) } else { [string]$scanResp.Content }
    $scanLines = @($scanText -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $scanEvents = @($scanLines | ForEach-Object { $_ | ConvertFrom-Json })
    $progEvts = @($scanEvents | Where-Object { $_.type -eq 'progress' })
    $resEvt = $scanEvents | Where-Object { $_.type -eq 'result' } | Select-Object -Last 1
    Assert-True ($progEvts.Count -ge 2) 'POST /api/compat/scan/stream emits progress NDJSON events'
    Assert-True ($null -ne $resEvt -and $null -ne $resEvt.report) 'POST /api/compat/scan/stream emits final report'
    Assert-Equal 'likely_broken' $resEvt.report.verdict 'Installed crashing TestMod reports likely_broken verdict'
    Assert-Equal 'skipped' $resEvt.report.aiStatus 'Unconfigured AI key falls back to aiStatus=skipped'

    # Catalog scan with omitted downloadUrl should resolve downloadUrl from NOMNOM index instead of failing with "No download URL available"
    $catScanBody = '{"modId":"TestMod","targetMode":"catalog","displayName":"Test Mod","downloadUrl":""}'
    $catScanResp = Invoke-WebRequest -Uri "$baseUrl/api/compat/scan/stream" -Method Post -Headers $hdr -ContentType 'application/json' -Body $catScanBody -UseBasicParsing -TimeoutSec 15
    $catScanText = if ($catScanResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($catScanResp.Content) } else { [string]$catScanResp.Content }
    $catScanEvents = @($catScanText -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json })
    $catDlStage = @($catScanEvents | Where-Object { $_.type -eq 'progress' -and $_.stage -eq 'download' })
    $catErrEvt = $catScanEvents | Where-Object { $_.type -eq 'error' } | Select-Object -Last 1
    Assert-True ($catDlStage.Count -ge 1) 'Catalog compat scan resolves missing downloadUrl from NOMNOM and reaches download stage'
    Assert-True ($null -eq $catErrEvt -or ($catErrEvt.error -notmatch 'No download URL available')) 'Catalog compat scan does not fail with missing download URL error'

    # Persistent compat cache check + auto-invalidation when game build changes
    $cacheRes1 = Invoke-RestMethod -Uri "$baseUrl/api/compat/cache" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-True ([bool]$cacheRes1.ok) 'GET /api/compat/cache returns ok=true'
    Assert-True ($null -ne $cacheRes1.entries.'testmod|installed') 'Completed scan persisted in /api/compat/cache'
    Assert-Equal 'likely_broken' $cacheRes1.entries.'testmod|installed'.verdict 'Cached entry preserves verdict'
    [System.IO.File]::WriteAllText((Join-Path $mockGame 'build-hash.txt'), "updatedgamehash123`n", $utf8NoBom)
    $cacheRes2 = Invoke-RestMethod -Uri "$baseUrl/api/compat/cache" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-True ($null -eq $cacheRes2.entries.PSObject.Properties['testmod|installed']) 'Compat cache auto-invalidates when game build changes'

    Write-Host 'Testing Mod Pack GUI endpoints...' -ForegroundColor Cyan
    # Recreate a clean enabled TestMod for modpack export/preview/apply tests
    $mpTestModDir = Join-Path $mockGame 'BepInEx\plugins\PackModA'
    New-Item -ItemType Directory -Path $mpTestModDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $mpTestModDir 'PackModA.dll'), 'pack-a', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $mpTestModDir 'meta.json'), '{"id":"PackModA","artifact":{"fileName":"PackModA.dll","version":"1.0.0","category":"release","type":"plugin","gameVersion":"0.35.0","downloadUrl":"https://github.com/example/packa/releases/download/v1.0.0/PackModA.dll","hash":null,"extends":null,"dependencies":[],"incompatibilities":[]}}', $utf8NoBom)

    $mpExpRes = Invoke-RestMethod -Uri "$baseUrl/api/modpack/export" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-True ([bool]$mpExpRes.ok) 'GET /api/modpack/export returns ok=true'
    Assert-Equal 1 ([int]$mpExpRes.pack.schemaVersion) 'Exported mod pack has schemaVersion=1'
    Assert-True (@($mpExpRes.pack.mods | Where-Object { $_.id -eq 'PackModA' }).Count -eq 1) 'Exported mod pack includes enabled PackModA'
    Assert-True ($htmlWithAi -match 'id="modPackBtn"' -and $htmlWithAi -match 'id="modPackDialog"' -and $htmlWithAi -match 'id="mpDisableOthers"' -and $htmlWithAi -match 'id="mpApplyBtn"' -and $htmlWithAi -match 'id="mpDownloadBtn"') 'Served ui.html includes Mod Pack Export/Import controls'

    # Preview with empty pack + disableOthers=true should plan to disable PackModA
    $mpPrevBody = '{"pack":{"schemaVersion":1,"mods":[],"unmanagedMods":[]},"disableOthers":true}'
    $mpPrevRes = Invoke-RestMethod -Uri "$baseUrl/api/modpack/preview" -Method Post -Headers $hdr -ContentType 'application/json' -Body $mpPrevBody -TimeoutSec 5
    Assert-True ([bool]$mpPrevRes.ok) 'POST /api/modpack/preview returns ok=true'
    Assert-True (@($mpPrevRes.plan.disable | Where-Object { $_.id -eq 'PackModA' }).Count -eq 1) 'Preview with disableOthers=true flags PackModA to disable'

    # Invalid schema returns HTTP 400
    $mpBadStatus = 0
    try {
        Invoke-WebRequest -Uri "$baseUrl/api/modpack/preview" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"pack":{"schemaVersion":99,"mods":[]}}' -UseBasicParsing -TimeoutSec 5 | Out-Null
    } catch {
        if ($_.Exception.Response) { $mpBadStatus = [int]$_.Exception.Response.StatusCode }
    }
    Assert-Equal 400 $mpBadStatus 'POST /api/modpack/preview rejects unsupported schemaVersion with HTTP 400'

    # Apply empty pack with disableOthers=true via NDJSON stream -> disables PackModA
    $mpApplyResp = Invoke-WebRequest -Uri "$baseUrl/api/modpack/apply/stream" -Method Post -Headers $hdr -ContentType 'application/json' -Body $mpPrevBody -UseBasicParsing -TimeoutSec 10
    $mpApplyText = if ($mpApplyResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($mpApplyResp.Content) } else { [string]$mpApplyResp.Content }
    $mpApplyEvts = @($mpApplyText -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json })
    $mpApplyResEvt = $mpApplyEvts | Where-Object { $_.type -eq 'result' } | Select-Object -Last 1
    Assert-True ($null -ne $mpApplyResEvt -and [bool]$mpApplyResEvt.ok) 'POST /api/modpack/apply/stream returns ok=true result'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\disabledPlugins\PackModA')) 'Apply stream moved PackModA to disabledPlugins'

    # Re-apply exported pack -> re-enables PackModA without downloading
    $mpReapplyBody = ([ordered]@{ pack = $mpExpRes.pack; disableOthers = $false }) | ConvertTo-Json -Depth 10
    $mpReapplyResp = Invoke-WebRequest -Uri "$baseUrl/api/modpack/apply/stream" -Method Post -Headers $hdr -ContentType 'application/json' -Body $mpReapplyBody -UseBasicParsing -TimeoutSec 10
    $mpReapplyText = if ($mpReapplyResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($mpReapplyResp.Content) } else { [string]$mpReapplyResp.Content }
    $mpReapplyEvts = @($mpReapplyText -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json })
    $mpReapplyResEvt = $mpReapplyEvts | Where-Object { $_.type -eq 'result' } | Select-Object -Last 1
    Assert-True ($null -ne $mpReapplyResEvt -and [bool]$mpReapplyResEvt.ok) 'Re-applying exported pack returns ok=true'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\plugins\PackModA')) 'Re-apply re-enabled PackModA into plugins\'

    # .nommpack rejection on preview (changes nothing)
    $nommErrStatus = 0
    $nommErrBody = ''
    try {
        Invoke-WebRequest -Uri "$baseUrl/api/modpack/preview" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"fileName":"friend.nommpack","packText":"not-json"}' -UseBasicParsing -TimeoutSec 5 | Out-Null
    } catch {
        if ($_.Exception.Response) {
            $nommErrStatus = [int]$_.Exception.Response.StatusCode
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                $nommErrBody = [string]$_.ErrorDetails.Message
            } else {
                $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $nommErrBody = $sr.ReadToEnd()
                $sr.Dispose()
            }
        }
    }
    Assert-Equal 400 $nommErrStatus 'POST /api/modpack/preview rejects .nommpack with HTTP 400'
    Assert-True ($nommErrBody -match 'NOMM pack') 'Preview .nommpack error explains it is a NOMM pack and not supported'

    # Streaming ZIP export + raw binary stream upload round-trip
    $mpLocalDir = Join-Path $mockGame 'BepInEx\plugins\GuiLocalMod'
    New-Item -ItemType Directory -Path $mpLocalDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $mpLocalDir 'GuiLocalMod.dll'), 'gui-local-bytes', $utf8NoBom)

    $mpExpRes2 = Invoke-RestMethod -Uri "$baseUrl/api/modpack/export" -Method Get -Headers $hdr -TimeoutSec 5
    Assert-True (@($mpExpRes2.bundleableMods | Where-Object { $_.id -eq 'GuiLocalMod' }).Count -eq 1) 'GET /api/modpack/export lists GuiLocalMod in bundleableMods'

    $zipOutPath = Join-Path $tempRoot 'streamed_export.zip'
    $zipExpBody = '{"includeModIds":["GuiLocalMod"]}'
    Invoke-WebRequest -Uri "$baseUrl/api/modpack/export/zip" -Method Post -Headers $hdr -ContentType 'application/json' -Body $zipExpBody -OutFile $zipOutPath -UseBasicParsing -TimeoutSec 10
    $zipBytes = [System.IO.File]::ReadAllBytes($zipOutPath)
    Assert-True ($zipBytes.Length -gt 22 -and $zipBytes[0] -eq 0x50 -and $zipBytes[1] -eq 0x4B) 'POST /api/modpack/export/zip streams valid binary ZIP'

    # Upload ZIP as raw binary stream (not JSON/base64)
    $uploadHdr = @{ 'X-Session-Token' = $token }
    $uploadResp = Invoke-RestMethod -Uri "$baseUrl/api/modpack/upload?disableOthers=false&fileName=streamed_export.zip" -Method Post -Headers $uploadHdr -ContentType 'application/zip' -InFile $zipOutPath -TimeoutSec 10
    Assert-True ([bool]$uploadResp.ok) 'POST /api/modpack/upload accepts raw binary ZIP stream'
    Assert-True (-not [string]::IsNullOrWhiteSpace($uploadResp.packToken)) 'Upload returns packToken for apply'
    Assert-Equal 1 @($uploadResp.plan.bundledMods).Count 'Uploaded ZIP preview lists 1 bundled mod'

    # Verify-source rejects bad URL
    $badVerifyStatus = 0
    try {
        Invoke-WebRequest -Uri "$baseUrl/api/modpack/verify-source" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"modId":"PackModA","url":"https://not-github.example/file.dll"}' -UseBasicParsing -TimeoutSec 5 | Out-Null
    } catch {
        if ($_.Exception.Response) { $badVerifyStatus = [int]$_.Exception.Response.StatusCode }
    }
    Assert-Equal 400 $badVerifyStatus 'POST /api/modpack/verify-source rejects non-GitHub URL with HTTP 400'

    Assert-True ($html -match 'Version mismatch') 'Served ui.html includes Version mismatch badge'
    Assert-True ($html -match 'mpIncludeLocal') 'Served ui.html includes Include local mods checkbox'
    Assert-True ($html -match '\.nommpack') 'Served ui.html handles .nommpack file selection'
    Assert-True ($html -match 'Replaces your custom build') 'Served ui.html warns when a bundled mod replaces a custom build'
    Assert-True ($html -match 'kept-maps') 'Served ui.html uninstall confirm mentions local\kept-maps\'

    Write-Host 'Testing Custom Build detection & update confirmation guard...' -ForegroundColor Cyan
    Assert-True ($html -match '\.badge\.custom-build') 'Served ui.html includes Custom build badge styles'
    Assert-True ($html -match 'Custom build') 'Served ui.html includes Custom build badge text'
    Assert-True ($html -match 'isAutoSelectableUpdate') 'Served ui.html excludes custom builds from auto-selection'
    Assert-True ($html -match 'confirmCustomBuild') 'Served ui.html sends confirmCustomBuild on confirmed update'

    $realGameRoot = Split-Path -Parent $toolDir
    $realCecilDll = Join-Path $realGameRoot 'BepInEx\core\Mono.Cecil.dll'
    $realZDll = Join-Path $realGameRoot 'BepInEx\plugins\Zorduzd\zorduzd.dll'
    if ((Test-Path -LiteralPath $realCecilDll -PathType Leaf) -and (Test-Path -LiteralPath $realZDll -PathType Leaf)) {
        $mockCoreDir = Join-Path $mockGame 'BepInEx\core'
        New-Item -ItemType Directory -Path $mockCoreDir -Force | Out-Null
        Copy-Item -LiteralPath $realCecilDll -Destination (Join-Path $mockCoreDir 'Mono.Cecil.dll') -Force

        $mockZDir = Join-Path $mockGame 'BepInEx\plugins\Zorduzd'
        New-Item -ItemType Directory -Path $mockZDir -Force | Out-Null
        Copy-Item -LiteralPath $realZDll -Destination (Join-Path $mockZDir 'zorduzd.dll') -Force
        $mockZMeta = '{"id":"Zorduzd","artifact":{"fileName":"zorduzd-0.4.0-win-x86_64.zip","version":"0.4.0","category":"release","type":"plugin","downloadUrl":"https://github.com/mayyxeng/zorduzd/releases/download/v0.4.0/zorduzd-0.4.0-win-x86_64.zip"}}'
        [System.IO.File]::WriteAllText((Join-Path $mockZDir 'meta.json'), $mockZMeta, $utf8NoBom)

        $zStatus = Invoke-RestMethod -Uri "$baseUrl/api/status" -Headers $hdr -TimeoutSec 15
        $zMod = @($zStatus.mods | Where-Object { $_.id -eq 'Zorduzd' }) | Select-Object -First 1
        Assert-True ($null -ne $zMod) 'GET /api/status includes mock Zorduzd plugin'
        Assert-True ([bool]$zMod.isCustomBuild) 'Zorduzd flagged as isCustomBuild=true in /api/status'
        Assert-Equal '0.4.4' $zMod.installedVersion 'Zorduzd installedVersion reports DLL version 0.4.4'
        Assert-Equal '0.4.0' $zMod.metaVersion 'Zorduzd metaVersion preserves meta.json version 0.4.0'
        Assert-Equal 'zorduzd-eran' $zMod.dllPluginName 'Zorduzd dllPluginName is zorduzd-eran'
        Assert-Equal '0.4.4' $zMod.dllPluginVersion 'Zorduzd dllPluginVersion is 0.4.4'
        Assert-True ($zMod.dllProductVersion -like '0.4.4-eran+*') 'Zorduzd dllProductVersion starts with 0.4.4-eran+'

        # Ensure /api/update refuses to update custom build without explicit confirmCustomBuild=true
        $unconfirmedBody = '{"items":[{"id":"Zorduzd"}]}'
        $unconfirmedRes = Invoke-RestMethod -Uri "$baseUrl/api/update" -Method Post -Headers $hdr -ContentType 'application/json' -Body $unconfirmedBody -TimeoutSec 10
        $zOut = @($unconfirmedRes.results | Where-Object { $_.id -eq 'Zorduzd' }) | Select-Object -First 1
        Assert-True ($null -ne $zOut -and -not [bool]$zOut.ok) 'POST /api/update blocks custom build without confirmation'
        Assert-True ([bool]$zOut.needsCustomBuildConfirm) 'POST /api/update sets needsCustomBuildConfirm=true'

        # Verify mock zorduzd.dll is not locked by the running GUI server
        $mockZLockFree = $false
        try {
            $fsTest = [System.IO.File]::Open((Join-Path $mockZDir 'zorduzd.dll'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $fsTest.Dispose()
            $mockZLockFree = $true
        } catch { $mockZLockFree = $false }
        Assert-True $mockZLockFree 'GUI server does not lock zorduzd.dll after status scan'
    }

    Write-Host 'Testing managed local mods via GUI API & HTML...' -ForegroundColor Cyan
    Assert-True (-not ($html -match 'id="unmanagedBox"')) 'HTML no longer contains separate unmanagedBox section'
    Assert-True (-not ($html -match 'id="filterTabs"')) 'HTML no longer contains legacy #filterTabs row'
    Assert-True ($html -match 'id="filterState"' -and $html -match 'id="filterType"' -and $html -match 'id="filterSource"' -and $html -match 'id="btnNeedsAttention"' -and $html -match 'id="btnClearFilters"' -and $html -match 'id="filterCount"') 'HTML contains new filter dropdowns, Needs attention toggle, Clear filters, and count'
    Assert-True ($html -match 'data-sort="enabled"' -and $html -match 'data-sort="installed"' -and $html -match 'data-sort="status"') 'HTML contains sortable column header buttons'
    Assert-True ($html -match "else if \(m\.source === 'Local'\)" -and $html -match 'uninstallInstalledMod\(m, uninstBtn\)') 'HTML renders inline Uninstall action button for Local mods'

    $localFolderDir = Join-Path $mockGame 'BepInEx\plugins\LocalFolderMod'
    New-Item -ItemType Directory -Path $localFolderDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $localFolderDir 'LocalFolderMod.dll'), 'local-folder-dll', $utf8NoBom)
    $localLoosePath = Join-Path $mockGame 'BepInEx\plugins\LocalLoose.dll'
    [System.IO.File]::WriteAllText($localLoosePath, 'local-loose-dll', $utf8NoBom)

    $locStatus = Invoke-RestMethod -Uri "$baseUrl/api/status" -Headers $hdr -TimeoutSec 15
    $locF = @($locStatus.mods | Where-Object { $_.id -eq 'LocalFolderMod' }) | Select-Object -First 1
    $locL = @($locStatus.mods | Where-Object { $_.id -eq 'LocalLoose.dll' }) | Select-Object -First 1
    Assert-True ($null -ne $locF -and $locF.source -eq 'Local' -and $locF.status -eq 'LOCAL' -and $locF.kind -eq 'folder') 'GET /api/status includes LocalFolderMod as managed Local folder'
    Assert-True ($null -ne $locL -and $locL.source -eq 'Local' -and $locL.status -eq 'LOCAL' -and $locL.kind -eq 'file') 'GET /api/status includes LocalLoose.dll as managed Local file'

    $tDisFolder = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"LocalFolderMod","enabled":false}' -TimeoutSec 10
    Assert-True ([bool]$tDisFolder.ok -and $tDisFolder.location -eq 'disabled') 'POST /api/mod/toggle disables LocalFolderMod'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\disabledPlugins\LocalFolderMod') -PathType Container) 'LocalFolderMod moved to disabledPlugins'

    $tEnFolder = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"LocalFolderMod","enabled":true}' -TimeoutSec 10
    Assert-True ([bool]$tEnFolder.ok -and $tEnFolder.location -eq 'enabled-plugin') 'POST /api/mod/toggle re-enables LocalFolderMod'

    $tDisLoose = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"LocalLoose.dll","enabled":false}' -TimeoutSec 10
    Assert-True ([bool]$tDisLoose.ok -and $tDisLoose.location -eq 'disabled') 'POST /api/mod/toggle disables LocalLoose.dll'
    Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\disabledPlugins\LocalLoose.dll') -PathType Leaf) 'LocalLoose.dll moved to disabledPlugins'

    $tEnLoose = Invoke-RestMethod -Uri "$baseUrl/api/mod/toggle" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"LocalLoose.dll","enabled":true}' -TimeoutSec 10
    Assert-True ([bool]$tEnLoose.ok -and $tEnLoose.location -eq 'enabled-plugin') 'POST /api/mod/toggle re-enables LocalLoose.dll'

    $uLoose = Invoke-RestMethod -Uri "$baseUrl/api/mod/uninstall" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"LocalLoose.dll"}' -TimeoutSec 10
    Assert-True ([bool]$uLoose.ok) 'POST /api/mod/uninstall removes LocalLoose.dll'
    Assert-True (-not (Test-Path -LiteralPath $localLoosePath)) 'LocalLoose.dll deleted from plugins'
    Assert-True ([string]::IsNullOrWhiteSpace([string]$uLoose.backupPath) -and -not (Test-Path -LiteralPath (Join-Path $localDir 'backups\LocalLoose.dll'))) 'LocalLoose.dll uninstall does not create a backup'

    Write-Host 'Testing /api/backups createdAt from folder name & /api/rollback saved backup message...' -ForegroundColor Cyan
    Assert-True ($html -match 'saved as a backup first') 'Served ui.html rollback dialog states current version is saved first'
    $rbGuiModDir = Join-Path $mockGame 'BepInEx\plugins\GuiRollbackMod'
    New-Item -ItemType Directory -Path $rbGuiModDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $rbGuiModDir 'GuiRollbackMod.dll'), 'gui-rb-v2', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $rbGuiModDir 'meta.json'), '{"id":"GuiRollbackMod","artifact":{"version":"2.0.0"}}', $utf8NoBom)
    $rbGuiBakDir = Join-Path $localDir 'backups\GuiRollbackMod\20260315-143025-123'
    $rbGuiLegacyDir = Join-Path $localDir 'backups\GuiRollbackMod\legacy-snap'
    New-Item -ItemType Directory -Path $rbGuiBakDir, $rbGuiLegacyDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $rbGuiBakDir 'GuiRollbackMod.dll'), 'gui-rb-v1', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $rbGuiBakDir 'meta.json'), '{"id":"GuiRollbackMod","artifact":{"version":"1.0.0"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $rbGuiLegacyDir 'GuiRollbackMod.dll'), 'gui-rb-v0', $utf8NoBom)
    # Set LastWriteTime on the timestamped folder to a completely different date to prove createdAt uses the folder name
    (Get-Item -LiteralPath $rbGuiBakDir).LastWriteTime = [datetime]::new(2020, 1, 2, 3, 4, 5)
    (Get-Item -LiteralPath $rbGuiLegacyDir).LastWriteTime = [datetime]::new(2021, 6, 7, 8, 9, 10)

    $baksRes = Invoke-RestMethod -Uri "$baseUrl/api/backups?id=GuiRollbackMod" -Headers $hdr -TimeoutSec 10
    $tsBak = @($baksRes.backups | Where-Object { $_.name -eq '20260315-143025-123' }) | Select-Object -First 1
    $legBak = @($baksRes.backups | Where-Object { $_.name -eq 'legacy-snap' }) | Select-Object -First 1
    Assert-Equal '2026-03-15 14:30:25' $tsBak.createdAt '/api/backups parses createdAt from yyyyMMdd-HHmmss-fff folder name (not LastWriteTime)'
    Assert-Equal '2021-06-07 08:09:10' $legBak.createdAt '/api/backups falls back to LastWriteTime when folder name does not parse'

    $rbGuiRes = Invoke-RestMethod -Uri "$baseUrl/api/rollback" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"GuiRollbackMod","backupName":"20260315-143025-123"}' -TimeoutSec 10
    Assert-True ([bool]$rbGuiRes.ok) 'POST /api/rollback succeeds for GuiRollbackMod'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$rbGuiRes.savedBackupName)) 'POST /api/rollback returns savedBackupName'
    Assert-True ($rbGuiRes.message -like "*$($rbGuiRes.savedBackupName)*") 'POST /api/rollback message names the saved previous version backup'

    Write-Host 'Testing settingsFiles in /api/status (none, one, nested, Blueprinter skipping addons\, loose file)...' -ForegroundColor Cyan
    $cfgNoneDir = Join-Path $mockGame 'BepInEx\plugins\CfgNoneMod'
    $cfgOneDir = Join-Path $mockGame 'BepInEx\plugins\CfgOneMod'
    $cfgNestedDir = Join-Path $mockGame 'BepInEx\plugins\CfgNestedMod'
    $cfgBpDir = Join-Path $mockGame 'BepInEx\plugins\com.nikkorap.blueprinter'
    $cfgBpAddonDir = Join-Path $cfgBpDir 'addons\CfgAddonMod'
    New-Item -ItemType Directory -Path $cfgNoneDir, $cfgOneDir, (Join-Path $cfgNestedDir 'sub'), $cfgBpAddonDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $cfgNoneDir 'meta.json'), '{"id":"CfgNoneMod","artifact":{"version":"1.0.0"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgOneDir 'meta.json'), '{"id":"CfgOneMod","artifact":{"version":"1.0.0"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgOneDir 'only.cfg'), 'k=v', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgNestedDir 'meta.json'), '{"id":"CfgNestedMod","artifact":{"version":"1.0.0"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgNestedDir 'top.cfg'), 'a=1', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgNestedDir 'sub\deep.cfg'), 'b=2', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgBpDir 'meta.json'), '{"id":"com.nikkorap.blueprinter","artifact":{"version":"1.0.0"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgBpDir 'bp.cfg'), 'bp=1', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgBpAddonDir 'meta.json'), '{"id":"CfgAddonMod","artifact":{"version":"1.0.0","type":"addon"}}', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cfgBpAddonDir 'addon.cfg'), 'ad=1', $utf8NoBom)
    $cfgLoosePath = Join-Path $mockGame 'BepInEx\plugins\CfgLoose.dll'
    [System.IO.File]::WriteAllText($cfgLoosePath, 'loose-bytes', $utf8NoBom)

    $cfgRawResp = Invoke-WebRequest -Uri "$baseUrl/api/status" -Headers $hdr -UseBasicParsing -TimeoutSec 15
    $cfgRawJson = [string]$cfgRawResp.Content
    $cfgStatus = $cfgRawJson | ConvertFrom-Json
    $mNone = @($cfgStatus.mods | Where-Object { $_.id -eq 'CfgNoneMod' }) | Select-Object -First 1
    $mOne = @($cfgStatus.mods | Where-Object { $_.id -eq 'CfgOneMod' }) | Select-Object -First 1
    $mNested = @($cfgStatus.mods | Where-Object { $_.id -eq 'CfgNestedMod' }) | Select-Object -First 1
    $mBp = @($cfgStatus.mods | Where-Object { $_.id -eq 'com.nikkorap.blueprinter' }) | Select-Object -First 1
    $mLoose = @($cfgStatus.mods | Where-Object { $_.id -eq 'CfgLoose.dll' }) | Select-Object -First 1

    Assert-True ($null -ne $mNone.PSObject.Properties['settingsFiles'] -and @($mNone.settingsFiles).Count -eq 0) 'Mod with no .cfg files has empty settingsFiles'
    Assert-True ($cfgRawJson -match '"id"\s*:\s*"CfgOneMod"[\s\S]*?"settingsFiles"\s*:\s*\[\s*"only\.cfg"\s*\]') 'Mod with 1 .cfg file serializes settingsFiles as a JSON array'
    Assert-Equal 2 @($mNested.settingsFiles).Count 'Mod with nested .cfg files returns both paths'
    Assert-True ((@($mNested.settingsFiles) -contains 'top.cfg') -and (@($mNested.settingsFiles) -contains 'sub\deep.cfg')) 'Nested settingsFiles includes top.cfg and sub\deep.cfg'
    Assert-Equal 1 @($mBp.settingsFiles).Count 'Blueprinter settingsFiles skips addons\ subfolder'
    Assert-Equal 'bp.cfg' @($mBp.settingsFiles)[0] 'Blueprinter settingsFiles contains only bp.cfg'
    Assert-True ($null -ne $mLoose.PSObject.Properties['settingsFiles'] -and @($mLoose.settingsFiles).Count -eq 0) 'Loose single-file mod has empty settingsFiles'

    Write-Host 'Testing F5 refresh debounce, stale pageId ignore, client disconnect during stream, and delayed /api/shutdown...' -ForegroundColor Cyan
    $page1Html = [string](Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing -TimeoutSec 5).Content
    $mPid1 = [regex]::Match($page1Html, "const PAGE_ID = '([^']+)';")
    Assert-True ($mPid1.Success -and $mPid1.Groups[1].Value -ne '__PAGE_ID__' -and $mPid1.Groups[1].Value.Length -ge 8) 'GET / injects a real PAGE_ID'
    $pageId1 = if ($mPid1.Success) { $mPid1.Groups[1].Value } else { '' }

    $page2Html = [string](Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing -TimeoutSec 5).Content
    $mPid2 = [regex]::Match($page2Html, "const PAGE_ID = '([^']+)';")
    $pageId2 = if ($mPid2.Success) { $mPid2.Groups[1].Value } else { '' }
    Assert-True ($mPid2.Success -and $pageId2 -ne $pageId1) 'Second GET / generates a new distinct PAGE_ID'

    # Stale pageId shutdown signal arriving after new page loaded must be ignored
    $staleShut = Invoke-RestMethod -Uri "$baseUrl/api/shutdown?token=$token&pageId=$pageId1" -Method Post -TimeoutSec 5
    Assert-True ([bool]$staleShut.ok -and [bool]($staleShut.PSObject.Properties['ignored'] -and $staleShut.ignored)) 'Shutdown from stale PAGE_ID is ignored'

    # Current pageId shutdown followed by a new GET / within the 5s wait cancels shutdown
    $cancelShut = Invoke-RestMethod -Uri "$baseUrl/api/shutdown?token=$token&pageId=$pageId2" -Method Post -TimeoutSec 5
    Assert-True ([bool]$cancelShut.ok) 'Current PAGE_ID shutdown accepted'
    Start-Sleep -Milliseconds 300
    $page3Html = [string](Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing -TimeoutSec 5).Content
    $mPid3 = [regex]::Match($page3Html, "const PAGE_ID = '([^']+)';")
    $pageId3 = if ($mPid3.Success) { $mPid3.Groups[1].Value } else { '' }
    Start-Sleep -Seconds 6
    $pingStillUp = Invoke-RestMethod -Uri "$baseUrl/api/ping" -Headers $hdr -TimeoutSec 5
    Assert-True ([bool]$pingStillUp.ok) 'Server stays running after GET / cancels pending shutdown'

    # Client disconnecting partway during a real streaming install (/api/catalog/install/stream) still finishes installing cleanly
    $instDlListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $instDlListener.Start()
    $instDlPort = ([System.Net.IPEndPoint]$instDlListener.LocalEndpoint).Port
    $instDlPs = [powershell]::Create()
    $instDlPs.AddScript({
        param($listener)
        while ($true) {
            try { $c = $listener.AcceptTcpClient() } catch { break }
            try {
                $s = $c.GetStream()
                $buf = New-Object byte[] 2048
                $null = $s.Read($buf, 0, $buf.Length)
                Start-Sleep -Milliseconds 350
                $payload = [System.Text.Encoding]::UTF8.GetBytes('disconnect-install-dll-bytes')
                $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n")
                $s.Write($hdrBytes, 0, $hdrBytes.Length)
                $s.Write($payload, 0, $payload.Length)
                $s.Flush()
            } catch { } finally { try { $c.Close() } catch { } }
        }
    }).AddArgument($instDlListener) | Out-Null
    $instDlAsync = $instDlPs.BeginInvoke()
    try {
        # Seed catalog cache with a mod served by our delayed loopback server
        $discManifest = "[{`"id`":`"DiscInstallMod`",`"displayName`":`"DiscInstallMod`",`"artifacts`":[{`"fileName`":`"DiscInstallMod.dll`",`"version`":`"1.0.0`",`"category`":`"release`",`"type`":`"plugin`",`"downloadUrl`":`"http://127.0.0.1:$instDlPort/DiscInstallMod.dll`"}]}]"
        $discStateObj = @{ httpCache = @{ 'http://127.0.0.1:1/manifest.json' = @{ etag = '"disc"'; body = $discManifest; fetchedAt = '2026-12-20T00:00:00Z' } } }
        [System.IO.File]::WriteAllText((Join-Path $localDir 'state.json'), ($discStateObj | ConvertTo-Json -Depth 6), $utf8NoBom)
        # Refresh server's cached state via /api/status
        Invoke-RestMethod -Uri "$baseUrl/api/status" -Headers $hdr -TimeoutSec 15 | Out-Null

        $discClient = New-Object System.Net.Sockets.TcpClient('127.0.0.1', $port)
        $discStream = $discClient.GetStream()
        $discBody = '{"id":"DiscInstallMod","includePrereleases":false}'
        $rawReq = "POST /api/catalog/install/stream HTTP/1.1`r`nHost: 127.0.0.1:$port`r`nX-Session-Token: $token`r`nContent-Type: application/json`r`nContent-Length: $($discBody.Length)`r`nConnection: close`r`n`r`n$discBody"
        $rawBytes = [System.Text.Encoding]::ASCII.GetBytes($rawReq)
        $discStream.Write($rawBytes, 0, $rawBytes.Length)
        $discStream.Flush()
        $readBuf = New-Object byte[] 128
        try { $null = $discStream.Read($readBuf, 0, $readBuf.Length) } catch { }
        # Disconnect client right after initial NDJSON progress event while download is still in flight
        $discClient.Close()

        $discDllPath = Join-Path $mockGame 'BepInEx\plugins\DiscInstallMod\DiscInstallMod.dll'
        $discMetaPath = Join-Path $mockGame 'BepInEx\plugins\DiscInstallMod\meta.json'
        $installedOk = $false
        for ($w = 0; $w -lt 25; $w++) {
            if ((Test-Path -LiteralPath $discDllPath -PathType Leaf) -and (Test-Path -LiteralPath $discMetaPath -PathType Leaf)) {
                $installedOk = $true
                break
            }
            Start-Sleep -Milliseconds 150
        }
        Assert-True $installedOk 'Streaming install finishes writing DLL and meta.json even after client disconnects partway'
        $pingAfterDisc = Invoke-RestMethod -Uri "$baseUrl/api/ping" -Headers $hdr -TimeoutSec 5
        Assert-True ([bool]$pingAfterDisc.ok) 'Server stays healthy after client disconnect during streaming install'

        # Follow-up 1: Multi-mod repo via /api/catalog/install — disabled ModA does not block sibling ModB, but ModA itself is refused
        $multiDisDir = Join-Path $mockGame 'BepInEx\disabledPlugins\MultiModA'
        New-Item -ItemType Directory -Path $multiDisDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $multiDisDir 'MultiModA.dll'), 'multi-a-dis', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $multiDisDir 'meta.json'), '{"id":"MultiModA","artifact":{"fileName":"MultiModA.dll","version":"1.0.0","category":"release","type":"plugin","downloadUrl":"https://github.com/sharedowner/sharedrepo/releases/download/v1.0.0/MultiModA.dll"}}', $utf8NoBom)
        $multiManifest = "[{`"id`":`"MultiModA`",`"displayName`":`"MultiModA`",`"githubOwner`":`"sharedowner`",`"githubRepoName`":`"sharedrepo`",`"artifacts`":[{`"fileName`":`"MultiModA.dll`",`"version`":`"1.0.0`",`"category`":`"release`",`"type`":`"plugin`",`"downloadUrl`":`"http://127.0.0.1:$instDlPort/MultiModA.dll`"}]},{`"id`":`"MultiModB`",`"displayName`":`"MultiModB`",`"githubOwner`":`"sharedowner`",`"githubRepoName`":`"sharedrepo`",`"artifacts`":[{`"fileName`":`"MultiModB.dll`",`"version`":`"1.0.0`",`"category`":`"release`",`"type`":`"plugin`",`"downloadUrl`":`"http://127.0.0.1:$instDlPort/MultiModB.dll`"}]}]"
        $multiStateObj = @{ httpCache = @{ 'http://127.0.0.1:1/manifest.json' = @{ etag = '"multi"'; body = $multiManifest; fetchedAt = '2026-12-20T00:00:00Z' } } }
        [System.IO.File]::WriteAllText((Join-Path $localDir 'state.json'), ($multiStateObj | ConvertTo-Json -Depth 6), $utf8NoBom)
        Invoke-RestMethod -Uri "$baseUrl/api/status" -Headers $hdr -TimeoutSec 15 | Out-Null

        $multiBRes = Invoke-RestMethod -Uri "$baseUrl/api/catalog/install" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"MultiModB","includePrereleases":false}' -TimeoutSec 10
        Assert-True ([bool]$multiBRes.ok) '/api/catalog/install allows sibling MultiModB from same multi-mod repo'
        Assert-True (Test-Path -LiteralPath (Join-Path $mockGame 'BepInEx\plugins\MultiModB\MultiModB.dll') -PathType Leaf) 'Sibling MultiModB installed cleanly via /api/catalog/install'

        $multiAErr = ''
        try {
            Invoke-WebRequest -Uri "$baseUrl/api/catalog/install" -Method Post -Headers $hdr -ContentType 'application/json' -Body '{"id":"MultiModA","includePrereleases":false}' -UseBasicParsing -TimeoutSec 10 | Out-Null
        } catch {
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $multiAErr = $_.ErrorDetails.Message } else { $multiAErr = $_.Exception.Message }
        }
        Assert-True ($multiAErr -match 'MultiModA is already installed but disabled') '/api/catalog/install refuses disabled MultiModA and names it'
    } finally {
        try { $instDlListener.Stop() } catch { }
        try { $instDlPs.EndInvoke($instDlAsync) | Out-Null } catch { }
        try { $instDlPs.Dispose() } catch { }
    }

    Write-Host 'Testing /api/shutdown (no new GET / -> exits within 10s)...' -ForegroundColor Cyan
    $shutRes = Invoke-RestMethod -Uri "$baseUrl/api/shutdown?pageId=$pageId3" -Method Post -Headers $hdr -TimeoutSec 5
    Assert-True ([bool]$shutRes.ok) 'POST /api/shutdown returned ok=true'
    $exited = $proc.WaitForExit(10000)
    Assert-True $exited 'GUI server process exited cleanly within 10s after /api/shutdown'

    Write-Host 'Testing GUI startup recovery with damaged config/state/secrets...' -ForegroundColor Cyan
    $recDataDir = Join-Path $tempRoot 'RecoveredGuiData'
    $recLocalDir = Join-Path $recDataDir 'local'
    New-Item -ItemType Directory -Path $recLocalDir -Force | Out-Null
    $recGoodJson = '{"nomnomManifestUrl":"http://127.0.0.1:1/manifest.json","includeDisabledPlugins":true,"autoHandoffToNomm":true,"maxBackupsPerMod":6,"pinnedMods":["RecoveredPin"],"modOverrides":{},"githubMods":[]}'
    [System.IO.File]::WriteAllText((Join-Path $recLocalDir 'config.last-good.json'), $recGoodJson, $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $recDataDir 'config.json'), '{"maxBackupsPerMod": 6, broken', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $recLocalDir 'state.json'), '{"httpCache": {broken', $utf8NoBom)
    $guiSecretSentinel = 'GUI_MADE_UP_SECRET_445566'
    [System.IO.File]::WriteAllText((Join-Path $recLocalDir 'secrets.json'), "{`"githubToken`":`"$guiSecretSentinel`", broken", $utf8NoBom)

    $recTcp = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $recTcp.Start()
    $recPort = ([System.Net.IPEndPoint]$recTcp.LocalEndpoint).Port
    $recTcp.Stop()
    $recBase = "http://127.0.0.1:$recPort"
    $recProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$guiScript`"",
        '-GameDir', "`"$mockGame`"", '-ToolDataDir', "`"$recDataDir`"", '-Port', $recPort, '-NoBrowser'
    ) -WindowStyle Hidden -PassThru
    try {
        $recHtml = ''
        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 250
            try { $recHtml = [string](Invoke-WebRequest -Uri "$recBase/" -UseBasicParsing -TimeoutSec 2).Content; break } catch { }
        }
        Assert-True ($recHtml -match '__SESSION_TOKEN__' -eq $false -and $recHtml.Length -gt 100) 'GUI starts cleanly despite damaged config.json, state.json, and secrets.json'
        $recTokM = [regex]::Match($recHtml, "const SESSION_TOKEN = '([^']+)';")
        $recPidM = [regex]::Match($recHtml, "const PAGE_ID = '([^']+)';")
        $recHdr = @{ 'X-Session-Token' = $recTokM.Groups[1].Value }
        $recStatusRaw = [string](Invoke-WebRequest -Uri "$recBase/api/status" -Headers $recHdr -UseBasicParsing -TimeoutSec 15).Content
        $recStatus1 = $recStatusRaw | ConvertFrom-Json
        Assert-Equal 6 $recStatus1.config.maxBackupsPerMod 'Recovered GUI loaded maxBackupsPerMod=6 from last-good copy'
        Assert-True (@($recStatus1.notices).Count -ge 1) 'First /api/status returns recovery notice(s)'
        Assert-True ($recStatusRaw -notlike "*$guiSecretSentinel*") 'Secret text never appears in /api/status response'
        $recStatus2 = Invoke-RestMethod -Uri "$recBase/api/status" -Headers $recHdr -TimeoutSec 15
        Assert-Equal 0 @($recStatus2.notices).Count 'Recovery notice does not repeat on second /api/status'
        $recDmgDir = Join-Path $recLocalDir 'damaged'
        Assert-True (@(Get-ChildItem -LiteralPath $recDmgDir -File -ErrorAction SilentlyContinue).Count -ge 3) 'Damaged config, state, and secrets files preserved in local\damaged\'
        $recLogs = (@(Get-ChildItem -LiteralPath (Join-Path $recLocalDir 'logs') -File -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n")
        Assert-True ($recLogs -notlike "*$guiSecretSentinel*") 'Secret text never appears in GUI logs'
        $recPidVal = if ($recPidM.Success) { $recPidM.Groups[1].Value } else { '' }
        Invoke-RestMethod -Uri "$recBase/api/shutdown?pageId=$recPidVal" -Method Post -Headers $recHdr -TimeoutSec 5 | Out-Null
        $null = $recProc.WaitForExit(10000)
    } finally {
        if ($null -ne $recProc -and -not $recProc.HasExited) { try { $recProc.Kill() } catch { } }
    }

    Write-Host 'Testing single-element Format-AssetCandidates JSON array regression...' -ForegroundColor Cyan
    $fmtCheckScript = Join-Path $tempRoot 'check_fmt.ps1'
    $fmtCheckCode = @"
`$guiText = [System.IO.File]::ReadAllText('$($guiScript.Replace("'","''"))')
`$start = `$guiText.IndexOf('function Format-AssetCandidates')
`$end = `$guiText.IndexOf('if (`$Port -le 0)')
`$fnDef = `$guiText.Substring(`$start, `$end - `$start)
Invoke-Expression `$fnDef
`$one = @([pscustomobject]@{ Name = 'A-55B_Evictor_0.1.1.dll'; Size = 12345; Url = 'https://example/evictor.dll' })
`$payload = [ordered]@{ candidates = (Format-AssetCandidates -Candidates `$one) }
`$json = `$payload | ConvertTo-Json -Depth 5
Write-Output `$json
"@
    [System.IO.File]::WriteAllText($fmtCheckScript, $fmtCheckCode, $utf8NoBom)
    $fmtJson = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fmtCheckScript) -join "`n"
    Assert-True ($fmtJson -match '"candidates"\s*:\s*\[') 'Format-AssetCandidates with 1 item serializes as JSON array'

    Write-Host ''
    Write-Host ("=== GUI Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
    if ($failed -gt 0) { exit 1 }
} finally {
    if ($null -ne $proc -and -not $proc.HasExited) {
        try { $proc.Kill() } catch { }
    }
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
