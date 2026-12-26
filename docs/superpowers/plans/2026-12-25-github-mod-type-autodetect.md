# GitHub Mod Auto-Detection Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Automatically detect whether a GitHub mod is a BepInEx Plugin or a Blueprinter Addon during Preview (via GitHub metadata) and Install (via downloaded payload inspection), and extract hybrid/addon zips cleanly.

**Architecture:** Add pure, testable detection helpers (`Get-GitHubRepoMetadata`, `Resolve-GitHubModTypePreview`, `Test-ModAssetIsBlueprinterAddon`) and clean addon-prefix stripping in `nomm_gh_updater.ps1`, then wire them into both the CLI workflow (`Invoke-AddGitHubModWorkflow`) and the Web GUI (`/api/add/preview`, `/api/add/install`, `ui.html`).

**Tech Stack:** Windows PowerShell 5.1, .NET `System.IO.Compression.ZipFile`, `Mono.Cecil` (optional, read-only), vanilla HTML/JS.

**Spec:** `NOMM-GitHub-Updater/docs/superpowers/specs/2026-12-25-github-mod-type-autodetect-design.md`

## Global Constraints
- PowerShell 5.1 with `Set-StrictMode -Version Latest` — use `Get-ObjectProperty` / `PSObject.Properties` for optional fields.
- Write all JSON files as UTF-8 without BOM (`Write-Utf8NoBom`), `ConvertTo-Json -Depth 10`.
- All GitHub metadata API calls must go through `Invoke-CachedJsonGet -IsGitHubApi` and fail gracefully (return empty metadata on error).
- Never classify `com.nikkorap.blueprinter` / `nikkorap/noblueprinter-releases` as an addon.
- Respect explicit user overrides (`autoDetectType = false` in GUI, or explicit choice in CLI).
- Keep `[hidden] { display: none !important; }` and semantic CSS variables in `ui.html`.

