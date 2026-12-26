<#
.SYNOPSIS
    Headless browser unit tests for ui.html installed-mods filter and sort pure logic.
    Copies the pure JS block between MOD_LIST_LOGIC_START and MOD_LIST_LOGIC_END into a
    temp HTML harness and runs it via headless Edge or Chrome (--dump-dom).
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolDir = Split-Path -Parent $scriptDir
$uiPath = Join-Path $toolDir 'ui.html'

function Find-HeadlessBrowser {
    $candidates = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles}\Microsoft\Edge\Application\msedge.exe",
        "${env:LocalAppData}\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles}\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "${env:LocalAppData}\Google\Chrome\Application\chrome.exe"
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p }
    }
    foreach ($cmd in @('msedge', 'chrome')) {
        $found = Get-Command $cmd -ErrorAction SilentlyContinue
        if ($found -and $found.Source) { return $found.Source }
    }
    return $null
}

$browser = Find-HeadlessBrowser
if (-not $browser) {
    Write-Host '=== UI Filter/Sort Tests: SKIPPED (no Edge or Chrome executable found) ===' -ForegroundColor Yellow
    exit 0
}

$uiContent = [System.IO.File]::ReadAllText($uiPath, [System.Text.Encoding]::UTF8)
$startMarker = '// === MOD_LIST_LOGIC_START ==='
$endMarker = '// === MOD_LIST_LOGIC_END ==='
$startIdx = $uiContent.IndexOf($startMarker)
$endIdx = $uiContent.IndexOf($endMarker)
if ($startIdx -lt 0 -or $endIdx -le $startIdx) {
    Write-Host '[FAIL] Could not find MOD_LIST_LOGIC_START / MOD_LIST_LOGIC_END markers in ui.html' -ForegroundColor Red
    exit 1
}
$logicJs = $uiContent.Substring($startIdx, ($endIdx + $endMarker.Length) - $startIdx)

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-ui-filter-tests-" + [guid]::NewGuid().ToString('N'))
$profileDir = Join-Path $tempRoot 'profile'
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
$harnessPath = Join-Path $tempRoot 'harness.html'

