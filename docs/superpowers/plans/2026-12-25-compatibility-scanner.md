# Dynamic Mod Compatibility Scanner Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an on-demand hybrid mod compatibility scanner (live `Mono.Cecil` binary/IL/Harmony/UnityFS/dependency/log checks + Command Code GOAT / OpenAI-compatible AI synthesis) to `NOMM-GitHub-Updater`.

**Architecture:** Place the scanner engine in a dedicated dot-sourceable PowerShell 5.1 module (`nomm_compat_scanner.ps1`), expose streaming scan, log-health, and AI-model endpoints in `nomm_gh_gui.ps1`, and integrate Settings, Mod Details, Add GitHub Mod, and Installed table health UI in `ui.html`.

**Tech Stack:** Windows PowerShell 5.1, .NET Framework 4.x (`System.IO.Compression`, `System.Net.HttpWebRequest`, `System.IO.MemoryStream`), game-bundled `BepInEx\core\Mono.Cecil.dll`, self-contained HTML/CSS/JS.

**Spec:** [2026-12-25-compatibility-scanner-design.md](file:///c:/Program%20Files%20(x86)/Steam/steamapps/common/Nuclear%20Option/NOMM-GitHub-Updater/docs/superpowers/specs/2026-12-25-compatibility-scanner-design.md)

## Global Constraints

- **Runtime:** Pure Windows PowerShell 5.1 (`powershell.exe`); no Node.js, no .NET SDK, no external installs.
- **PS 5.1 Array Serialization:** Return arrays via unary comma (`return , ([object[]]$list.ToArray())`) and pass `-Depth 10` to `ConvertTo-Json`.
- **UTF-8 without BOM:** Write all JSON files (`config.json`, `secrets.json`, `meta.json`) using `[System.Text.UTF8Encoding]::new($false)`.
- **Dot-sourcing safety:** Save caller script params (`$GameDir`, `$ToolDataDir`) before dot-sourcing any script with a `param()` block.
- **Non-mutating, non-locking scans:** Never touch `BepInEx\`; download/extract uninstalled or update assets only to `local\scan-tmp\<guid>` and delete in `finally`. Load DLLs via `MemoryStream` and read `LogOutput.log` with `FileShare.ReadWrite`.
- **Secrets isolation:** `aiApiKey` lives strictly in `local\secrets.json` and is **never** included in `Export-PortableZip`, even when `-IncludeGitHubToken` is true.
- **Web UI guardrails:** Hydrate non-secret AI config (`aiProvider`, `aiBaseUrl`, `aiModel`, `hasAiKey`) into `__INITIAL_CONFIG__` on `GET /`; enforce `[hidden] { display: none !important; }`; use semantic Light/Dark CSS variables; zero `innerHTML` for AI or GitHub text.
- **Test safety:** Never modify real `BepInEx\`, real `config.json`, or `launcher.bat` during tests.

## Review Focus

1. **Pending update of a currently-crashing installed mod:** `BepInEx\LogOutput.log` errors from the older installed version must be passed as historical context only when `targetMode == "update"`, never triggering the `likely_broken` floor (tested in Task 4).
2. **Missing `BepInEx\core\Mono.Cecil.dll` (unmodded or fresh game install):** Scanner must not throw; it degrades gracefully with a clear notice and still runs UnityFS, metadata, log, GitHub, and AI checks (tested in Task 3).
3. **Export Zip with both `githubToken` and `aiApiKey` saved + `-IncludeGitHubToken` enabled:** Exported zip must contain `githubToken` and `nomm_compat_scanner.ps1`, and must **not** contain `aiApiKey` (tested in Task 1).
4. **AI returns markdown-fenced JSON or tries to downgrade a hard/structural failure:** Parser strips code fences cleanly, and severity floor clamps `hardFailures` to `likely_broken` and `structuralWarnings` to `caution` while allowing `softWarnings` to be cleared to `likely_compatible` (tested in Task 4).
5. **Single-item arrays in scan findings (PS 5.1 unwrapping):** A scan with exactly 1 missing symbol, 1 UnityFS bundle, or 1 risk must serialize all list fields as JSON arrays (not objects/scalars) so `ui.html` `.forEach`/`.map` never throws (tested in Task 4 & Task 5).

---

### Task 1: AI Config, Secrets Isolation & Portable Export Guard

**Files:**
- Modify: `NOMM-GitHub-Updater\nomm_gh_updater.ps1` (`Get-DefaultConfig`, `Load-Config`, `Save-Config`, `Get-GitHubToken`, `Save-GitHubToken`, `Export-PortableZip`)
- Modify: `NOMM-GitHub-Updater\AGENTS.md` (add `nomm_compat_scanner.ps1` to runtime export allowlist note)
- Test: `NOMM-GitHub-Updater\tests\test_updater.ps1`

**Interfaces:**
- Produces:
  - `Get-AiProviderDefaults -Provider <string>` → hashtable `@{ provider; baseUrl; defaultModel }` for `"commandcode"` (`https://api.commandcode.ai/provider/v1`), `"google_ai_studio"` (`https://generativelanguage.googleapis.com/v1beta/openai`), `"custom"` (`""`), `"disabled"` (`""`)
  - `Get-AiApiKey` → `[string]` (from `local\secrets.json` `.aiApiKey`, or `$null`)
  - `Save-AiApiKey -ApiKey <string>` → preserves existing `githubToken` in `local\secrets.json`; deletes `aiApiKey` if empty/whitespace; deletes `secrets.json` only if both keys are empty
  - `Save-GitHubToken` updated to preserve existing `aiApiKey` in `local\secrets.json`
  - `Get-DefaultConfig` includes `aiProvider = "commandcode"`, `aiBaseUrl = "https://api.commandcode.ai/provider/v1"`, `aiModel = ""`
  - `Export-PortableZip` includes `nomm_compat_scanner.ps1` (if present) and writes a filtered `local\secrets.json` containing **only** `githubToken` when `-IncludeGitHubToken` is true (never `aiApiKey`)

- [ ] **Step 1: Write failing tests in `NOMM-GitHub-Updater\tests\test_updater.ps1`**
  Add tests verifying:
  - `Get-DefaultConfig` has `aiProvider = 'commandcode'` and `aiBaseUrl = 'https://api.commandcode.ai/provider/v1'`.
  - Saving `githubToken` then `aiApiKey` preserves both; clearing `aiApiKey` keeps `githubToken`; clearing `githubToken` keeps `aiApiKey`.
  - `Export-PortableZip -IncludeGitHubToken` includes `nomm_compat_scanner.ps1` and `local/secrets.json` with `githubToken` present and `aiApiKey` absent (`$null`).
  - `Export-PortableZip` (default, without `-IncludeGitHubToken`) excludes `local/secrets.json` completely.

- [ ] **Step 2: Run updater tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: FAIL on new AI config/secrets/export assertions.

- [ ] **Step 3: Implement AI config, secrets preservation, and export guard in `NOMM-GitHub-Updater\nomm_gh_updater.ps1` (and update `AGENTS.md`)**
  Update `Get-DefaultConfig`, `Load-Config`, `Save-Config`, `Save-GitHubToken`, add `Get-AiProviderDefaults`, `Get-AiApiKey`, `Save-AiApiKey`, and update `Export-PortableZip` to copy `nomm_compat_scanner.ps1` and filter `secrets.json` to `githubToken`-only when `-IncludeGitHubToken` is set.

- [ ] **Step 4: Run updater tests to verify pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: All tests PASS (0 failed).

---

### Task 2: Game Environment Profile & `BepInEx\LogOutput.log` Health Parser

**Files:**
- Create: `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`
- Create: `NOMM-GitHub-Updater\tests\test_compat.ps1`

**Interfaces:**
- Consumes: `Read-JsonFile`, `Get-ObjectProperty`, `Get-InstalledMods` from `nomm_gh_updater.ps1`
- Produces:
  - `Get-GameEnvironmentProfile -GameDir <string>` → `[PSCustomObject]@{ gameVersion; unityVersion; unityMajor; bepInExVersion; buildHash; gameExeLastWriteUtc; hasMonoCecil; managedDir; monoCecilPath }`
  - `Get-InstalledModLogHealth -GameDir <string> -InstalledMods <object[]>` → `[hashtable]` keyed by mod ID, each value `@{ modId; hasRuntimeErrors; errorCount; criticalCount; snippets = [object[]] }`

- [ ] **Step 1: Write failing tests in `NOMM-GitHub-Updater\tests\test_compat.ps1`**
  Create isolated temp test harness (dot-sourcing `nomm_gh_updater.ps1 -LibraryOnly` and `nomm_compat_scanner.ps1`) with tests for:
  - `Get-GameEnvironmentProfile` parsing Unity version (`6000.3.28.9373741` → `unityMajor = 6000`), BepInEx version (`5.4.23.4`), `build-hash.txt`, `NuclearOption.exe` timestamp, and `globalgamemanagers` version string (`0.35.1`) from synthetic fixture files.
  - `Get-InstalledModLogHealth` reading a fixture `BepInEx\LogOutput.log` (including while held open with `FileShare.ReadWrite`) containing `MissingMethodException`, `TypeLoadException`, `HarmonyException`, and `[Error : MyPlugin]`, accurately mapping errors to installed mod IDs and returning 0 errors for healthy mods.

- [ ] **Step 2: Run compat tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: FAIL (`nomm_compat_scanner.ps1` / functions not defined).

- [ ] **Step 3: Implement `Get-GameEnvironmentProfile` and `Get-InstalledModLogHealth` in `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`**
  - Open `LogOutput.log` with `[System.IO.FileStream]::new($path, 'Open', 'Read', 'ReadWrite')`.
  - Extract `gameVersion` from `NuclearOption_Data\globalgamemanagers` (first ~16 KB ASCII scan near product name / `0.\d+(\.\d+)?` pattern) with fallback to `build-hash.txt`.
  - Return all arrays via unary comma.

- [ ] **Step 4: Run compat tests to verify pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: All Task 2 tests PASS.

---

### Task 3: UnityFS Header Parser & `Mono.Cecil` Binary / Harmony / IL / Conflict Scanner

**Files:**
- Modify: `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`
- Test: `NOMM-GitHub-Updater\tests\test_compat.ps1`

**Interfaces:**
- Consumes: `Get-GameEnvironmentProfile` (Task 2), `Invoke-DownloadFile` (`nomm_gh_updater.ps1`)
- Produces:
  - `Get-UnityFsHeaderFromBytes -Bytes <byte[]> -SourceName <string>` → `$null` or `[PSCustomObject]@{ source; playerVersion; generatorVersion; unityMajor }`
  - `Get-UnityFsBundleInfo -ModFiles <string[]> -GameUnityMajor <int> -MonoCecilLoaded <bool>` → `[PSCustomObject]@{ bundles = [object[]]; mismatches = [object[]] }` (checks standalone `.bundle`/`.nobp`/`.assets` files AND `.dll` `EmbeddedResource` streams)
  - `Get-LiveAssemblyIndex -GameDir <string> -MonoCecilPath <string> -InstalledMods <object[]>` → cached `[PSCustomObject]@{ loaded; types; members; harmonyTargetsByMod }` (loads DLLs via `MemoryStream`, zero file locks)
  - `Invoke-ModBinaryScan -ScanDir <string> -GameProfile <object> -LiveIndex <object> -ModMeta <hashtable> -InstalledMods <object[]>` → `[PSCustomObject]@{ monoCecilUsed; cecilNote; dllCount; missingTypes; missingMembers; brokenHarmonyPatches; transpilers; missingReflectionTargets; unresolvedReflectionCount; unityBundles; unityMismatches; missingDependencies; incompatibilities; harmonyOverlaps }`

- [ ] **Step 1: Write failing tests in `NOMM-GitHub-Updater\tests\test_compat.ps1`**
  Add tests for:
  - `Get-UnityFsHeaderFromBytes` detecting `UnityFS\0` + `5.x.x` + `2022.3.42f1` (`unityMajor = 2022`) and flagging mismatch against `GameUnityMajor = 6000`, while passing `6000.3.28f1` (`unityMajor = 6000`).
  - `Invoke-ModBinaryScan` when `hasMonoCecil = $false`: degrades gracefully (`monoCecilUsed = $false`, non-empty `cecilNote`), still runs UnityFS and dependency/incompatibility checks without throwing.
  - `Invoke-ModBinaryScan` with real `BepInEx\core\Mono.Cecil.dll` (read-only) against a small dynamically compiled C# test DLL (`Add-Type -OutputAssembly` into temp dir) that:
    - references a missing method in a mock `Assembly-CSharp.dll` (caught in `missingMembers`),
    - has a `[HarmonyPatch]` targeting a missing method (caught in `brokenHarmonyPatches`),
    - has a `Transpiler` method (caught in `transpilers`),
    - calls `AccessTools.Method(typeof(Target), "MissingReflectMethod")` (caught in `missingReflectionTargets`),
    - embeds a synthetic `UnityFS` resource built for `2022.3.1f1` (caught in `unityMismatches`),
    - overlaps a Harmony patch target with another enabled mod (caught in `harmonyOverlaps`),
    - declares a missing dependency & enabled incompatibility (caught in `missingDependencies` / `incompatibilities`).

- [ ] **Step 2: Run compat tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: FAIL on new Task 3 tests.

- [ ] **Step 3: Implement UnityFS parser, `Mono.Cecil` assembly indexer, and `Invoke-ModBinaryScan` in `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`**
  - Load `Mono.Cecil.dll` once per process; read all target & game DLLs via `[System.IO.MemoryStream]::new([System.IO.File]::ReadAllBytes($path))` + `ReaderParameters(ReadSymbols = $false)` so no file handles stay open.
  - Walk `TypeReferences`, `MemberReferences`, `[HarmonyPatch]` attributes, `Transpiler` methods, IL instructions (`ldstr` + `ldtoken` before `AccessTools.*` / `Type.GetType` / `GetMethod` / `GetField`), `[BepInDependency]` attributes, and `EmbeddedResource` streams.
  - Return all array fields via unary comma.

- [ ] **Step 4: Run compat tests to verify pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: All Task 2 & Task 3 tests PASS.

---

### Task 4: GitHub Signals, Verdict Floor, AI Client & Scan Orchestrator

**Files:**
- Modify: `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`
- Test: `NOMM-GitHub-Updater\tests\test_compat.ps1`

**Interfaces:**
- Consumes: `Invoke-CachedJsonGet`, `Get-AiApiKey`, `Get-AiProviderDefaults`, `Load-Config`, `Load-State`, `Save-State`, `Invoke-DownloadFile` (`nomm_gh_updater.ps1`), plus Tasks 2–3
- Produces:
  - `Get-ModGitHubSignals -Repo <string> -State <object> -Token <string> -GameExeLastWriteUtc <datetime>` → `[PSCustomObject]@{ releaseTag; releasePublishedUtc; releasePredatesGame; releaseNotes; openIssues = [object[]]; readmeExcerpt }`
  - `Resolve-DeterministicCompatVerdict -BinaryScan <object> -LogHealth <object> -GitHubSignals <object> -GameProfile <object> -ModMeta <hashtable> -TargetMode <string>` → `[PSCustomObject]@{ verdict; minAllowedVerdict; hardFailures = [object[]]; structuralWarnings = [object[]]; softWarnings = [object[]]; historicalLogErrors = [object[]]; defaultSummary }`
  - `Get-AiProviderModels -BaseUrl <string> -ApiKey <string>` → `[object[]]` of model ID strings
  - `Invoke-CompatAiAnalysis -Payload <hashtable> -Deterministic <object> -Config <object> -ApiKey <string> -HttpPostOverride <scriptblock>` → `[PSCustomObject]@{ verdict; confidence; summary; risks = [object[]]; recommendations = [object[]]; aiStatus; aiNote; modelUsed }`
  - `Invoke-ModCompatibilityScan -GameDir <string> -ToolDataDir <string> -Request <hashtable> -OnProgress <scriptblock>` → complete report object ready for `ConvertTo-Json -Depth 10`

- [ ] **Step 1: Write failing tests in `NOMM-GitHub-Updater\tests\test_compat.ps1`**
  Add tests for:
  - **Pending update log-error rule:** When `TargetMode = "update"` and old installed mod has critical `LogOutput.log` errors, `hardFailures` is empty (not locked to `likely_broken`) and errors appear in `historicalLogErrors`; when `TargetMode = "installed"`, the same log errors trigger `hardFailures` (`minAllowedVerdict = "likely_broken"`).
  - **Three-tier floor & fenced JSON parsing:**
    - AI returns markdown-fenced JSON (` ```json ... ``` `) trying to downgrade `hardFailures` → clamped to `likely_broken`.
    - AI tries to downgrade `structuralWarnings` (UnityFS mismatch) → clamped to `caution`.
    - AI downgrades `softWarnings` only (older `gameVersion` / release date) → allowed to become `likely_compatible`.
    - AI escalates `likely_compatible` to `caution` based on GitHub issues → respected.
  - **No-key / error fallback:** Missing `aiApiKey` or simulated HTTP error returns `aiStatus = "skipped"` / `"error"` with deterministic verdict and plain-English summary.
  - **Single-element array JSON serialization:** `ConvertTo-Json -Depth 10` on a report with 1 item per list serializes every list (`hardFailures`, `structuralWarnings`, `softWarnings`, `risks`, `recommendations`) as a JSON array `[...]`.

- [ ] **Step 2: Run compat tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: FAIL on new Task 4 tests.

- [ ] **Step 3: Implement GitHub signals, verdict resolver, AI client, and `Invoke-ModCompatibilityScan` in `NOMM-GitHub-Updater\nomm_compat_scanner.ps1`**
  - Use `HttpWebRequest` with 30s timeout and `Authorization: Bearer <key>` for `GET <baseUrl>/models` and `POST <baseUrl>/chat/completions`.
  - Keep AI prompt payload compact (~4–8 KB max) by truncating README/release notes/issue bodies.
  - In `Invoke-ModCompatibilityScan`, always create `local\scan-tmp\<guid>` for `update`/`catalog`/`github` modes and delete it in `finally`.

- [ ] **Step 4: Run compat tests to verify pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  Expected: All compat tests PASS (0 failed).

---

### Task 5: GUI Server Endpoints & Config Hydration

**Files:**
- Modify: `NOMM-GitHub-Updater\nomm_gh_gui.ps1` (`Build-SafeConfigPayload`, `POST /api/settings`, new routes `/api/compat/log-health`, `/api/ai/models`, `/api/compat/scan/stream`)
- Test: `NOMM-GitHub-Updater\tests\test_gui.ps1`

**Interfaces:**
- Consumes: `Get-AiApiKey`, `Save-AiApiKey`, `Get-AiProviderDefaults` (`nomm_gh_updater.ps1`), `Get-InstalledModLogHealth`, `Get-AiProviderModels`, `Invoke-ModCompatibilityScan` (`nomm_compat_scanner.ps1`)
- Produces:
  - `GET /` injects `aiProvider`, `aiBaseUrl`, `aiModel`, `hasAiKey` into `__INITIAL_CONFIG__` (never raw `aiApiKey`)
  - `POST /api/settings` persists `aiProvider`, `aiBaseUrl`, `aiModel`, optional `aiApiKey`, and `clearAiKey`, returning updated `config` payload
  - `GET /api/compat/log-health` → `{ ok: true, byModId: { ... }, logPresent: bool }`
  - `GET /api/ai/models` → `{ ok: true, models: [...] }` (or clean `{ ok: false, error: "..." }` if unconfigured)
  - `POST /api/compat/scan/stream` → NDJSON progress events `{ type: "progress", stage, message, percent }` ending with `{ type: "result", report: { ... } }` (or `{ type: "error", error: "..." }`)

- [ ] **Step 1: Write failing tests in `NOMM-GitHub-Updater\tests\test_gui.ps1`**
  Add tests verifying:
  - `GET /` HTML `__INITIAL_CONFIG__` includes `aiProvider`, `aiBaseUrl`, `aiModel`, `hasAiKey` (and never contains the raw key value).
  - `POST /api/settings` saves `aiProvider`, `aiBaseUrl`, `aiModel`, `aiApiKey` → `hasAiKey: true`; `clearAiKey: true` → `hasAiKey: false`, while preserving `hasToken` (`githubToken`).
  - `GET /api/compat/log-health` returns `ok: true` and surfaces synthetic `LogOutput.log` errors.
  - `POST /api/compat/scan/stream` on an installed fixture mod streams NDJSON `progress` events and a final `result` event with `report.verdict`.

- [ ] **Step 2: Run GUI tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_gui.ps1"`
  Expected: FAIL on new Task 5 endpoint tests.

- [ ] **Step 3: Implement dot-sourcing and new endpoints in `NOMM-GitHub-Updater\nomm_gh_gui.ps1`**
  - Dot-source `nomm_compat_scanner.ps1` right after `nomm_gh_updater.ps1` (protecting `$savedGameDir`/`$savedToolDataDir`).
  - Add `/api/compat/log-health`, `/api/ai/models`, `/api/compat/scan/stream`, and extend `Build-SafeConfigPayload` + `POST /api/settings`.

- [ ] **Step 4: Run GUI tests to verify pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_gui.ps1"`
  Expected: All GUI tests PASS (0 failed).

---

### Task 6: Web UI — Settings AI Panel, Compatibility Report Cards & Log Health Badges

**Files:**
- Modify: `NOMM-GitHub-Updater\ui.html`
- Test: `NOMM-GitHub-Updater\tests\test_gui.ps1` (HTML/JS smoke assertions for new UI controls & safe rendering)

**Interfaces:**
- Consumes: `__INITIAL_CONFIG__`, `POST /api/settings`, `GET /api/ai/models`, `GET /api/compat/log-health`, `POST /api/compat/scan/stream`

- [ ] **Step 1: Write failing UI structure/contract tests in `NOMM-GitHub-Updater\tests\test_gui.ps1`**
  Assert `GET /` serves the new Settings AI controls (`settingAiProvider`, `settingAiBaseUrl`, `settingAiModel`, `settingAiKey`, `btnLoadAiModels`, `btnClearAiKey`), Mod Details compatibility controls (`btnCheckCompat`, `btnScanInstalledCompat`, `detailsCompatPanel`), Add GitHub Mod compatibility controls (`btnAddCheckCompat`, `addCompatPanel`), and CSS tokens for verdict badges (`compat-badge-ok`, `compat-badge-caution`, `compat-badge-broken`).

- [ ] **Step 2: Run GUI tests to verify failure**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_gui.ps1"`
  Expected: FAIL on missing UI elements.

- [ ] **Step 3: Implement UI additions in `NOMM-GitHub-Updater\ui.html`**
  - **Settings Modal:** AI Compatibility Scanner section (Provider preset selector auto-filling Base URL, Model input + `<datalist>` + "Load Models" button, API Key password field + hydrated status + "Clear AI Key" button + note that AI keys are never exported).
  - **Mod Details Modal:**
    - When installed with an available update: primary **"Check Update Compatibility"** button (`targetMode: "update"`) + secondary **"Scan Installed"** button (`targetMode: "installed"`).
    - Otherwise: single **"Check Compatibility"** button (`installed` or `catalog`).
    - Inline streaming progress bar + reusable safe DOM `renderCompatReport(container, report)` card above README (verdict badge, confidence, Local+AI / Local-Only pill, plain-English summary, risks, recommendations, collapsible Technical Findings).
  - **Add GitHub Mod Modal (`addDialog`):** **"Check Compatibility"** button next to "Install Mod" (enabled once Preview succeeds and an asset is selected), running `targetMode: "github"` and rendering `renderCompatReport` inline.
  - **Installed Mods Table:** Fetch `GET /api/compat/log-health` alongside status refresh and render a subtle clickable runtime-error badge on affected rows.
  - Style all new badges, cards, and progress bars using semantic Light/Dark CSS variables (no hardcoded dark hex colors).

- [ ] **Step 4: Run full verification across all three test suites**
  Run:
  - `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  - `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_compat.ps1"`
  - `powershell -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_gui.ps1"`
  Expected: 100% PASS across all three suites, 0 failures.