## Review Focus
1. **Blueprinter core repo itself (`nikkorap/NOBlueprinter-Releases`)**: Mentions "Blueprinter" and ".nobp" in its README/releases — must still be classified as `plugin`, never `addon`.
2. **Regular BepInEx plugin whose README casually mentions Blueprinter compatibility**: E.g., "Works with Blueprinter installed" — should NOT trigger false-positive addon detection during Preview, and even if guessed wrong, Stage 2 payload inspection must correct it back to `plugin`.
3. **Hybrid zip with both `BepInEx/plugins/com.nikkorap.blueprinter/addons/*.nobp` and `BepInEx/plugins/*.dll` (like `FS85C-Bullshark`)**: Stage 2 must detect `addon`, and `Install-ModAsset` must strip both `BepInEx/plugins/com.nikkorap.blueprinter/addons/` and `BepInEx/plugins/` so both files land cleanly inside `addons\<modName>\` without double-nested `com.nikkorap.blueprinter\addons\` folders.
4. **User manually overrides type in UI**: Clicking the other radio button sets `manualOverride = true` (`autoDetectType: false`), so Install honors the user's explicit choice instead of reverting it.
5. **GitHub API rate limit / missing README on Preview**: `Get-GitHubRepoMetadata` returns empty strings cleanly without throwing, so Preview still succeeds using release assets/body.

---

### Task 1: Stage 1 Preview Detection (`Get-GitHubRepoMetadata` & `Resolve-GitHubModTypePreview`)

**Files:**
- Modify: `NOMM-GitHub-Updater/nomm_gh_updater.ps1`
- Test: `NOMM-GitHub-Updater/tests/test_updater.ps1`

**Interfaces:**
- Consumes: `Invoke-CachedJsonGet`, `Get-ObjectProperty`, `$script:BlueprinterId`
- Produces:
  - `Get-GitHubRepoMetadata -Owner <string> -Repo <string> -State <object> [-MockTransport <scriptblock>]` -> `[pscustomobject]@{ Description; Topics; ReadmeText }`
  - `Resolve-GitHubModTypePreview [-RepoKey <string>] [-ExistingNomnom <object>] [-Candidates <object[]>] [-Release <object>] [-RepoMetadata <object>]` -> `[pscustomobject]@{ Type; Confidence; Reason }`

- [ ] **Step 1: Write failing unit tests in `tests/test_updater.ps1`**
  Add tests covering:
  - NOMNOM addon match -> `addon` (`high`)
  - Direct `.nobp` asset -> `addon` (`high`)
  - `nikkorap/noblueprinter-releases` with Blueprinter/.nobp in README -> `plugin` (`high`)
  - `.zip` asset with Bullshark-like description/README mentioning `(Blueprinter)` and `.nobp` -> `addon` (`medium`)
  - `.zip` asset with plugin README mentioning "compatible with Blueprinter" (no `.nobp`, no requires Blueprinter) -> `plugin` (`low`)
  - `Get-GitHubRepoMetadata` with mock transport returning 200 for repo + base64 README, and returning 404/error gracefully without throwing.

- [ ] **Step 2: Run `tests/test_updater.ps1` to verify the new tests fail**
  Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: FAIL (functions not defined).

- [ ] **Step 3: Implement `Get-GitHubRepoMetadata` and `Resolve-GitHubModTypePreview` in `nomm_gh_updater.ps1`**
  - `Get-GitHubRepoMetadata`: calls `Invoke-CachedJsonGet` for `/repos/$Owner/$Repo` and `/repos/$Owner/$Repo/readme` (decodes base64 `.content` safely, truncates README to first 16 KB for fast regex matching). Never throws on non-200.
  - `Resolve-GitHubModTypePreview`:
    1. If `$ExistingNomnom` present -> return its type (`addon` if `Type -eq 'addon'` or `Extends.id -ieq $script:BlueprinterId`, else `plugin`), `Confidence = 'high'`.
    2. If `$RepoKey -ieq 'nikkorap/noblueprinter-releases'` -> `plugin`, `high`, `'Blueprinter core plugin'`.
    3. If any candidate ends in `.nobp` -> `addon`, `high`, `'Release includes a .nobp Blueprinter package'`.
    4. Combine repo description, topics, release name/body, and README text. Match strong Blueprinter addon signals:
       - `\.nobp\b`
       - `(?i)(com\.nikkorap\.blueprinter|blueprinter)[/\\]addons`
       - `(?i)\(blueprinter\)`
       - `(?i)\b(requires?|needs?|built\s+with|for)\b[^.\r\n]{0,60}\bblueprinter\b`
       - `(?i)\bblueprinter\s+(addon|add-on|aircraft|jet|plane|vehicle|pack|weapon|mod)\b`
       If matched -> `addon`, `medium`, with a concise plain-English reason.
    5. Otherwise -> `plugin`, `low`, `'Defaulted to BepInEx Plugin (verified on install)'`.

- [ ] **Step 4: Run `tests/test_updater.ps1` to verify all tests pass**
  Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: All tests PASS.

---

### Task 2: Stage 2 Payload Inspection (`Test-ModAssetIsBlueprinterAddon`) & Clean Addon Zip Extraction (`Install-ModAsset`)

**Files:**
- Modify: `NOMM-GitHub-Updater/nomm_gh_updater.ps1`
- Test: `NOMM-GitHub-Updater/tests/test_updater.ps1`

**Interfaces:**
- Consumes: `Install-ModAsset`, `$script:BlueprinterId`, `$script:ResolvedGameDir`
- Produces:
  - `Test-ModAssetIsBlueprinterAddon -AssetPath <string> [-AssetFileName <string>] [-GameDir <string>]` -> `[pscustomobject]@{ IsAddon; Type; Confidence; Reason }`
  - Updated `Install-ModAsset` handling hybrid/addon zips cleanly.

- [ ] **Step 1: Write failing unit tests in `tests/test_updater.ps1`**
  Add tests covering:
  - `.nobp` file -> `IsAddon = $true`, `Type = 'addon'`, `Confidence = 'high'`
  - `.zip` containing a `.nobp` + `.dll` (Bullshark hybrid layout: `BepInEx/plugins/com.nikkorap.blueprinter/addons/FS85C.nobp` and `BepInEx/plugins/FS85CAvionics.dll`) -> `IsAddon = $true`, `Type = 'addon'`, `Confidence = 'high'`
  - `.zip` containing only `BepInEx/plugins/MyMod/MyMod.dll` -> `IsAddon = $false`, `Type = 'plugin'`, `Confidence = 'high'`
  - `.zip` containing `BepInEx/plugins/com.nikkorap.blueprinter/addons/MyPlane/MyPlane.dll` -> `IsAddon = $true`, `Type = 'addon'`, `Confidence = 'high'`
  - Standalone `.dll` (real installed Blueprinter addon DLL if present, or mock/real `Mono.Cecil` check) -> `IsAddon = $true` for embedded `.nobp` addon, `IsAddon = $false` for `Blueprinter_2.2.2.dll` itself!
  - `Install-ModAsset` on the Bullshark hybrid zip into `addons\FS85C-Bullshark`: both `FS85C.nobp` and `FS85CAvionics.dll` land directly inside `addons\FS85C-Bullshark\` (no nested `com.nikkorap.blueprinter\addons\` subfolder).

- [ ] **Step 2: Run `tests/test_updater.ps1` to verify the new tests fail**
  Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: FAIL.

- [ ] **Step 3: Implement `Test-ModAssetIsBlueprinterAddon` and update `Install-ModAsset` in `nomm_gh_updater.ps1`**
  - `Test-DllIsBlueprinterAddon` (internal helper): loads `Mono.Cecil.dll` once from `$GameDir\BepInEx\core\Mono.Cecil.dll` if available; opens DLL with `FileStream` (`FileMode.Open, FileAccess.Read, FileShare.ReadWrite`); checks:
    - If `BepInPlugin` attribute GUID is `com.nikkorap.blueprinter` -> return `$false` (Blueprinter core itself).
    - If any `$asm.MainModule.Resources` name ends with `.nobp` -> return `$true` (`'DLL contains an embedded .nobp Blueprinter package'`).
    - If any `BepInDependency` attribute references `com.nikkorap.blueprinter` -> return `$true` (`'DLL declares a Blueprinter dependency'`).
  - `Test-ModAssetIsBlueprinterAddon`:
    - `.nobp` -> `IsAddon = $true`, `Type = 'addon'`, `Confidence = 'high'`.
    - `.dll` -> uses `Test-DllIsBlueprinterAddon`.
    - `.zip` -> opens read-only with `ZipFile::OpenRead`:
      - Any entry ending in `.nobp` -> `addon` (`high`).
      - Any entry matching `(?i)(^|/)(com\.nikkorap\.blueprinter|blueprinter)/addons/` -> `addon` (`high`).
      - Any `.dll` entry (not matching `(?i)^blueprinter`) -> extract small temp copy (or stream) and run `Test-DllIsBlueprinterAddon` (clean up temp in `finally`).
      - Otherwise -> `plugin` (`high`).
  - `Install-ModAsset`:
    - When extracting a `.zip` for any mod other than `$script:BlueprinterId`:
      - Recognize `(?i)^BepInEx/plugins/(?:com\.nikkorap\.blueprinter|blueprinter)/addons/` entries!
      - If ALL entries are under `BepInEx/plugins/com.nikkorap.blueprinter/addons/<single>/`, strip that prefix (just like `BepInEx/plugins/<single>/`).
      - Otherwise, for hybrid zips where all entries are under `BepInEx/plugins/` and some are under `BepInEx/plugins/com.nikkorap.blueprinter/addons/`, strip the `BepInEx/plugins/(?:com\.nikkorap\.blueprinter|blueprinter)/addons/` prefix on addon entries and `BepInEx/plugins/` on plugin entries so both land cleanly in `$TargetFolder`.

- [ ] **Step 4: Run `tests/test_updater.ps1` to verify all tests pass**
  Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"`
  Expected: All tests PASS.

