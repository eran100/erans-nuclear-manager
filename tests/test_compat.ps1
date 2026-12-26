Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ToolDir = Split-Path -Parent $PSScriptRoot
$UpdaterScript = Join-Path $ToolDir 'nomm_gh_updater.ps1'
$CompatScript  = Join-Path $ToolDir 'nomm_compat_scanner.ps1'

. $UpdaterScript -LibraryOnly
if (Test-Path -LiteralPath $CompatScript) {
    . $CompatScript
}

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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-compat-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

try {
    Write-Host '1. Game Environment Profile & BepInEx LogOutput.log Health Parser' -ForegroundColor Cyan
    $fakeGame = Join-Path $tempRoot 'FakeGame'
    New-Item -ItemType Directory -Path (Join-Path $fakeGame 'NuclearOption_Data\Managed') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $fakeGame 'BepInEx\core') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $fakeGame 'BepInEx\plugins\BrokenMod') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $fakeGame 'BepInEx\plugins\HealthyMod') -Force | Out-Null

    [System.IO.File]::WriteAllText((Join-Path $fakeGame 'NuclearOption.exe'), 'fake-exe')
    [System.IO.File]::WriteAllText((Join-Path $fakeGame 'build-hash.txt'), "abc123def456`n")
    # Synthetic globalgamemanagers snippet containing Unity version & game version
    $ggmBytes = [System.Text.Encoding]::ASCII.GetBytes("header`0Shockfront`0Nuclear Option`0`00.35.2`0`06000.3.28f1`0tail")
    [System.IO.File]::WriteAllBytes((Join-Path $fakeGame 'NuclearOption_Data\globalgamemanagers'), $ggmBytes)

    $logContent = @"
[Message:   BepInEx] BepInEx 5.4.23.4 - NuclearOption (12/18/2026 12:24:21 AM)
[Info   :   BepInEx] Running under Unity v6000.3.28.9373741
[Info   :   BepInEx] Loading [HealthyMod 1.0.0]
[Info   :   BepInEx] Loading [BrokenMod 0.9.0]
[Error  :   BepInEx] Error loading [BrokenMod]: System.MissingMethodException: Method not found: void Aircraft.OldFire()
  at BrokenMod.Plugin.Awake () [0x00000]