$testJs = @'
(function() {
  const results = [];
  function assert(cond, msg) {
    results.push({ pass: Boolean(cond), msg });
  }
  function assertEq(actual, expected, msg) {
    const a = JSON.stringify(actual);
    const e = JSON.stringify(expected);
    results.push({ pass: a === e, msg: a === e ? msg : `${msg} (expected ${e}, got ${a})` });
  }

  const installed = [
    { id: 'alpha', displayName: 'Alpha Plugin', authors: 'DevA', repo: 'deva/alpha', source: 'NOMM', type: 'plugin', location: 'enabled-plugin', status: 'UP-TO-DATE', installedVersion: '1.2.0', nomnomVersion: '1.2.0', githubVersion: '1.2.0' },
    { id: 'beta', displayName: 'Beta Addon', authors: 'DevB', repo: 'devb/beta', source: 'GitHub', type: 'addon', location: 'enabled-addon', status: 'UPDATE', installedVersion: '1.10.0', nomnomVersion: '-', githubVersion: '1.11.0' },
    { id: 'gamma', displayName: 'Gamma Disabled Addon', authors: 'DevC', repo: 'devc/gamma', source: 'GitHub', type: 'addon', location: 'disabled', status: 'NOMM-HANDOFF', installedVersion: '1.0.0-beta.1', nomnomVersion: '1.0.0', githubVersion: '' },
    { id: 'delta', displayName: 'Delta Release', authors: 'DevD', repo: 'devd/delta', source: 'NOMM', type: 'plugin', location: 'enabled-plugin', status: 'UP-TO-DATE', installedVersion: '1.0.0', nomnomVersion: '1.0.0', githubVersion: 'err' },
    { id: 'eps', displayName: 'Epsilon Local', authors: '', repo: '', source: 'Local', type: 'plugin', location: 'enabled-plugin', status: 'LOCAL', installedVersion: '', nomnomVersion: '', githubVersion: '-' },
    { id: 'zeta', displayName: 'Zeta Broken', authors: 'DevZ', repo: 'devz/zeta', source: 'NOMM', type: 'plugin', location: 'enabled-plugin', status: 'UP-TO-DATE', installedVersion: '2.0.0', nomnomVersion: '2.0.0', githubVersion: '2.0.0', isCustomBuild: false },
    { id: 'eta', displayName: 'Eta Disabled Log', authors: 'DevE', repo: 'deve/eta', source: 'NOMM', type: 'plugin', location: 'disabled', status: 'UP-TO-DATE', installedVersion: '1.0.0', nomnomVersion: '1.0.0', githubVersion: '1.0.0' },
    { id: 'theta', displayName: 'Theta Caution Custom', authors: 'DevT', repo: 'devt/theta', source: 'NOMM', type: 'plugin', location: 'enabled-plugin', status: 'NO-REPO', installedVersion: '1.5.0', nomnomVersion: '1.5.0', githubVersion: '-', isCustomBuild: true },
    { id: 'iota', displayName: 'Iota Mismatch', authors: 'DevI', repo: 'devi/iota', source: 'GitHub', type: 'plugin', location: 'enabled-plugin', status: 'PINNED', installedVersion: '1.0.0', nomnomVersion: '', githubVersion: '-', hasVersionMismatch: true },
    { id: 'kappa', displayName: 'Kappa Error', authors: 'DevK', repo: 'devk/kappa', source: 'NOMM', type: 'plugin', location: 'enabled-plugin', status: 'ERROR', installedVersion: '0.9.0', nomnomVersion: '0.9.0', githubVersion: 'err' }
  ];
  const origInstalledOrder = installed.map(m => m.id);

  const uninstalled = [
    { id: 'old.plane', displayName: 'Old Plane', authors: 'Aero', type: 'addon', source: 'NOMM', version: '1.2.0', backupCount: 2, lastBackup: '2026-01-10T10:00:00.000' },
    { id: 'old.tool', displayName: 'Old Tool', authors: 'Maker', type: 'plugin', source: 'GitHub', version: '1.10.0', backupCount: 1, lastBackup: '2026-02-15T12:00:00.000' },
    { id: 'mystery.dll', displayName: 'Mystery', authors: '', type: 'plugin', source: 'Unknown', version: '', backupCount: 1, lastBackup: '2026-01-20T08:00:00.000' }
  ];

  const logHealth = {
    alpha: { hasRuntimeErrors: true },
    eta: { hasRuntimeErrors: true }
  };
  const compatCache = {
    'zeta|installed': { targetVersion: '2.0.0', verdict: 'likely_broken' },
    'eta|installed': { targetVersion: '1.0.0', verdict: 'likely_broken' },
    'theta|installed': { targetVersion: '1.5.0', verdict: 'caution' }
  };

  // 1. State filters
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'installed' }, null, logHealth, compatCache).length, 10, 'State=installed returns all 10 installed mods');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'enabled' }, null, logHealth, compatCache).length, 8, 'State=enabled returns 8 enabled mods');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'disabled' }, null, logHealth, compatCache).map(m => m.id), ['gamma', 'eta'], 'State=disabled returns 2 disabled mods (handoff first)');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'uninstalled' }, null, logHealth, compatCache).map(m => m.id), ['old.tool', 'mystery.dll', 'old.plane'], 'State=uninstalled defaults to newest backup first');

  // 2. Type filter (disabled addon keeps type=addon)
  assertEq(filterAndSortMods(installed, uninstalled, { typeFilter: 'addon' }, null, logHealth, compatCache).map(m => m.id), ['beta', 'gamma'], 'Type=addon includes enabled and disabled addons');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'disabled', typeFilter: 'addon' }, null, logHealth, compatCache).map(m => m.id), ['gamma'], 'State=disabled + Type=addon returns disabled addon');

  // 3. Source filter
  assertEq(filterAndSortMods(installed, uninstalled, { sourceFilter: 'GitHub' }, null, logHealth, compatCache).map(m => m.id), ['beta', 'gamma', 'iota'], 'Source=GitHub filters GitHub mods');
  assertEq(filterAndSortMods(installed, uninstalled, { sourceFilter: 'Local' }, null, logHealth, compatCache).map(m => m.id), ['eps'], 'Source=Local filters Local mods');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'uninstalled', sourceFilter: 'Unknown' }, null, logHealth, compatCache).map(m => m.id), ['mystery.dll'], 'State=uninstalled + Source=Unknown filters Unknown backup');

  // 4. Needs attention rules (including final verdict & excluding minor runtime errors)
  const attnIds = filterAndSortMods(installed, uninstalled, { needsAttention: true }, null, logHealth, compatCache).map(m => m.id);
  // Expected: beta (UPDATE), gamma (NOMM-HANDOFF), alpha (enabled+logHealth), iota (mismatch), kappa (ERROR), zeta (enabled+likely_broken)
  // Excluded: delta (UP-TO-DATE), eps (LOCAL), eta (disabled+log/broken), theta (NO-REPO + caution + customBuild)
  assertEq(attnIds, ['beta', 'gamma', 'alpha', 'iota', 'kappa', 'zeta'], 'Needs attention matches exact rules and excludes disabled log/compat, caution, custom build, local, NO-REPO');

  // 4b. Test 12: Needs attention uses final verdict (corrected likely_compatible excluded) and excludes minor runtime errors
  const rtLogHealth = {
    alpha: { result: 'minor', errorCount: 2, hasRuntimeErrors: false },
    delta: { result: 'startup_failed', errorCount: 1, hasRuntimeErrors: true }
  };
  const rtCompatCache = {
    'zeta|installed': { targetVersion: '2.0.0', originalVerdict: 'likely_broken', verdict: 'likely_compatible' }
  };
  const rtAttnIds = filterAndSortMods(installed, uninstalled, { needsAttention: true }, null, rtLogHealth, rtCompatCache).map(m => m.id);
  assert(!rtAttnIds.includes('alpha'), 'Test 12: minor runtime errors do not trigger Needs attention');
  assert(rtAttnIds.includes('delta'), 'Test 12: startup_failed triggers Needs attention');
  assert(!rtAttnIds.includes('zeta'), 'Test 12: Needs attention uses final verdict (corrected likely_compatible excluded)');

  // 5. Combined: State + Type + Source + Search + Needs attention
  const combined = filterAndSortMods(installed, uninstalled, {
    stateFilter: 'enabled',
    typeFilter: 'addon',
    sourceFilter: 'GitHub',
    needsAttention: true,
    search: 'devb'
  }, null, logHealth, compatCache);
  assertEq(combined.map(m => m.id), ['beta'], 'State + Type + Source + Search + Needs attention combine with AND');

  // 6. Uninstalled search (name, id, authors)
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'uninstalled', search: 'aero' }, null, logHealth, compatCache).map(m => m.id), ['old.plane'], 'Uninstalled search matches author');
  assertEq(filterAndSortMods(installed, uninstalled, { stateFilter: 'uninstalled', search: 'old.tool' }, null, logHealth, compatCache).map(m => m.id), ['old.tool'], 'Uninstalled search matches id');

  // 7. Version sorting: 1.10.0 after 1.2.0, beta before release, blanks/'-'/'err' last in BOTH directions
  const verTest = [
    { id: 'v1', displayName: 'V1', installedVersion: '1.10.0', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v2', displayName: 'V2', installedVersion: '1.2.0', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v3', displayName: 'V3', installedVersion: '1.0.0', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v4', displayName: 'V4', installedVersion: '1.0.0-beta.1', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v5', displayName: 'BlankA', installedVersion: '', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v6', displayName: 'DashB', installedVersion: '-', status: 'UP-TO-DATE', location: 'enabled-plugin' },
    { id: 'v7', displayName: 'ErrC', installedVersion: 'err', status: 'UP-TO-DATE', location: 'enabled-plugin' }
  ];
  const verAsc = filterAndSortMods(verTest, [], {}, { column: 'installed', dir: 'asc' }, {}, {}).map(m => m.id);
  assertEq(verAsc, ['v4', 'v3', 'v2', 'v1', 'v5', 'v6', 'v7'], 'Version asc: 1.0.0-beta.1 < 1.0.0 < 1.2.0 < 1.10.0, blanks/dash/err last');
  const verDesc = filterAndSortMods(verTest, [], {}, { column: 'installed', dir: 'desc' }, {}, {}).map(m => m.id);
  assertEq(verDesc, ['v1', 'v2', 'v3', 'v4', 'v5', 'v6', 'v7'], 'Version desc: 1.10.0 > 1.2.0 > 1.0.0 > 1.0.0-beta.1, blanks/dash/err STILL last');

  // 8. Status sort order & uninstalled Status sort by lastBackup
  const statusAsc = filterAndSortMods(installed, uninstalled, {}, { column: 'status', dir: 'asc' }, logHealth, compatCache).map(m => m.status);
  assertEq(statusAsc, ['UPDATE', 'NOMM-HANDOFF', 'ERROR', 'NO-REPO', 'LOCAL', 'PINNED', 'UP-TO-DATE', 'UP-TO-DATE', 'UP-TO-DATE', 'UP-TO-DATE'], 'Status asc follows UPDATE, NOMM-HANDOFF, ERROR, NO-REPO, LOCAL, PINNED, UP-TO-DATE');
  const uninstStatusAsc = filterAndSortMods(installed, uninstalled, { stateFilter: 'uninstalled' }, { column: 'status', dir: 'asc' }, {}, {}).map(m => m.id);
  assertEq(uninstStatusAsc, ['old.plane', 'mystery.dll', 'old.tool'], 'Uninstalled Status asc sorts oldest backup first');

  // 9. Three-click sort cycle
  let s = { column: null, dir: null };
  s = nextSortState(s, 'installed');
  assertEq(s, { column: 'installed', dir: 'asc' }, '1st click sets asc');
  s = nextSortState(s, 'installed');
  assertEq(s, { column: 'installed', dir: 'desc' }, '2nd click sets desc');
  s = nextSortState(s, 'installed');
  assertEq(s, { column: null, dir: null }, '3rd click returns to default (null)');

  // 10. Location label for disabled GitHub mod
  assertEq(getLocationLabel({ source: 'GitHub', location: 'disabled', type: 'plugin' }), 'disabled (GH)', 'Disabled GitHub mod label is disabled (GH)');

  // 11. Original input array is never mutated
  assertEq(installed.map(m => m.id), origInstalledOrder, 'Original installed mods array order is not mutated');

  // 12. Uninstall confirmation warning rules
  const WARN_PREFIX = "WARNING: The manager can't download this exact version again. Uninstalling deletes it for good. To keep it, press Cancel and disable it instead.";
  const msgLocal = buildUninstallConfirmMessage(installed.find(m => m.id === 'eps'), installed);
  assert(msgLocal.startsWith(WARN_PREFIX) && msgLocal.includes('without creating a backup') && msgLocal.includes('local\\kept-maps\\'), 'Local mod shows non-redownloadable warning + no-backup + kept-maps text');

  const msgCustom = buildUninstallConfirmMessage(installed.find(m => m.id === 'theta'), installed);
  assert(msgCustom.startsWith(WARN_PREFIX) && msgCustom.includes('1.5.0'), 'Custom build shows warning and installed version');

  const msgMismatch = buildUninstallConfirmMessage(installed.find(m => m.id === 'iota'), installed);
  assert(msgMismatch.startsWith(WARN_PREFIX) && msgMismatch.includes('1.0.0'), 'Version mismatch shows warning and installed version');

  const browseCustomStub = { id: 'theta', displayName: 'Theta Caution Custom', version: '1.5.0' };
  const msgFromBrowse = buildUninstallConfirmMessage(browseCustomStub, installed);
  assert(msgFromBrowse.startsWith(WARN_PREFIX) && msgFromBrowse.includes('1.5.0'), 'Custom build opened from Browse resolves installed record and shows warning');

  const msgNoSource = buildUninstallConfirmMessage({ id: 'orphan', displayName: 'Orphan', source: 'NOMM', repo: '', nomnomVersion: '', installedVersion: '0.4.0' }, []);
  assert(msgNoSource.startsWith(WARN_PREFIX) && msgNoSource.includes('0.4.0'), 'Mod with no repo and no nomnomVersion shows warning');

  const msgNomm = buildUninstallConfirmMessage(installed.find(m => m.id === 'alpha'), installed);
  assert(!msgNomm.includes('WARNING:'), 'Normal NOMM mod does not show warning');

  const msgGh = buildUninstallConfirmMessage(installed.find(m => m.id === 'beta'), installed);
  assert(!msgGh.includes('WARNING:'), 'Normal GitHub mod does not show warning');

  // 13. Uninstall confirmation settingsFiles warning (0, 1, 2, and 7 files)
  const msgCfg0 = buildUninstallConfirmMessage({ id: 'c0', displayName: 'Cfg0', source: 'NOMM', repo: 'o/r', nomnomVersion: '1.0.0', settingsFiles: [] }, []);
  assert(!msgCfg0.includes('settings file'), '0 settings files omits settings-file paragraph');

  const msgCfg1 = buildUninstallConfirmMessage({ id: 'c1', displayName: 'Cfg1', source: 'NOMM', repo: 'o/r', nomnomVersion: '1.0.0', settingsFiles: ['only.cfg'] }, []);
  assert(msgCfg1.includes('1 settings file') && msgCfg1.includes('only.cfg') && !msgCfg1.includes('BepInEx\\config'), '1 settings file names file, uses singular, and does not mention BepInEx\\config');

  const msgCfg2 = buildUninstallConfirmMessage({ id: 'c2', displayName: 'Cfg2', source: 'Local', settingsFiles: ['a.cfg', 'sub\\b.cfg'] }, []);
  assert(msgCfg2.startsWith(WARN_PREFIX) && msgCfg2.includes('2 settings files') && msgCfg2.includes('a.cfg, sub\\b.cfg') && msgCfg2.includes('local\\kept-maps\\'), '2 settings files on Local mod keeps custom/local warning, kept-maps text, and names both .cfg files');

  const msgCfg7 = buildUninstallConfirmMessage({ id: 'c7', displayName: 'Cfg7', source: 'NOMM', repo: 'o/r', nomnomVersion: '1.0.0', settingsFiles: ['f1.cfg', 'f2.cfg', 'f3.cfg', 'f4.cfg', 'f5.cfg', 'f6.cfg', 'f7.cfg'] }, []);
  assert(msgCfg7.includes('7 settings files') && msgCfg7.includes('f1.cfg, f2.cfg, f3.cfg, f4.cfg, f5.cfg') && msgCfg7.includes('and 2 more') && !msgCfg7.includes('f6.cfg'), '7 settings files lists first 5 names and "and 2 more"');

  document.getElementById('test-results').textContent = JSON.stringify(results);
})();
'@