---

### Task 3: Wire Auto-Detection into CLI (`Invoke-AddGitHubModWorkflow`) and GUI Backend (`nomm_gh_gui.ps1`)

**Files:**
- Modify: `NOMM-GitHub-Updater/nomm_gh_updater.ps1` (`Invoke-AddGitHubModWorkflow`)
- Modify: `NOMM-GitHub-Updater/nomm_gh_gui.ps1` (`/api/add/preview`, `/api/add/install`, `/api/add/install/stream`)
- Test: `NOMM-GitHub-Updater/tests/test_gui.ps1`

**Interfaces:**
- Consumes: `Get-GitHubRepoMetadata`, `Resolve-GitHubModTypePreview`, `Test-ModAssetIsBlueprinterAddon`
- Produces:
  - `/api/add/preview` JSON adds `detectionConfidence` and `detectionReason` alongside `suggestedType`.
  - `/api/add/install` & `/api/add/install/stream` accept optional boolean `autoDetectType` (default `$true`) and return `installedType` in done payload.

- [ ] **Step 1: Update `Invoke-AddGitHubModWorkflow` in `nomm_gh_updater.ps1`**
  - Fetch `Get-GitHubRepoMetadata` when not in NOMNOM and no direct `.nobp` asset; call `Resolve-GitHubModTypePreview`.
  - Display the detected type & reason before prompting.
  - Track whether the user explicitly chose `1`/`2` or passed `-ForcedType`. If auto (pressed Enter or `-Yes`), run `Test-ModAssetIsBlueprinterAddon` after downloading and adjust `$modType` and `$targetFolder` before `Install-ModAsset`.