[Error  : BrokenMod] HarmonyLib.HarmonyException: Patching exception in method null
"@
    $logPath = Join-Path $fakeGame 'BepInEx\LogOutput.log'
    [System.IO.File]::WriteAllText($logPath, $logContent)

    $prof = Get-GameEnvironmentProfile -GameDir $fakeGame
    Assert-Equal '0.35.2' $prof.gameVersion 'Extracts gameVersion from globalgamemanagers'
    Assert-Equal '6000.3.28.9373741' $prof.unityVersion 'Extracts unityVersion from LogOutput.log'
    Assert-Equal 6000 $prof.unityMajor 'Extracts unityMajor = 6000'
    Assert-Equal '5.4.23.4' $prof.bepInExVersion 'Extracts bepInExVersion from LogOutput.log'
    Assert-Equal 'abc123def456' $prof.buildHash 'Extracts buildHash from build-hash.txt'
    Assert-Equal $false $prof.hasMonoCecil 'Reports hasMonoCecil = false when Mono.Cecil.dll missing'

    # Hold LogOutput.log open with ReadWrite sharing (simulating running game) — verify Read-TextFileShared does not lock/fail
    $lockStream = [System.IO.FileStream]::new($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
    try {
        $sharedText = Read-TextFileShared -Path $logPath -MaxBytes 16384
        Assert-True (-not [string]::IsNullOrWhiteSpace($sharedText) -and $sharedText -match 'BepInEx 5\.4\.23\.4') 'Read-TextFileShared reads LogOutput.log while held open by game'
    } finally {
        $lockStream.Dispose()
    }

    Write-Host '2. UnityFS Header Parser & Mono.Cecil Binary / Harmony / IL / Conflict Scanner' -ForegroundColor Cyan
    # 2a. UnityFS header parsing (Unity 2019 mismatch vs Unity 2022 LTS backward-compatible vs Unity 6000 match)
    $ufs2019 = New-Object 'System.Collections.Generic.List[byte]'
    $ufs2019.AddRange([System.Text.Encoding]::ASCII.GetBytes("UnityFS"))
    $ufs2019.Add(0)
    $ufs2019.AddRange([byte[]]@(0, 0, 0, 7)) # format version big-endian 7
    $ufs2019.AddRange([System.Text.Encoding]::ASCII.GetBytes("5.x.x"))
    $ufs2019.Add(0)
    $ufs2019.AddRange([System.Text.Encoding]::ASCII.GetBytes("2019.4.40f1"))
    $ufs2019.Add(0)
    $h2019 = Get-UnityFsHeaderFromBytes -Bytes ($ufs2019.ToArray()) -SourceName 'ancient_jet.nobp'
    Assert-True ($null -ne $h2019) 'Parses UnityFS 2019 header'
    Assert-Equal '2019.4.40f1' $h2019.generatorVersion 'Extracts UnityFS generatorVersion 2019.4.40f1'
    Assert-Equal 2019 $h2019.unityMajor 'Extracts UnityFS unityMajor 2019'

    $ufs2022 = New-Object 'System.Collections.Generic.List[byte]'
    $ufs2022.AddRange([System.Text.Encoding]::ASCII.GetBytes("UnityFS"))
    $ufs2022.Add(0)
    $ufs2022.AddRange([byte[]]@(0, 0, 0, 7))
    $ufs2022.AddRange([System.Text.Encoding]::ASCII.GetBytes("5.x.x"))
    $ufs2022.Add(0)
    $ufs2022.AddRange([System.Text.Encoding]::ASCII.GetBytes("2022.3.42f1"))
    $ufs2022.Add(0)
    $h2022 = Get-UnityFsHeaderFromBytes -Bytes ($ufs2022.ToArray()) -SourceName 'lts_jet.nobp'
    Assert-Equal 2022 $h2022.unityMajor 'Extracts UnityFS unityMajor 2022'

    $ufs6000 = New-Object 'System.Collections.Generic.List[byte]'
    $ufs6000.AddRange([System.Text.Encoding]::ASCII.GetBytes("UnityFS"))
    $ufs6000.Add(0)
    $ufs6000.AddRange([byte[]]@(0, 0, 0, 7))
    $ufs6000.AddRange([System.Text.Encoding]::ASCII.GetBytes("5.x.x"))
    $ufs6000.Add(0)
    $ufs6000.AddRange([System.Text.Encoding]::ASCII.GetBytes("6000.3.28f1"))
    $ufs6000.Add(0)
    $h6000 = Get-UnityFsHeaderFromBytes -Bytes ($ufs6000.ToArray()) -SourceName 'new_jet.nobp'
    Assert-Equal 6000 $h6000.unityMajor 'Extracts UnityFS unityMajor 6000'

    # 2b. Graceful degradation when Mono.Cecil.dll is absent (2019 flagged, 2022 LTS allowed on Unity 6)
    $noCecilDir = Join-Path $tempRoot 'NoCecilMod'
    New-Item -ItemType Directory -Path $noCecilDir -Force | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $noCecilDir 'ancient_jet.nobp'), $ufs2019.ToArray())
    [System.IO.File]::WriteAllBytes((Join-Path $noCecilDir 'lts_jet.nobp'), $ufs2022.ToArray())
    $noCecilScan = Invoke-ModBinaryScan -ScanDir $noCecilDir -GameProfile $prof -LiveIndex $null -ModMeta @{
        dependencies      = @('com.nikkorap.blueprinter')
        incompatibilities = @('BrokenMod')
    } -InstalledMods @(
        [pscustomobject]@{ Id = 'BrokenMod'; IsEnabled = $true; InstalledVersion = '1.0.0'; FolderPath = (Join-Path $fakeGame 'BepInEx\plugins\BrokenMod') }
    )
    Assert-Equal $false $noCecilScan.monoCecilUsed 'Degrades gracefully without Mono.Cecil'
    Assert-True (-not [string]::IsNullOrWhiteSpace($noCecilScan.cecilNote)) 'Provides cecilNote when Mono.Cecil missing'
    Assert-Equal 1 @($noCecilScan.unityMismatches).Count 'Flags pre-2022 UnityFS mismatch while allowing Unity 2022.3 LTS on Unity 6'
    Assert-Equal 1 @($noCecilScan.missingDependencies).Count 'Still detects missing dependency without Mono.Cecil'
    Assert-Equal 1 @($noCecilScan.incompatibilities).Count 'Still detects enabled incompatibility without Mono.Cecil'

    # 2c. Full Mono.Cecil scan against real Mono.Cecil.dll with synthetic v1->v2 Assembly-CSharp
    $realGameDir = Split-Path -Parent $ToolDir
    $realCecil = Join-Path $realGameDir 'BepInEx\core\Mono.Cecil.dll'
    if (Test-Path -LiteralPath $realCecil) {
        $cecilWork = Join-Path $tempRoot 'CecilWork'
        $mockGame  = Join-Path $cecilWork 'MockGame'
        $mockManaged = Join-Path $mockGame 'NuclearOption_Data\Managed'
        $mockCore    = Join-Path $mockGame 'BepInEx\core'
        $mockPlugA   = Join-Path $mockGame 'BepInEx\plugins\OtherMod'
        $mockTarget  = Join-Path $cecilWork 'TargetMod'
        New-Item -ItemType Directory -Path $mockManaged,$mockCore,$mockPlugA,$mockTarget -Force | Out-Null
        Copy-Item -LiteralPath $realCecil -Destination (Join-Path $mockCore 'Mono.Cecil.dll') -Force

        # Compile v1 Assembly-CSharp (has Aircraft.OldFire and Aircraft.KeepMethod)
        $asmV1 = Join-Path $cecilWork 'Assembly-CSharp.dll'
        Add-Type -OutputAssembly $asmV1 -OutputType Library -TypeDefinition @"
public class Aircraft {
    public void OldFire() {}
    public void KeepMethod() {}
    public void SharedPatchTarget() {}
}
"@
        # Minimal HarmonyLib + BepInEx stub DLL for compilation
        $stubDll = Join-Path $cecilWork 'Stubs.dll'
        Add-Type -OutputAssembly $stubDll -OutputType Library -TypeDefinition @"
using System;
namespace HarmonyLib {
    [AttributeUsage(AttributeTargets.Class | AttributeTargets.Method, AllowMultiple = true)]
    public class HarmonyPatch : Attribute {
        public HarmonyPatch(Type t, string methodName) {}
    }
    [AttributeUsage(AttributeTargets.Method)]
    public class HarmonyTranspiler : Attribute {}
    public static class AccessTools {
        public static object Method(Type t, string name) { return null; }
    }
}
namespace BepInEx {
    [AttributeUsage(AttributeTargets.Class, AllowMultiple = true)]
    public class BepInDependency : Attribute {
        public BepInDependency(string guid) {}
    }
}
"@
        # Compile OtherMod.dll (already installed, patches Aircraft.SharedPatchTarget)
        Add-Type -OutputAssembly (Join-Path $mockPlugA 'OtherMod.dll') -OutputType Library -ReferencedAssemblies @($asmV1, $stubDll) -TypeDefinition @"
using HarmonyLib;
[HarmonyPatch(typeof(Aircraft), "SharedPatchTarget")]
public class OtherPatch {
    public static void Prefix() {}
}
"@
        # Compile TargetMod.dll against v1 Assembly-CSharp (calls OldFire, patches RemovedPatch + SharedPatchTarget, has Transpiler, AccessTools missing reflection, BepInDependency missing)
        $targetDllPath = Join-Path $mockTarget 'TargetMod.dll'
        Add-Type -OutputAssembly $targetDllPath -OutputType Library -ReferencedAssemblies @($asmV1, $stubDll) -TypeDefinition @"
using HarmonyLib;
using BepInEx;
[BepInDependency("com.missing.req")]
public class TargetPlugin {
    public void Run(Aircraft a) {
        a.OldFire();
        a.KeepMethod();
        var m = AccessTools.Method(typeof(Aircraft), "GoneReflectMethod");
    }
}
[HarmonyPatch(typeof(Aircraft), "RemovedPatchMethod")]
public class BrokenPatch {
    [HarmonyTranspiler]
    public static void Transpiler() {}
}
[HarmonyPatch(typeof(Aircraft), "SharedPatchTarget")]
public class OverlapPatch {
    public static void Postfix() {}
}
"@
        # Now compile v2 Assembly-CSharp into MockGame\NuclearOption_Data\Managed (OldFire removed!)
        Add-Type -OutputAssembly (Join-Path $mockManaged 'Assembly-CSharp.dll') -OutputType Library -TypeDefinition @"
public class Aircraft {
    public void KeepMethod() {}
    public void SharedPatchTarget() {}
}
"@
        # Also place a pre-2022 Unity 2019 .nobp bundle in TargetMod
        [System.IO.File]::WriteAllBytes((Join-Path $mockTarget 'jet.nobp'), $ufs2019.ToArray())

        $mockInstalled = @(
            [pscustomobject]@{ Id = 'OtherMod'; IsEnabled = $true; InstalledVersion = '1.0.0'; FolderPath = $mockPlugA }
        )
        $mockProf = [pscustomobject]@{
            gameVersion = '0.35.2'; unityVersion = '6000.3.28f1'; unityMajor = 6000
            bepInExVersion = '5.4.23.4'; buildHash = 'test'; gameExeLastWriteUtc = ''
            hasMonoCecil = $true; managedDir = $mockManaged; monoCecilPath = (Join-Path $mockCore 'Mono.Cecil.dll')
        }
        $liveIdx = Get-LiveAssemblyIndex -GameDir $mockGame -MonoCecilPath $mockProf.monoCecilPath -InstalledMods $mockInstalled
        Assert-True $liveIdx.loaded 'Get-LiveAssemblyIndex loaded Assembly-CSharp.dll via Mono.Cecil'

        $binRes = Invoke-ModBinaryScan -ScanDir $mockTarget -GameProfile $mockProf -LiveIndex $liveIdx -ModMeta @{ id = 'TargetMod' } -InstalledMods $mockInstalled
        Assert-True $binRes.monoCecilUsed 'Invoke-ModBinaryScan used Mono.Cecil'
        Assert-True (@($binRes.missingMembers | Where-Object { $_ -like '*Aircraft*OldFire*' }).Count -ge 1) 'Detects missing Aircraft.OldFire member reference'
        Assert-True (@($binRes.brokenHarmonyPatches | Where-Object { $_ -like '*Aircraft*RemovedPatchMethod*' }).Count -ge 1) 'Detects broken HarmonyPatch target'
        Assert-True (@($binRes.transpilers).Count -ge 1) 'Detects HarmonyTranspiler'
        Assert-True (@($binRes.missingReflectionTargets | Where-Object { $_ -like '*GoneReflectMethod*' }).Count -ge 1) 'Detects missing AccessTools.Method reflection target'
        Assert-True (@($binRes.missingDependencies | Where-Object { $_ -like '*com.missing.req*' }).Count -ge 1) 'Detects missing BepInDependency'
        Assert-True (@($binRes.harmonyOverlaps | Where-Object { $_ -like '*SharedPatchTarget*' -and $_ -like '*OtherMod*' }).Count -ge 1) 'Detects cross-mod Harmony patch overlap with OtherMod'
        Assert-Equal 1 @($binRes.unityMismatches).Count 'Detects UnityFS 2022 vs 6000 mismatch'

        # 2d. Same-author Harmony overlap (same GitHub owner) is informational, NOT a structural warning
        $sameAuthorInstalled = @(
            [pscustomobject]@{ Id = 'aryx.weaponpack'; GitHubOwner = 'Aryx3D'; IsEnabled = $true; InstalledVersion = '1.0.0'; FolderPath = $mockPlugA }
        )
        $sameAuthorIdx = Get-LiveAssemblyIndex -GameDir $mockGame -MonoCecilPath $mockProf.monoCecilPath -InstalledMods $sameAuthorInstalled
        $sameAuthBin = Invoke-ModBinaryScan -ScanDir $mockTarget -GameProfile $mockProf -LiveIndex $sameAuthorIdx -ModMeta @{ id = 'aryx.f22e'; repo = 'Aryx3D/Aryx-F-22E' } -InstalledMods $sameAuthorInstalled
        Assert-Equal 0 @($sameAuthBin.harmonyOverlaps).Count 'Same-author Harmony overlap does NOT populate structural harmonyOverlaps'
        Assert-True (@($sameAuthBin.sameAuthorHarmonyOverlaps | Where-Object { $_ -like '*aryx.weaponpack*' }).Count -ge 1) 'Same-author Harmony overlap recorded as informational note'
    }

    Write-Host '3. Deterministic Verdict Floor, Pending-Update Log Rule & AI Client' -ForegroundColor Cyan
    $cleanBin = [pscustomobject]@{
        monoCecilUsed = $true; cecilNote = ''; dllCount = 1
        missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @()
        transpilers = @(); missingReflectionTargets = @(); unresolvedReflectionCount = 0
        unityBundles = @(); unityMismatches = @(); missingDependencies = @()
        incompatibilities = @(); harmonyOverlaps = @()
    }
    $crashingLog = [pscustomobject]@{
        modId = 'BrokenMod'; result = 'startup_failed'; startupFailureCount = 1; playerLogChecked = $true
        hasRuntimeErrors = $true; errorCount = 2; criticalCount = 1
        firstError = 'MissingMethodException: Aircraft.OldFire'; firstErrorLog = 'Player.log'
        snippets = @('[Player.log] MissingMethodException: Aircraft.OldFire')
    }
    $freshGh = [pscustomobject]@{
        releaseTag = '1.1.0'; releasePublishedUtc = '2026-12-25T10:00:00Z'; releasePredatesGame = $false
        releaseNotes = 'Fixed for 0.35'; openIssues = @(); readmeExcerpt = ''
    }

    # 3a. Pending update must NOT lock to likely_broken due to old installed version's LogOutput.log errors
    $detUpdate = Resolve-DeterministicCompatVerdict -BinaryScan $cleanBin -LogHealth $crashingLog -GitHubSignals $freshGh -GameProfile $prof -ModMeta @{ gameVersion = '0.35.2' } -TargetMode 'update'
    Assert-Equal 'likely_compatible' $detUpdate.verdict 'Pending update with clean binary is likely_compatible despite old log errors'
    Assert-Equal 'likely_compatible' $detUpdate.minAllowedVerdict 'Pending update floor is not locked by old log errors'
    Assert-Equal 1 @($detUpdate.historicalLogErrors).Count 'Old log errors preserved as historical context for pending update'

    # 3b. Scanning the currently installed crashing mod DOES lock to likely_broken
    $detInstalled = Resolve-DeterministicCompatVerdict -BinaryScan $cleanBin -LogHealth $crashingLog -GitHubSignals $freshGh -GameProfile $prof -ModMeta @{ gameVersion = '0.35.2' } -TargetMode 'installed'
    Assert-Equal 'likely_broken' $detInstalled.verdict 'Installed crashing mod is likely_broken'
    Assert-Equal 'likely_broken' $detInstalled.minAllowedVerdict 'Installed crashing mod floors at likely_broken'

    # 3c. Three-tier AI severity floor + markdown-fenced JSON parsing
    $mockAiCfg = [pscustomobject]@{ aiProvider = 'commandcode'; aiBaseUrl = 'https://api.commandcode.ai/provider/v1'; aiModel = 'goat-fast' }
    $fencedOk = {
        param($Url, $Headers, $BodyJson)
        return '{"choices":[{"message":{"content":"```json\n{\"verdict\":\"likely_compatible\",\"confidence\":\"high\",\"summary\":\"Looks fine to me.\",\"risks\":[\"One risk\"],\"recommendations\":[\"One tip\"]}\n```"}}]}'
    }

    # Hard failure cannot be downgraded by AI
    $aiHard = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detInstalled -Config $mockAiCfg -ApiKey 'test-key' -HttpPostOverride $fencedOk
    Assert-Equal 'likely_broken' $aiHard.verdict 'AI cannot downgrade hard failure to likely_compatible'
    Assert-Equal 'ok' $aiHard.aiStatus 'Fenced JSON parses cleanly with aiStatus = ok'

    # Structural warning (UnityFS mismatch) floors at caution
    $structBin = [pscustomobject]@{
        monoCecilUsed = $true; cecilNote = ''; dllCount = 1
        missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @()
        transpilers = @(); missingReflectionTargets = @(); unresolvedReflectionCount = 0
        unityBundles = @(); unityMismatches = @('jet.nobp built for Unity 2022.3.42f1'); missingDependencies = @()
        incompatibilities = @(); harmonyOverlaps = @()
    }
    $detStruct = Resolve-DeterministicCompatVerdict -BinaryScan $structBin -LogHealth $null -GitHubSignals $freshGh -GameProfile $prof -ModMeta @{ gameVersion = '0.35.2' } -TargetMode 'catalog'
    Assert-Equal 'caution' $detStruct.minAllowedVerdict 'Structural warning sets minAllowedVerdict = caution'
    $aiStruct = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detStruct -Config $mockAiCfg -ApiKey 'test-key' -HttpPostOverride $fencedOk
    Assert-Equal 'caution' $aiStruct.verdict 'AI cannot downgrade structural UnityFS warning to likely_compatible'

    # Soft heuristic only (older patch gameVersion 0.35.0 vs 0.35.2) CAN be cleared by AI to likely_compatible
    $detSoft = Resolve-DeterministicCompatVerdict -BinaryScan $cleanBin -LogHealth $null -GitHubSignals $freshGh -GameProfile $prof -ModMeta @{ gameVersion = '0.35.0' } -TargetMode 'catalog'
    Assert-Equal 'caution' $detSoft.verdict 'Soft heuristic alone gives deterministic caution'
    Assert-Equal 'likely_compatible' $detSoft.minAllowedVerdict 'Soft heuristic leaves minAllowedVerdict = likely_compatible'
    $aiSoft = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detSoft -Config $mockAiCfg -ApiKey 'test-key' -HttpPostOverride $fencedOk
    Assert-Equal 'likely_compatible' $aiSoft.verdict 'AI can clear soft staleness warning to likely_compatible'

    # Older meta.json gameVersion (0.34.2) + Blueprinter 2.0.1 is a soft warning (overridable if README/release notes prove 0.35 support)
    $detOldMinor = Resolve-DeterministicCompatVerdict -BinaryScan $cleanBin -LogHealth $null -GitHubSignals $freshGh -GameProfile $prof -ModMeta @{ gameVersion = '0.34.2'; blueprinterTargetVersion = '2.0.1' } -TargetMode 'installed'
    Assert-Equal 'caution' $detOldMinor.verdict 'Older meta.json gameVersion (0.34.2) + Blueprinter 2.0.1 gives deterministic caution'
    Assert-Equal 'likely_compatible' $detOldMinor.minAllowedVerdict 'Stale meta.json leaves minAllowedVerdict = likely_compatible so AI can verify via README/release notes'
    Assert-True (@($detOldMinor.softWarnings).Count -ge 2) 'Records soft warnings for both 0.34.2 gameVersion and Blueprinter 2.0.1'

    # AI can escalate likely_compatible to caution based on community issues
    $escalateAi = {
        param($Url, $Headers, $BodyJson)
        return '{"choices":[{"message":{"content":"{\"verdict\":\"caution\",\"confidence\":\"medium\",\"summary\":\"Users report HUD glitch on 0.35.\",\"risks\":[\"HUD issue\"],\"recommendations\":[\"Backup first\"]}"}}]}'
    }
    $aiEsc = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detUpdate -Config $mockAiCfg -ApiKey 'test-key' -HttpPostOverride $escalateAi
    Assert-Equal 'caution' $aiEsc.verdict 'AI can escalate likely_compatible to caution'

    # No-key graceful fallback
    $aiSkipped = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detStruct -Config $mockAiCfg -ApiKey ''
    Assert-Equal 'skipped' $aiSkipped.aiStatus 'Empty AI key returns aiStatus = skipped'
    Assert-Equal 'caution' $aiSkipped.verdict 'Skipped AI preserves deterministic verdict'

    # Single-element array JSON serialization check (PS 5.1 unwrapping defense)
    $jsonOut = ($aiHard | ConvertTo-Json -Depth 10)
    Assert-True ($jsonOut -match '"risks"\s*:\s*\[') 'Single-item risks serializes as JSON array'
    Assert-True ($jsonOut -match '"recommendations"\s*:\s*\[') 'Single-item recommendations serializes as JSON array'
    $detJson = ($detStruct | ConvertTo-Json -Depth 10)
    Assert-True ($detJson -match '"structuralWarnings"\s*:\s*\[') 'Single-item structuralWarnings serializes as JSON array'

    # 3d. Get-AiProviderModels returns a flat 1D string array (never nested [[...]])
    $mockModels = [object[]]@(Get-AiProviderModels -BaseUrl 'https://api.commandcode.ai/provider/v1' -ApiKey 'k' -HttpGetOverride {
        param($u, $k)
        return '{"data":[{"id":"claude-sonnet-5-6"},{"id":"claude-sonnet-5-5"}]}'
    })
    Assert-Equal 2 $mockModels.Count 'Get-AiProviderModels returns flat 2-item array'
    Assert-Equal 'claude-sonnet-5-6' $mockModels[0] 'First model is plain string, not nested array'
    $mJson = ([ordered]@{ models = $mockModels } | ConvertTo-Json -Depth 5 -Compress)
    Assert-Equal '{"models":["claude-sonnet-5-6","claude-sonnet-5-5"]}' $mJson 'Models serialize as flat JSON string array'

    # 3e. Command Code GOAT default (deepseek/deepseek-v4.1-flash), Session-Id header, reasoning_effort=low, and automatic backup (meta/muse-ember-1.1)
    $ccBlankCfg = [pscustomobject]@{ aiProvider = 'commandcode'; aiBaseUrl = 'https://api.commandcode.ai/provider/v1'; aiModel = '' }
    $calls = New-Object 'System.Collections.Generic.List[object]'
    $fallbackMock = {
        param($Url, $Headers, $BodyJson)
        $b = $BodyJson | ConvertFrom-Json
        $calls.Add([pscustomobject]@{ Url = $Url; SessionId = $Headers['CommandCode-Session-Id']; Model = $b.model; Reasoning = $b.reasoning_effort })
        if ($b.model -eq 'deepseek/deepseek-v4.1-flash') { throw '503 upstream busy' }
        return '{"choices":[{"message":{"content":"{\"verdict\":\"likely_compatible\",\"confidence\":\"high\",\"summary\":\"Backup succeeded.\",\"risks\":[],\"recommendations\":[\"Go ahead\"]}"}}]}'
    }
    $aiFb = Invoke-CompatAiAnalysis -Payload @{ test = 1 } -Deterministic $detUpdate -Config $ccBlankCfg -ApiKey 'cc-key' -HttpPostOverride $fallbackMock
    Assert-Equal 2 $calls.Count 'Command Code GOAT tries default DeepSeek then falls back to Muse Ember 1.1'
    Assert-Equal 'deepseek/deepseek-v4.1-flash' $calls[0].Model 'Default GOAT model is deepseek/deepseek-v4.1-flash'
    Assert-Equal 'low' $calls[0].Reasoning 'Sends reasoning_effort = low for DeepSeek V4.1 Flash'
    Assert-True (-not [string]::IsNullOrWhiteSpace($calls[0].SessionId)) 'Sends mandatory CommandCode-Session-Id header'
    Assert-Equal 'meta/muse-ember-1.1' $aiFb.modelUsed 'Automatically falls back to meta/muse-ember-1.1'
    Assert-Equal 'ok' $aiFb.aiStatus 'Fallback returns aiStatus = ok'

    Write-Host '4. Persistent Compatibility Cache & Auto-Invalidation' -ForegroundColor Cyan
    $cacheToolDir = Join-Path $tempRoot 'CacheTool'
    New-Item -ItemType Directory -Path $cacheToolDir -Force | Out-Null
    $fp1 = Get-CompatGameFingerprint -GameProfile $prof
    $sampleRep = [pscustomobject]@{
        modId = 'aryx.f22e'; targetMode = 'installed'; targetVersion = '1.0.4'
        verdict = 'likely_compatible'; scannedAtUtc = '2026-12-25T14:00:00Z'; summary = 'All good'
    }
    Save-CompatScanResult -ToolDataDir $cacheToolDir -Report $sampleRep -GameFingerprint $fp1
    $loaded1 = Get-ValidCompatCache -ToolDataDir $cacheToolDir -GameDir $fakeGame
    Assert-True ($loaded1.entries.Contains('aryx.f22e|installed')) 'Saved compat result returned when game build matches'
    Assert-Equal '1.0.4' $loaded1.entries['aryx.f22e|installed'].targetVersion 'Saved compat entry preserves targetVersion'

    # Simulate game update (change build-hash.txt) -> cached result must disappear automatically
    [System.IO.File]::WriteAllText((Join-Path $fakeGame 'build-hash.txt'), "newbuild999999`n")
    $loadedAfterPatch = Get-ValidCompatCache -ToolDataDir $cacheToolDir -GameDir $fakeGame
    Assert-True (-not $loadedAfterPatch.entries.Contains('aryx.f22e|installed')) 'Saved compat result auto-invalidates when game build changes'

    # Persistent JSONL scan history log
    Write-CompatScanLog -ToolDataDir $cacheToolDir -Report $sampleRep -GameFingerprint $fp1
    $logFile = Get-CompatLogPath -ToolDataDir $cacheToolDir
    Assert-True (Test-Path -LiteralPath $logFile) 'Write-CompatScanLog creates local\logs\compat_scans.jsonl'
    $logLines = @([System.IO.File]::ReadAllLines($logFile) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Assert-Equal 1 $logLines.Count 'compat_scans.jsonl contains 1 JSONL record'
    $parsedLog = $logLines[0] | ConvertFrom-Json
    Assert-Equal 'aryx.f22e' $parsedLog.modId 'Log record preserves modId'
    Assert-Equal 'likely_compatible' $parsedLog.verdict 'Log record preserves verdict'
    Assert-Equal $fp1 $parsedLog.gameFingerprint 'Log record preserves gameFingerprint'

    Write-Host '5. Remote Catalog Download Scan (Invoke-ModCompatibilityScan targetMode=catalog)' -ForegroundColor Cyan
    $catZipSrc = Join-Path $tempRoot 'cat-zip-src'
    New-Item -ItemType Directory -Path $catZipSrc -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $catZipSrc 'README.txt'), 'Mock Ornithopter package', (New-Object System.Text.UTF8Encoding($false)))
    $catZipPath = Join-Path $tempRoot 'Ornithopter.zip'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($catZipSrc, $catZipPath)
    $zipBytes = [System.IO.File]::ReadAllBytes($catZipPath)

    $dlListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $dlListener.Start()
    $dlPort = $dlListener.LocalEndpoint.Port
    $dlServerPs = [powershell]::Create()
    $null = $dlServerPs.AddScript({
        param($listener, $payloadBytes)
        try {
            $client = $listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $buf = New-Object byte[] 4096
                $null = $stream.Read($buf, 0, $buf.Length)
                $hdr = "HTTP/1.1 200 OK`r`nContent-Type: application/zip`r`nContent-Length: $($payloadBytes.Length)`r`nConnection: close`r`n`r`n"
                $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($hdr)
                $stream.Write($hdrBytes, 0, $hdrBytes.Length)
                $stream.Write($payloadBytes, 0, $payloadBytes.Length)
                $stream.Flush()
            } finally {
                $client.Close()
            }
        } finally {
            $listener.Stop()
        }
    }).AddArgument($dlListener).AddArgument($zipBytes)
    $dlAsync = $dlServerPs.BeginInvoke()
    try {
        $catDataDir = Join-Path $tempRoot 'CatScanData'
        New-Item -ItemType Directory -Path $catDataDir -Force | Out-Null
        $catReport = Invoke-ModCompatibilityScan -GameDir $mockGame -ToolDataDir $catDataDir -PlayerLogPath (Join-Path $tempRoot 'no_player.log') -GameRunningOverride $false -Request @{
            modId         = 'ornithopter'
            targetMode    = 'catalog'
            displayName   = 'Ornithopter'
            downloadUrl   = "http://127.0.0.1:$dlPort/Ornithopter.zip"
            targetVersion = '1.7.1'
        }
        Assert-True ($null -ne $catReport) 'Catalog scan downloads, extracts, and returns report'
        Assert-Equal 'catalog' $catReport.targetMode 'Catalog scan report preserves targetMode=catalog'
        Assert-Equal 'ornithopter' $catReport.modId 'Catalog scan report preserves modId'
        $scanTmpDir = Join-Path $catDataDir 'local\scan-tmp'
        $leftovers = @(if (Test-Path -LiteralPath $scanTmpDir) { Get-ChildItem -LiteralPath $scanTmpDir })
        Assert-Equal 0 $leftovers.Count 'Catalog scan cleans up temporary scan-tmp folder'
    } finally {
        try { $dlListener.Stop() } catch {}
        try { $dlServerPs.EndInvoke($dlAsync) | Out-Null } catch {}
        $dlServerPs.Dispose()
    }

    Write-Host '6. Exact Mod Identity, Player.log Attribution, Runtime Memory & Shared Verdict Rules' -ForegroundColor Cyan
    $realGameDir2 = Split-Path -Parent $ToolDir
    $realCecil2 = Join-Path $realGameDir2 'BepInEx\core\Mono.Cecil.dll'
    if (Test-Path -LiteralPath $realCecil2) {
        $rtWork = Join-Path $tempRoot 'RuntimeWork'
        $rtGame = Join-Path $rtWork 'Game'
        $rtData = Join-Path $rtWork 'Data'
        $rtCore = Join-Path $rtGame 'BepInEx\core'
        $rtManaged = Join-Path $rtGame 'NuclearOption_Data\Managed'
        $rtPlugs = Join-Path $rtGame 'BepInEx\plugins'
        $rtDis = Join-Path $rtGame 'BepInEx\disabledPlugins'
        New-Item -ItemType Directory -Path $rtCore,$rtManaged,$rtPlugs,$rtDis,$rtData -Force | Out-Null
        Copy-Item -LiteralPath $realCecil2 -Destination (Join-Path $rtCore 'Mono.Cecil.dll') -Force
        [System.IO.File]::WriteAllText((Join-Path $rtGame 'NuclearOption.exe'), 'exe')
        [System.IO.File]::WriteAllText((Join-Path $rtGame 'build-hash.txt'), "build-v1`n")

        # Compile BepInPlugin stub + v1/v2 game assemblies
        $bepStub = Join-Path $rtWork 'BepStub.dll'
        Add-Type -OutputAssembly $bepStub -OutputType Library -TypeDefinition @"
using System;
namespace BepInEx {
    [AttributeUsage(AttributeTargets.Class)]
    public class BepInPlugin : Attribute {
        public BepInPlugin(string guid, string name, string version) {}
    }
}
namespace HarmonyLib {
    [AttributeUsage(AttributeTargets.Class | AttributeTargets.Method, AllowMultiple = true)]
    public class HarmonyPatch : Attribute {
        public HarmonyPatch(Type t, string methodName) {}
    }
}
"@
        $rtAsmV1Dir = Join-Path $rtWork 'v1'
        New-Item -ItemType Directory -Path $rtAsmV1Dir -Force | Out-Null
        $rtAsmV1 = Join-Path $rtAsmV1Dir 'Assembly-CSharp.dll'
        Add-Type -OutputAssembly $rtAsmV1 -OutputType Library -TypeDefinition @"
public class MapDetails {
    public string PrefabName;
    public void KeepApi() {}
    public void RemovedApi() {}
}
public class MapLoader {
    public void LoadBuiltinMap() {}
}
"@
        Add-Type -OutputAssembly (Join-Path $rtManaged 'Assembly-CSharp.dll') -OutputType Library -TypeDefinition @"
public class MapDetails {
    public void KeepApi() {}
}
public class MapLoader {
    public void LoadBuiltinMap() {}
}
"@

        # Mod 1: NOCustomMaps folder containing plugin named "Custom Maps" v1.5.1 (uses RemovedApi only in a non-startup button method)
        $dirCustomMaps = Join-Path $rtPlugs 'NOCustomMaps'
        New-Item -ItemType Directory -Path $dirCustomMaps -Force | Out-Null
        $dllCustomMaps = Join-Path $dirCustomMaps 'CustomMaps.dll'
        Add-Type -OutputAssembly $dllCustomMaps -OutputType Library -ReferencedAssemblies @($bepStub, $rtAsmV1) -TypeDefinition @"
using BepInEx;
namespace CustomMapsNs {
    [BepInPlugin("com.author.custommaps", "Custom Maps", "1.5.1")]
    public class CustomMapsPlugin {
        public void Awake() {}
        public void OptionalSettingsButton(MapDetails d) { d.RemovedApi(); }
    }
}
"@

        # Mod 2: NO-AIDS (disabled, plugin "NO-AIDS" 1.0.0) vs NO-AIDS 0.35 fix (enabled, plugin "NO-AIDS 0.35 fix" 1.0.0)
        $dirNoAids = Join-Path $rtDis 'NO-AIDS'
        $dirNoAidsFix = Join-Path $rtPlugs 'NO-AIDS-Fix'
        New-Item -ItemType Directory -Path $dirNoAids,$dirNoAidsFix -Force | Out-Null
        Add-Type -OutputAssembly (Join-Path $dirNoAids 'NoAids.dll') -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace NoAidsOrig {
    [BepInPlugin("com.a.noaids", "NO-AIDS", "1.0.0")]
    public class NoAidsPlugin { public void Awake() {} }
}
"@
        Add-Type -OutputAssembly (Join-Path $dirNoAidsFix 'NoAidsFix.dll') -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace NoAidsFixNs {
    [BepInPlugin("com.a.noaids.fix", "NO-AIDS 0.35 fix", "1.0.0")]
    public class NoAidsFixPlugin { public void Awake() {} }
}
"@

        # Mod 3: CustomMapLoader (enabled, Awake calls helper which reads missing MapDetails.PrefabName)
        $dirMapLoader = Join-Path $rtPlugs 'CustomMapLoader'
        New-Item -ItemType Directory -Path $dirMapLoader -Force | Out-Null
        $dllMapLoader = Join-Path $dirMapLoader 'CustomMapLoader.dll'
        Add-Type -OutputAssembly $dllMapLoader -OutputType Library -ReferencedAssemblies @($bepStub, $rtAsmV1) -TypeDefinition @"
using BepInEx;
namespace CustomMapLoaderNs {
    [BepInPlugin("com.a.maploader", "Custom Map Loader", "3.0.0")]
    public class MapLoaderPlugin {
        public void Awake() { InitHelper(new MapDetails()); }
        private string InitHelper(MapDetails d) { return d.PrefabName; }
    }
}
"@

        # Mod 4: NestedTypeMod (enabled, has nested class for PDB/source-path attribution test)
        $dirNested = Join-Path $rtPlugs 'NestedTypeMod'
        New-Item -ItemType Directory -Path $dirNested -Force | Out-Null
        $dllNested = Join-Path $dirNested 'NestedTypeMod.dll'
        Add-Type -OutputAssembly $dllNested -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace NestedNs {
    [BepInPlugin("com.a.nested", "Nested Mod", "1.0.0")]
    public class NestedPlugin {
        public void Awake() {}
        public class InnerWorker {
            public void Tick() {}
        }
    }
}
"@

        $null = Ensure-MonoCecilLoaded -MonoCecilPath (Join-Path $rtCore 'Mono.Cecil.dll')
        $idMapLoader = Get-DllIdentityInfo -DllPath $dllMapLoader
        $idNested    = Get-DllIdentityInfo -DllPath $dllNested
        Assert-True ($idMapLoader.loaded -and $idMapLoader.mvid.Length -eq 32) 'Reads 32-hex MVID from compiled DLL'

        $rtMods = @(
            [pscustomobject]@{ Id = 'NOCustomMaps'; DisplayName = 'NOCustomMaps'; FolderPath = $dirCustomMaps; IsEnabled = $true; Version = '1.5.1' },
            [pscustomobject]@{ Id = 'NO-AIDS'; DisplayName = 'NO-AIDS'; FolderPath = $dirNoAids; IsEnabled = $false; Version = '1.0.0' },
            [pscustomobject]@{ Id = 'NO-AIDS-Fix'; DisplayName = 'NO-AIDS 0.35 fix'; FolderPath = $dirNoAidsFix; IsEnabled = $true; Version = '1.0.0' },
            [pscustomobject]@{ Id = 'CustomMapLoader'; DisplayName = 'Custom Map Loader'; FolderPath = $dirMapLoader; IsEnabled = $true; Version = '3.0.0' },
            [pscustomobject]@{ Id = 'NestedTypeMod'; DisplayName = 'Nested Mod'; FolderPath = $dirNested; IsEnabled = $true; Version = '1.0.0' }
        )

        # Write LogOutput.log + Player.log AFTER DLLs so DLLs are older than log
        Start-Sleep -Milliseconds 50
        $rtLogOut = Join-Path $rtGame 'BepInEx\LogOutput.log'
        $rtPlayerLog = Join-Path $rtWork 'Player.log'
        $logOutBody = @"
[Message:   BepInEx] BepInEx 5.4.23.4 - NuclearOption
[Info   :   BepInEx] Running under Unity v6000.3.28.9373741
[Info   :   BepInEx] Loading [Custom Maps 1.5.1]
[Info   :   BepInEx] Loading [NO-AIDS 0.35 fix 1.0.0]
[Info   :   BepInEx] Loading [Custom Map Loader 3.0.0]
[Info   :   BepInEx] Loading [Nested Mod 1.0.0]
"@
        [System.IO.File]::WriteAllText($rtLogOut, $logOutBody)

        # Build >3 MB Player.log with REAL unindented Unity stack lines after "  at ", game's own MapLoader error, nested type PDB error, and 20,000 repeats
        $sbPl = New-Object System.Text.StringBuilder (4 * 1024 * 1024)
        $null = $sbPl.AppendLine("MissingFieldException: Field not found: string NuclearOption.SceneLoading.MapDetails.PrefabName Due to: Could not find field in class")
        $null = $sbPl.AppendLine("  at CustomMapLoaderNs.MapLoaderPlugin.Awake () [0x00035] in <$($idMapLoader.mvid)>:0")
        $null = $sbPl.AppendLine("UnityEngine.GameObject:Internal_AddComponentWithType_Injected(IntPtr, Type)")
        $null = $sbPl.AppendLine("UnityEngine.GameObject:Internal_AddComponentWithType(Type)")
        $null = $sbPl.AppendLine("UnityEngine.GameObject:AddComponent(Type)")
        $null = $sbPl.AppendLine("BepInEx.Bootstrap.Chainloader:Start()")
        $null = $sbPl.AppendLine("UnityEngine.Application:.cctor()")
        $null = $sbPl.AppendLine("")
        # Game's own MapLoader class -> must blame nobody!
        $null = $sbPl.AppendLine("NullReferenceException: Object reference not set")
        $null = $sbPl.AppendLine("  at MapLoader.LoadBuiltinMap () [0x00000] in <ffffffffffffffffffffffffffffffff>:0")
        $null = $sbPl.AppendLine("")
        # Nested type with PDB source path (no MVID) + 20,000 repeats (>3 MB total)
        for ($r = 0; $r -lt 20000; $r++) {
            $null = $sbPl.AppendLine("InvalidOperationException: Repeated nested tick error")
            $null = $sbPl.AppendLine("  at NestedNs.NestedPlugin+InnerWorker.Tick () [0x00012] in C:\src\NestedMod\Worker.cs:42")
            $null = $sbPl.AppendLine("  at UnityEngine.MonoBehaviour.Update () [0x00000] in <00000000000000000000000000000000>:0")
        }
        [System.IO.File]::WriteAllText($rtPlayerLog, $sbPl.ToString())
        Assert-True ((Get-Item -LiteralPath $rtPlayerLog).Length -gt 3145728) 'Synthetic Player.log exceeds 3 MB'

        $rtProf = Get-GameEnvironmentProfile -GameDir $rtGame
        $rtRep = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtMods -PlayerLogPath $rtPlayerLog -ToolDataDir $rtData -GameProfile $rtProf -GameRunningOverride $false -NoCache

        # Test 1: "Custom Maps" in folder NOCustomMaps is recognised as run & clean
        Assert-True $rtRep.byModId.ContainsKey('NOCustomMaps') 'Test 1: Plugin "Custom Maps" in folder NOCustomMaps is recognised as run'
        Assert-Equal 'clean' $rtRep.byModId['NOCustomMaps'].result 'Test 1: NOCustomMaps has clean runtime result'

        # Test 2: "NO-AIDS 0.35 fix" does NOT count for disabled "NO-AIDS"
        Assert-True (-not $rtRep.byModId.ContainsKey('NO-AIDS')) 'Test 2: "NO-AIDS 0.35 fix" does not match mod "NO-AIDS"'
        Assert-True $rtRep.byModId.ContainsKey('NO-AIDS-Fix') 'Test 2: "NO-AIDS 0.35 fix" matches its own enabled mod'

        # Test 3: MissingFieldException in Awake only in Player.log -> startup_failed & likely_broken
        Assert-Equal 'startup_failed' $rtRep.byModId['CustomMapLoader'].result 'Test 3: Player.log Awake crash gives startup_failed'
        Assert-Equal 'Player.log' $rtRep.byModId['CustomMapLoader'].firstErrorLog 'Test 3: Records Player.log as error source'
        $v3 = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{}) -RuntimeHealth $rtRep.byModId['CustomMapLoader'] -OriginalVerdict 'likely_compatible' -TargetMode 'installed'
        Assert-Equal 'likely_broken' $v3.finalVerdict 'Test 3: startup_failed gives likely_broken'

        # Test 4: Game's own MapLoader class blames nobody (unassignedCount == 1)
        Assert-Equal 1 $rtRep.unassignedCount 'Test 4: Game own MapLoader exception is unassigned and blames nobody'
        Assert-Equal 1 $rtRep.byModId['CustomMapLoader'].errorCount 'Test 4: CustomMapLoader only gets its own 1 error, not game MapLoader'

        # Test 5 & 6: MVID attribution, nested type PDB attribution, >3 MB top startup error, and 20,000 repeat count
        Assert-Equal 20000 $rtRep.byModId['NestedTypeMod'].errorCount 'Test 5 & 6: Nested type with PDB source path gets exact 20,000 error count'
        Assert-Equal 'errors' $rtRep.byModId['NestedTypeMod'].result 'Test 5 & 6: 20,000 errors classifies as errors'

        # Test 7: Clean run + AI likely_broken -> likely_compatible; clean run + missing code elsewhere -> caution
        $v7Clean = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false }) -RuntimeHealth $rtRep.byModId['NOCustomMaps'] -OriginalVerdict 'likely_broken' -TargetMode 'installed'
        Assert-Equal 'likely_compatible' $v7Clean.finalVerdict 'Test 7: Clean run overrides AI likely_broken to likely_compatible'

        $rtLiveIdx = Get-LiveAssemblyIndex -GameDir $rtGame -MonoCecilPath (Join-Path $rtCore 'Mono.Cecil.dll') -InstalledMods $rtMods
        $binCustomMaps = Invoke-ModBinaryScan -ScanDir $dirCustomMaps -GameProfile $rtProf -LiveIndex $rtLiveIdx -ModMeta @{ id = 'NOCustomMaps' } -InstalledMods $rtMods
        Assert-Equal $false $binCustomMaps.missingCodeInStartupOrHarmony 'Test 7 & 8: Missing code in OptionalSettingsButton is NOT in startup/Harmony'
        $v7MissingElsewhere = Resolve-FinalCompatVerdict -Findings $binCustomMaps -RuntimeHealth $rtRep.byModId['NOCustomMaps'] -OriginalVerdict 'likely_broken' -TargetMode 'installed'
        Assert-Equal 'caution' $v7MissingElsewhere.finalVerdict 'Test 7: Clean run with missing code elsewhere gives caution'

        # Test 8: No run: missing code at startup -> likely_broken, elsewhere -> caution, only GitHub issue -> caution
        $binMapLoader = Invoke-ModBinaryScan -ScanDir $dirMapLoader -GameProfile $rtProf -LiveIndex $rtLiveIdx -ModMeta @{ id = 'CustomMapLoader' } -InstalledMods $rtMods
        Assert-Equal $true $binMapLoader.missingCodeInStartupOrHarmony 'Test 8: Missing MapDetails.PrefabName reached from Awake via InitHelper'
        $v8Startup = Resolve-FinalCompatVerdict -Findings $binMapLoader -RuntimeHealth $null -OriginalVerdict 'likely_compatible' -TargetMode 'installed'
        Assert-Equal 'likely_broken' $v8Startup.finalVerdict 'Test 8: No run + missing code at startup gives likely_broken'
        $v8Elsewhere = Resolve-FinalCompatVerdict -Findings $binCustomMaps -RuntimeHealth $null -OriginalVerdict 'likely_broken' -TargetMode 'installed'
        Assert-Equal 'caution' $v8Elsewhere.finalVerdict 'Test 8: No run + missing code only elsewhere gives caution'
        $v8GhOnly = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false; openIssuesCount = 2 }) -RuntimeHealth $null -OriginalVerdict 'likely_broken' -TargetMode 'installed'
        Assert-Equal 'caution' $v8GhOnly.finalVerdict 'Test 8: No run + only GitHub issue gives caution (never likely_broken)'

        # Test 9: Session where NOCustomMaps is disabled keeps remembered clean result; changed DLL or game version ignores it
        [System.IO.File]::WriteAllText($rtLogOut, "[Info   :   BepInEx] Loading [NO-AIDS 0.35 fix 1.0.0]`n")
        [System.IO.File]::WriteAllText($rtPlayerLog, "Clean session without NOCustomMaps`n")
        $rtModsDisabled = @(
            [pscustomobject]@{ Id = 'NOCustomMaps'; DisplayName = 'NOCustomMaps'; FolderPath = $dirCustomMaps; IsEnabled = $false; Version = '1.5.1' },
            [pscustomobject]@{ Id = 'NO-AIDS-Fix'; DisplayName = 'NO-AIDS 0.35 fix'; FolderPath = $dirNoAidsFix; IsEnabled = $true; Version = '1.0.0' }
        )
        $rtRepKeep = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath $rtPlayerLog -ToolDataDir $rtData -GameProfile $rtProf -GameRunningOverride $false -NoCache
        Assert-True ($rtRepKeep.byModId.ContainsKey('NOCustomMaps') -and $rtRepKeep.byModId['NOCustomMaps'].result -eq 'clean' -and $rtRepKeep.byModId['NOCustomMaps'].fromMemory) 'Test 9: Session where mod was disabled keeps remembered clean result'

        # Change game version -> remembered result ignored
        [System.IO.File]::WriteAllText((Join-Path $rtGame 'build-hash.txt'), "build-v2`n")
        $rtProfV2 = Get-GameEnvironmentProfile -GameDir $rtGame
        $rtRepNewGame = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath $rtPlayerLog -ToolDataDir $rtData -GameProfile $rtProfV2 -GameRunningOverride $false -NoCache
        Assert-True (-not $rtRepNewGame.byModId.ContainsKey('NOCustomMaps')) 'Test 9: Changed game version ignores remembered result'

        # Restore build-v1, recompile NOCustomMaps DLL (new MVID) -> remembered result ignored
        [System.IO.File]::WriteAllText((Join-Path $rtGame 'build-hash.txt'), "build-v1`n")
        $rtProfV1Again = Get-GameEnvironmentProfile -GameDir $rtGame
        $dllCustomMapsV2 = Join-Path $rtWork 'CustomMapsV2.dll'
        Add-Type -OutputAssembly $dllCustomMapsV2 -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace CustomMapsNs {
    [BepInPlugin("com.author.custommaps", "Custom Maps", "1.5.2")]
    public class CustomMapsPluginV2 { public void Awake() {} }
}
"@
        $dirCustomMapsV2 = Join-Path $rtWork 'NOCustomMapsV2'
        New-Item -ItemType Directory -Path $dirCustomMapsV2 -Force | Out-Null
        Copy-Item -LiteralPath $dllCustomMapsV2 -Destination (Join-Path $dirCustomMapsV2 'CustomMaps.dll') -Force
        $rtModsChangedDll = @(
            [pscustomobject]@{ Id = 'NOCustomMaps'; DisplayName = 'NOCustomMaps'; FolderPath = $dirCustomMapsV2; IsEnabled = $false; Version = '1.5.2' }
        )
        $rtRepNewDll = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsChangedDll -PlayerLogPath $rtPlayerLog -ToolDataDir $rtData -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-True (-not $rtRepNewDll.byModId.ContainsKey('NOCustomMaps')) 'Test 9: Changed DLL MVID ignores remembered result'

        # Test 10: Saved wrong likely_broken result is returned corrected by Get-ValidCompatCache (/api/compat/cache) with no scan and no AI call
        $fpRt = Get-CompatGameFingerprint -GameProfile $rtProfV1Again
        $wrongSavedReport = [pscustomobject]@{
            modId         = 'NOCustomMaps'
            displayName   = 'NOCustomMaps'
            targetMode    = 'installed'
            targetVersion = '1.5.1'
            scannedAtUtc  = '2026-12-25T10:00:00Z'
            verdict       = 'likely_broken'
            summary       = 'GitHub issue for 1.4.2 says broken.'
            findings      = [pscustomobject]@{
                hardFailures       = @()
                structuralWarnings = @()
                softWarnings       = @()
                infoNotes          = @()
                openIssuesCount    = 1
            }
        }
        Save-CompatScanResult -ToolDataDir $rtData -Report $wrongSavedReport -GameFingerprint $fpRt
        $correctedCache = Get-ValidCompatCache -ToolDataDir $rtData -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath $rtPlayerLog -GameRunningOverride $false
        Assert-True $correctedCache.entries.Contains('nocustommaps|installed') 'Test 10: Saved cache entry returned'
        Assert-Equal 'likely_compatible' $correctedCache.entries['nocustommaps|installed'].verdict 'Test 10: Wrong likely_broken auto-corrected to likely_compatible by /api/compat/cache'
        Assert-Equal 'likely_broken' $correctedCache.entries['nocustommaps|installed'].originalVerdict 'Test 10: Preserves originalVerdict for UI Older scan label'
        Assert-Equal $true $correctedCache.entries['nocustommaps|installed'].summaryContradictsVerdict 'Test 10: Flags summaryContradictsVerdict = true'

        # Test 11: Missing Player.log, locked Player.log, and logs >5 minutes apart -> no crash and NEVER "clean"
        [System.IO.File]::WriteAllText($rtLogOut, "[Info   :   BepInEx] Loading [NO-AIDS 0.35 fix 1.0.0]`n")
        $rtRepMissingPl = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath (Join-Path $rtWork 'DoesNotExist.log') -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-Equal $false $rtRepMissingPl.playerLogChecked 'Test 11: Missing Player.log sets playerLogChecked = false'
        Assert-Equal 'unknown' $rtRepMissingPl.byModId['NO-AIDS-Fix'].result 'Test 11: Missing Player.log never produces clean (gives unknown)'

        # Locked Player.log (exclusive FileShare.None)
        $lockedPlPath = Join-Path $rtWork 'LockedPlayer.log'
        [System.IO.File]::WriteAllText($lockedPlPath, "clean`n")
        $exclFs = [System.IO.FileStream]::new($lockedPlPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $rtRepLocked = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath $lockedPlPath -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
            Assert-Equal $false $rtRepLocked.playerLogChecked 'Test 11: Locked Player.log does not crash and sets playerLogChecked = false'
            Assert-Equal 'unknown' $rtRepLocked.byModId['NO-AIDS-Fix'].result 'Test 11: Locked Player.log never produces clean'
        } finally {
            $exclFs.Dispose()
        }

        # Different sessions (>5 minutes apart when game closed)
        $stalePlPath = Join-Path $rtWork 'StalePlayer.log'
        [System.IO.File]::WriteAllText($stalePlPath, "clean`n")
        (Get-Item -LiteralPath $stalePlPath).LastWriteTimeUtc = (Get-Item -LiteralPath $rtLogOut).LastWriteTimeUtc.AddMinutes(-20)
        $rtRepStale = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtModsDisabled -PlayerLogPath $stalePlPath -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-Equal $false $rtRepStale.playerLogChecked 'Test 11: Logs >5 min apart when game closed ignore Player.log'
        Assert-Equal 'unknown' $rtRepStale.byModId['NO-AIDS-Fix'].result 'Test 11: Logs from different sessions never produce clean'

        # Test 12 (Fix 1): Normal log line mentioning Chainloader after an error is NOT a startup crash
        $nonStartupPl = Join-Path $rtWork 'NonStartupChainloader.log'
        $nonStartupText = @"