$htmlDoc = @"
<!doctype html>
<html>
<head><meta charset="utf-8"><title>UI Filter/Sort Tests</title></head>
<body>
<pre id="test-results"></pre>
<script>
$logicJs
$testJs
</script>
</body>
</html>
"@

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($harnessPath, $htmlDoc, $utf8NoBom)

$passed = 0
$failed = 0
try {
    $fileUri = ([System.Uri]$harnessPath).AbsoluteUri
    Write-Host "Running UI filter/sort tests in headless browser: $browser" -ForegroundColor Cyan
    $stdoutPath = Join-Path $tempRoot 'stdout.html'
    $stderrPath = Join-Path $tempRoot 'stderr.txt'
    $p = Start-Process -FilePath $browser -ArgumentList @(
        '--headless', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
        "--user-data-dir=`"$profileDir`"", '--dump-dom', "`"$fileUri`""
    ) -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -NoNewWindow -PassThru
    if (-not $p.WaitForExit(20000)) {
        try { $p.Kill() } catch { }
        Write-Host '[FAIL] Headless browser timed out after 20s' -ForegroundColor Red
        exit 1
    }
    $dom = ''
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if (Test-Path -LiteralPath $stdoutPath -PathType Leaf) {
            try {
                $fs = New-Object System.IO.FileStream($stdoutPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                try {
                    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                    $dom = $sr.ReadToEnd()
                    $sr.Dispose()
                } finally {
                    $fs.Dispose()
                }
            } catch { }
            if ($dom -match '</pre>') { break }
        }
        Start-Sleep -Milliseconds 150
    }
    $m = [regex]::Match($dom, '<pre id="test-results">([\s\S]*?)</pre>')
    if (-not $m.Success) {
        Write-Host '[FAIL] Could not extract #test-results from --dump-dom output' -ForegroundColor Red
        if (Test-Path -LiteralPath $stderrPath -PathType Leaf) {
            try {
                $fsErr = New-Object System.IO.FileStream($stderrPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                try {
                    $srErr = New-Object System.IO.StreamReader($fsErr, [System.Text.Encoding]::UTF8)
                    $errPreview = ($srErr.ReadToEnd() -split "`n" | Select-Object -First 8) -join "`n"
                    $srErr.Dispose()
                    if ($errPreview) { Write-Host $errPreview -ForegroundColor DarkGray }
                } finally { $fsErr.Dispose() }
            } catch { }
        }
        exit 1
    }
    $jsonText = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value).Trim()
    $parsed = $jsonText | ConvertFrom-Json
    $items = if ($parsed -is [System.Array]) { $parsed } else { @($parsed) }
    foreach ($it in $items) {
        if ($it.pass) {
            $passed++
            Write-Host "  [PASS] $($it.msg)" -ForegroundColor Green
        } else {
            $failed++
            Write-Host "  [FAIL] $($it.msg)" -ForegroundColor Red
        }
    }
    Write-Host ''
    Write-Host ("=== UI Filter/Sort Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
    if ($failed -gt 0 -or $passed -eq 0) { exit 1 }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