- [ ] **Step 2: Update `/api/add/preview` and `/api/add/install*` in `nomm_gh_gui.ps1`**
  - In `/api/add/preview`: call `Get-GitHubRepoMetadata` (only if not in NOMNOM and no direct `.nobp` asset), then `Resolve-GitHubModTypePreview`. Include `suggestedType`, `detectionConfidence`, `detectionReason` in response.
  - In `/api/add/install` and `/api/add/install/stream`:
    - Read `autoDetectType` (default `$true` if omitted, `$false` if explicitly `false`).
    - Download asset to `$tmpFile` first.
    - If `$autoDetectType` and `$null -eq $existingNomnom`: call `Test-ModAssetIsBlueprinterAddon -AssetPath $tmpFile -AssetFileName $picked.Name -GameDir $script:ResolvedGameDir`. If `$detected.Type -ne $modType`, update `$modType = $detected.Type` and emit a progress message explaining the verified type.
    - Compute `$targetFolder` using the final `$modType`, then call `Install-ModAsset` and save config/metadata with `$modType`.
    - Return `installedType = $modType` in the JSON response.

- [ ] **Step 3: Add GUI test coverage in `tests/test_gui.ps1` and run all test suites**
  Run: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "NOMM-GitHub-Updater\tests\test_updater.ps1"` and `test_gui.ps1`
  Expected: All tests PASS.

---

### Task 4: Update Web UI (`ui.html`) & End-to-End Verification against `FS85C-Bullshark`

**Files:**
- Modify: `NOMM-GitHub-Updater/ui.html`
- Test: `NOMM-GitHub-Updater/tests/test_gui.ps1`

**Interfaces:**
- Consumes: `/api/add/preview` (`suggestedType`, `detectionConfidence`, `detectionReason`) and `/api/add/install/stream` (`autoDetectType`)

- [ ] **Step 1: Update Add GitHub Mod modal in `ui.html`**
  - Add a subtle auto-detection status hint (`#addTypeHint`) inside the "Install as" field showing e.g. `Auto-detected: Blueprinter Addon (Repo/release notes indicate a Blueprinter addon)` or `Manual override` if the user clicks the other radio button.
  - Reset `state.addTypeManualOverride = false` on modal open and on each Preview; set it to `true` when the user manually changes `input[name="addType"]`.
  - Send `autoDetectType: !state.addTypeManualOverride` in the `/api/add/install/stream` POST body.

- [ ] **Step 2: Run full test suite (`test_updater.ps1`, `test_gui.ps1`, `test_compat.ps1`)**
  Run all three test scripts and confirm 0 failures.

- [ ] **Step 3: Verify live preview detection against `https://github.com/deworadityapanji-ai/FS85C-Bullshark`**
  Run a quick non-destructive verification calling `Get-LatestGitHubRelease` + `Get-GitHubRepoMetadata` + `Resolve-GitHubModTypePreview` on `deworadityapanji-ai/FS85C-Bullshark` (or via the local GUI preview API) to confirm it detects `addon` automatically!