InvalidOperationException: Regular runtime hiccup
  at CustomMapLoaderNs.MapLoaderPlugin.Awake () [0x00010] in <$($idMapLoader.mvid)>:0
Info: BepInEx.Bootstrap.Chainloader:Start completed normally
"@
        [System.IO.File]::WriteAllText($rtLogOut, "[Info   :   BepInEx] Loading [Custom Map Loader 3.0.0]`n")
        [System.IO.File]::WriteAllText($nonStartupPl, $nonStartupText)
        $rtNonStart = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $rtMods -PlayerLogPath $nonStartupPl -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-Equal 'minor' $rtNonStart.byModId['CustomMapLoader'].result 'Fix 1: Normal log line mentioning Chainloader after error is NOT startup_failed'
        Assert-Equal 0 $rtNonStart.byModId['CustomMapLoader'].startupFailureCount 'Fix 1: startupFailureCount stays 0 for normal Chainloader text'

        # Test 13 (Fix 2): Blueprinter + two addons (normal order, reverse order, addon update preserves Blueprinter saved result, v1 store ignored)
        $bpDir = Join-Path $rtPlugs 'com.nikkorap.blueprinter'
        $addonADir = Join-Path $bpDir 'addons\addon.alpha'
        $addonBDir = Join-Path $bpDir 'addons\addon.beta'
        New-Item -ItemType Directory -Path $bpDir,$addonADir,$addonBDir -Force | Out-Null

        $bpDll = Join-Path $bpDir 'Blueprinter.dll'
        Add-Type -OutputAssembly $bpDll -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace BpCore {
    [BepInPlugin("com.nikkorap.blueprinter", "Blueprinter", "2.2.0")]
    public class BpPlugin { public void Awake() {} }
}
"@
        $addonADll = Join-Path $addonADir 'AddonAlpha.dll'
        Add-Type -OutputAssembly $addonADll -OutputType Library -ReferencedAssemblies @($bepStub) -TypeDefinition @"
