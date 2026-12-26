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

    # Hold LogOutput.log open with ReadWrite sharing (simulating running game)
    $lockStream = [System.IO.FileStream]::new($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
    try {
        $installedFixtures = @(
            [pscustomobject]@{ Id = 'BrokenMod'; DisplayName = 'Broken Mod'; FolderPath = (Join-Path $fakeGame 'BepInEx\plugins\BrokenMod') },
            [pscustomobject]@{ Id = 'HealthyMod'; DisplayName = 'Healthy Mod'; FolderPath = (Join-Path $fakeGame 'BepInEx\plugins\HealthyMod') }
        )
        $health = Get-InstalledModLogHealth -GameDir $fakeGame -InstalledMods $installedFixtures
        Assert-True ($health.ContainsKey('BrokenMod')) 'Log health maps BrokenMod'
        Assert-True $health['BrokenMod'].hasRuntimeErrors 'BrokenMod hasRuntimeErrors = true'
        Assert-True ($health['BrokenMod'].criticalCount -ge 1) 'BrokenMod has critical exception count >= 1'
        Assert-True (@($health['BrokenMod'].snippets).Count -ge 1) 'BrokenMod captures error snippets'
        Assert-True (-not $health.ContainsKey('HealthyMod') -or -not $health['HealthyMod'].hasRuntimeErrors) 'HealthyMod has no runtime errors'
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
        modId = 'BrokenMod'; hasRuntimeErrors = $true; errorCount = 2; criticalCount = 1
        snippets = @('[Error : BepInEx] MissingMethodException: Aircraft.OldFire')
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
        $catReport = Invoke-ModCompatibilityScan -GameDir $mockGame -ToolDataDir $catDataDir -Request @{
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

    Write-Host ''
    Write-Host ("=== Compat Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
    if ($failed -gt 0) { exit 1 }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