using BepInEx;
namespace AddonAlphaNs {
    [BepInPlugin("addon.alpha", "Addon Alpha", "1.0.0")]
    public class AlphaPlugin { public void Awake() {} }
}
"@
        $addonANobp = Join-Path $addonADir 'alpha.nobp'
        $addonBNobp = Join-Path $addonBDir 'beta.nobp'
        [System.IO.File]::WriteAllText($addonANobp, 'nobp-alpha')
        [System.IO.File]::WriteAllText($addonBNobp, 'nobp-beta')

        $idAddonA = Get-DllIdentityInfo -DllPath $addonADll
        $bpDataDir = Join-Path $rtWork 'BpData'
        New-Item -ItemType Directory -Path $bpDataDir -Force | Out-Null

        # Seed a legacy v1 runtime_health.json to verify v1 entries are ignored
        $v1StorePath = Get-RuntimeHealthStorePath -ToolDataDir $bpDataDir
        New-Item -ItemType Directory -Path (Split-Path -Parent $v1StorePath) -Force | Out-Null
        [System.IO.File]::WriteAllText($v1StorePath, '{"version":1,"entries":{"com.nikkorap.blueprinter":{"modId":"com.nikkorap.blueprinter","result":"startup_failed","gameFingerprint":"stale"}}}')
        $loadedV1 = Load-RuntimeHealthStore -ToolDataDir $bpDataDir
        Assert-Equal 0 $loadedV1.Count 'Fix 2: Legacy version 1 runtime_health.json entries are ignored'

        $bpModsFwd = @(
            [pscustomobject]@{ Id = 'com.nikkorap.blueprinter'; DisplayName = 'Blueprinter'; FolderPath = $bpDir; IsEnabled = $true; Version = '2.2.0' },
            [pscustomobject]@{ Id = 'addon.alpha'; DisplayName = 'Addon Alpha'; FolderPath = $addonADir; IsEnabled = $true; Version = '1.0.0' },
            [pscustomobject]@{ Id = 'addon.beta'; DisplayName = 'Addon Beta'; FolderPath = $addonBDir; IsEnabled = $true; Version = '1.0.0' }
        )
        $bpModsRev = @($bpModsFwd[2], $bpModsFwd[1], $bpModsFwd[0])

        Start-Sleep -Milliseconds 50
        $bpLogOut = @"
[Info   :   BepInEx] Loading [Blueprinter 2.2.0]
[Info   :   BepInEx] Loading [Addon Alpha 1.0.0]
[Info   :Blueprinter] [BundleRegistry] Loaded alpha 1.0.0 from $addonANobp
[Info   :Blueprinter] [BundleRegistry] Loaded beta 1.0.0 from $addonBNobp
"@
        $bpPlayerLog = Join-Path $rtWork 'BpPlayer.log'
        $bpPlBody = @"
MissingFieldException: Field not found: AddonAlpha missing field
  at AddonAlphaNs.AlphaPlugin.Awake () [0x00001] in <$($idAddonA.mvid)>:0
UnityEngine.GameObject:AddComponent(Type)
BepInEx.Bootstrap.Chainloader:Start()

"@
        [System.IO.File]::WriteAllText($rtLogOut, $bpLogOut)
        [System.IO.File]::WriteAllText($bpPlayerLog, $bpPlBody)

        $bpRepFwd = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $bpModsFwd -PlayerLogPath $bpPlayerLog -ToolDataDir $bpDataDir -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-Equal 'clean' $bpRepFwd.byModId['com.nikkorap.blueprinter'].result 'Fix 2 (forward): Blueprinter stays clean despite addon crash'
        Assert-Equal 1 @($bpRepFwd.byModId['com.nikkorap.blueprinter'].dllMvids).Count 'Fix 2 (forward): Blueprinter snapshot contains only its own DLL MVID'
        Assert-Equal 0 @($bpRepFwd.byModId['com.nikkorap.blueprinter'].nobpIdents).Count 'Fix 2 (forward): Blueprinter snapshot contains zero addon .nobp files'
        Assert-Equal 'startup_failed' $bpRepFwd.byModId['addon.alpha'].result 'Fix 2 (forward): Addon Alpha gets its own startup_failed'
        Assert-Equal 'clean' $bpRepFwd.byModId['addon.beta'].result 'Fix 2 (forward): Addon Beta shows as run and clean'

        $bpRepRev = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $bpModsRev -PlayerLogPath $bpPlayerLog -ToolDataDir $bpDataDir -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-Equal 'clean' $bpRepRev.byModId['com.nikkorap.blueprinter'].result 'Fix 2 (reverse): Blueprinter stays clean'
        Assert-Equal 'startup_failed' $bpRepRev.byModId['addon.alpha'].result 'Fix 2 (reverse): Addon Alpha gets startup_failed'
        Assert-Equal 'clean' $bpRepRev.byModId['addon.beta'].result 'Fix 2 (reverse): Addon Beta stays clean'

        # Update addon.beta (.nobp size changes) and run a session where Blueprinter did not run -> Blueprinter keeps its saved clean result!
        [System.IO.File]::WriteAllText($addonBNobp, 'nobp-beta-updated-longer-payload')
        [System.IO.File]::WriteAllText($rtLogOut, "[Info   :   BepInEx] Loading [NO-AIDS 0.35 fix 1.0.0]`n")
        [System.IO.File]::WriteAllText($bpPlayerLog, "Clean session`n")
        $bpRepAfterAddonUpdate = Get-RuntimeHealthReport -GameDir $rtGame -InstalledMods $bpModsFwd -PlayerLogPath $bpPlayerLog -ToolDataDir $bpDataDir -GameProfile $rtProfV1Again -GameRunningOverride $false -NoCache
        Assert-True ($bpRepAfterAddonUpdate.byModId.ContainsKey('com.nikkorap.blueprinter') -and $bpRepAfterAddonUpdate.byModId['com.nikkorap.blueprinter'].result -eq 'clean' -and $bpRepAfterAddonUpdate.byModId['com.nikkorap.blueprinter'].fromMemory) 'Fix 2: Updating an addon does not clear Blueprinter saved clean result'
        Assert-True (-not $bpRepAfterAddonUpdate.byModId.ContainsKey('addon.beta')) 'Fix 2: Updated addon.beta saved result is invalidated as expected'

        # Test 14 (Fix 3): Open GitHub issues do NOT force Caution on likely_compatible, but still cap likely_broken to caution
        $vIssuesCompat = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false; openIssuesCount = 3 }) -RuntimeHealth $null -OriginalVerdict 'likely_compatible' -TargetMode 'installed'
        Assert-Equal 'likely_compatible' $vIssuesCompat.finalVerdict 'Fix 3: Saved likely_compatible with 3 open issues and no run stays likely_compatible'
        $vIssuesBroken = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false; openIssuesCount = 3 }) -RuntimeHealth $null -OriginalVerdict 'likely_broken' -TargetMode 'installed'
        Assert-Equal 'caution' $vIssuesBroken.finalVerdict 'Fix 3: Saved likely_broken based only on open issues becomes caution'
        $ghWith3Issues = [pscustomobject]@{
            releaseTag = '1.0.0'; releasePublishedUtc = ''; releasePredatesGame = $false; releaseNotes = ''
            openIssues = @(@{ number = 1; title = 'a' }, @{ number = 2; title = 'b' }, @{ number = 3; title = 'c' })
            readmeExcerpt = ''
        }
        $detWith3Issues = Resolve-DeterministicCompatVerdict -BinaryScan $cleanBin -LogHealth $null -GitHubSignals $ghWith3Issues -GameProfile $rtProfV1Again -ModMeta @{} -TargetMode 'installed'
        Assert-Equal 'likely_compatible' $detWith3Issues.verdict 'Fix 3: New scan with 3 open issues and no other warnings stays likely_compatible'
        Assert-True (@($detWith3Issues.infoNotes | Where-Object { $_ -like '*3 open GitHub issue*' }).Count -ge 1) 'Fix 3: Open GitHub issues still shown as an info note'

        # Test 15 (Fix 4): Wording for minor runtime errors
        $vMinor2 = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false }) -RuntimeHealth ([pscustomobject]@{ result = 'minor'; errorCount = 2; playerLogChecked = $true }) -OriginalVerdict 'likely_compatible' -TargetMode 'installed'
        Assert-Equal 'likely_compatible' $vMinor2.finalVerdict 'Fix 4: minor keeps likely_compatible verdict'
        Assert-Equal 'Started, with 2 minor errors' $vMinor2.reason 'Fix 4: minor wording says "Started, with 2 minor errors"'
        $vMinor1 = Resolve-FinalCompatVerdict -Findings ([pscustomobject]@{ missingTypes = @(); missingMembers = @(); brokenHarmonyPatches = @(); missingDependencies = @(); incompatibilities = @(); missingCodeInStartupOrHarmony = $false }) -RuntimeHealth ([pscustomobject]@{ result = 'minor'; errorCount = 1; playerLogChecked = $true }) -OriginalVerdict 'likely_compatible' -TargetMode 'installed'
        Assert-Equal 'Started, with 1 minor error' $vMinor1.reason 'Fix 4: singular minor wording says "Started, with 1 minor error"'

        # Test 16 (Safety Fix 5): Damaged compat_cache.json and runtime_health.json survive without throwing and move aside
        $dmgToolDir = Join-Path $tempRoot 'DamagedCompatStores'
        $dmgLocalDir = Join-Path $dmgToolDir 'local'
        New-Item -ItemType Directory -Path $dmgLocalDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $dmgLocalDir 'compat_cache.json'), '{"entries":{"broken', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $dmgLocalDir 'runtime_health.json'), '[1,2,3]', (New-Object System.Text.UTF8Encoding($false)))
        $ccMap = Load-CompatCacheRaw -ToolDataDir $dmgToolDir
        $rhMap = Load-RuntimeHealthStore -ToolDataDir $dmgToolDir
        Assert-Equal 0 $ccMap.Count 'Safety Fix 5: Damaged compat_cache.json returns empty map instead of throwing'
        Assert-Equal 0 $rhMap.Count 'Safety Fix 5: Wrong-shape runtime_health.json returns empty map instead of throwing'
        $dmgCompatDir = Join-Path $dmgLocalDir 'damaged'
        Assert-True (@(Get-ChildItem -LiteralPath $dmgCompatDir -Filter 'compat_cache.json*' -File -ErrorAction SilentlyContinue).Count -ge 1) 'Safety Fix 5: Damaged compat_cache.json moved to local\damaged\'
        Assert-True (@(Get-ChildItem -LiteralPath $dmgCompatDir -Filter 'runtime_health.json*' -File -ErrorAction SilentlyContinue).Count -ge 1) 'Safety Fix 5: Damaged runtime_health.json moved to local\damaged\'
    }

    Write-Host ''
    Write-Host ("=== Compat Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
    if ($failed -gt 0) { exit 1 }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
