# Mod Pack Export & Import Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add mod pack export (JSON file + clipboard) and import/apply (preview + exact version matching + optional exact-match disabling) to NOMM-GitHub-Updater.

**Architecture:** Core export, preview planning, and apply orchestration live in `nomm_gh_updater.ps1` reusing existing `Get-InstalledMods`, `Install-ModAsset`, `Backup-ModFolder`, `Set-ModEnabledState`, and `ConvertTo-NommMetaJson`. `nomm_gh_gui.ps1` exposes three authenticated routes (`/api/modpack/export`, `/api/modpack/preview`, `/api/modpack/apply/stream`). `ui.html` adds a topbar **Mod Pack** button and a tabbed `#modPackDialog` modal with live preview and NDJSON progress streaming.

**Tech Stack:** Windows PowerShell 5.1, self-contained HTML/CSS/JS (`ui.html`), TCP HTTP server (`nomm_gh_gui.ps1`).

**Spec:** `NOMM-GitHub-Updater/docs/superpowers/specs/2026-12-25-mod-pack-export-import-design.md`

## Global Constraints
- PowerShell 5.1 only: use `ConvertTo-Json -Depth 10`, prevent 1-element array unwrapping with `return , ([object[]]$list.ToArray())` or `[object[]]@(...)` (never both), write JSON as UTF-8 without BOM (`Write-Utf8NoBom`), and use `Get-ObjectProperty` under `Set-StrictMode -Version Latest`.
- Never delete or overwrite `BepInEx\plugins\com.nikkorap.blueprinter\addons\` when installing or changing Blueprinter's version.
- Never disable Blueprinter while any enabled Blueprinter addon exists; always disable addons before Blueprinter, and always install/enable/version-match Blueprinter before addons.
- Block `Invoke-ModPackApply` while `NuclearOption.exe` is running (unless `-SkipProcessCheck`).
- Never bundle binary mod payloads, secrets (`githubToken`, `aiApiKey`), or disabled mods in the exported pack.
- Validate download URLs to `http://` or `https://` before downloading; reject invalid or unsupported pack schemas cleanly.
- In `ui.html`, keep `[hidden] { display: none !important; }`, semantic CSS variables (light & dark themes), no `innerHTML` with untrusted pack strings (use `textContent` / DOM creation), and release `state.busy` before a single post-batch `refreshStatus()`.

## Review Focus
- **Invalid/malformed JSON or wrong `schemaVersion`:** `Get-ModPackPlan` and `Invoke-ModPackApply` throw a clear validation error instead of partially modifying mods.
- **Disabled mod in pack already matches exact version:** Planned as `Enable` (not `Install` or `VersionChange`) and re-enabled via `Set-ModEnabledState` without re-downloading.
- **Disabled mod in pack has a different version:** Planned as `VersionChange`, backed up, enabled/moved to target folder, and updated to the pack's exact version.
- **Exact-match disable with Blueprinter + addons:** Extra addons are disabled before Blueprinter so the Blueprinter guard never blocks a valid exact-match sync.
- **Blueprinter already installed at different version with existing addons:** Changing Blueprinter's version preserves `addons\` and backs up the old Blueprinter DLL.

---

### Task 1: Core Mod Pack Export, Plan, and Apply in `nomm_gh_updater.ps1`

**Files:**
- Modify: `NOMM-GitHub-Updater/nomm_gh_updater.ps1`
- Test: `NOMM-GitHub-Updater/tests/test_updater.ps1`

**Interfaces:**
- Consumes: `Get-InstalledMods`, `Compare-ModVersion`, `ConvertFrom-GitHubUrl`, `Invoke-DownloadFile`, `Backup-ModFolder`, `Install-ModAsset`, `ConvertTo-NommMetaJson`, `Write-Utf8NoBom`, `Set-ModEnabledState`, `Save-Config`, `Get-ObjectProperty`
- Produces:
  - `Export-ModPack -GameDir <string> -Config <obj> [-NomnomIndex <obj>]` -> `[ordered]@{ schemaVersion = 1; exportedAt = ...; toolVersion = ...; mods = [object[]]@(...); unmanagedMods = [object[]]@(...) }`
  - `Get-ModPackPlan -Pack <obj> -GameDir <string> -Config <obj> [-DisableOthers <bool>]` -> `[ordered]@{ install = ...; versionChange = ...; enable = ...; alreadyExact = ...; disable = ...; manualMods = ...; warnings = ... }`
  - `Invoke-ModPackApply -Pack <obj> -GameDir <string> -Config <obj> [-DisableOthers <bool>] [-ProgressCallback <scriptblock>] [-SkipProcessCheck] [-LocalAssetResolver <scriptblock>]` -> `[ordered]@{ installed = ...; versionChanged = ...; enabled = ...; disabled = ...; skipped = ...; warnings = ...; errors = ... }`

- [ ] **Step 1: Add unit tests to `tests/test_updater.ps1`** covering:
  - `Export-ModPack` includes only enabled NOMM plugins, enabled Blueprinter addons, enabled GitHub mods, and unmanaged mods (excludes disabled mods and secrets).
  - `Get-ModPackPlan` correctly classifies `install`, `versionChange` (both upgrade & downgrade, enabled & disabled), `enable` (exact version disabled), `alreadyExact`, `disable` (toggled by `-DisableOthers`), and `manualMods`, and rejects invalid `schemaVersion`.
  - `Invoke-ModPackApply` (using `-SkipProcessCheck` and `-LocalAssetResolver` for offline deterministic testing):
    - Installs Blueprinter before addons, preserves `addons\` when changing Blueprinter version, backs up old version before version change, enables exact-match disabled mods without downloading, and disables extra addons before extra plugins in exact-match mode.
- [ ] **Step 2: Run `tests/test_updater.ps1` to verify new tests fail**
- [ ] **Step 3: Implement `Export-ModPack`, `Get-ModPackPlan`, and `Invoke-ModPackApply` in `nomm_gh_updater.ps1`**
- [ ] **Step 4: Run `tests/test_updater.ps1` to verify all tests pass**

---

### Task 2: HTTP API Routes in `nomm_gh_gui.ps1`

**Files:**
- Modify: `NOMM-GitHub-Updater/nomm_gh_gui.ps1`
- Test: `NOMM-GitHub-Updater/tests/test_gui.ps1`

**Interfaces:**
- Consumes: `Export-ModPack`, `Get-ModPackPlan`, `Invoke-ModPackApply`, `Write-JsonResponse`, `Write-NdjsonStreamStart`, `Write-NdjsonEvent`, `Read-RequestJson`
- Produces:
  - `GET /api/modpack/export` -> `{ ok = $true; pack = ...; fileName = "nuclear-option-modpack-YYYY-MM-DD.json" }`
  - `POST /api/modpack/preview` -> `{ ok = $true; plan = ... }`
  - `POST /api/modpack/apply/stream` -> NDJSON `progress`, `result`, `error` events

- [ ] **Step 1: Add end-to-end HTTP tests to `tests/test_gui.ps1`** testing `GET /api/modpack/export`, `POST /api/modpack/preview` (with `disableOthers: true` and `false`, plus invalid schema returning 400), and `POST /api/modpack/apply/stream` (enabling/disabling mods cleanly).
- [ ] **Step 2: Run `tests/test_gui.ps1` to verify new tests fail**
- [ ] **Step 3: Add the three routes to `nomm_gh_gui.ps1`**
- [ ] **Step 4: Run `tests/test_gui.ps1` to verify all tests pass**

---

### Task 3: Mod Pack Modal UI in `ui.html`

**Files:**
- Modify: `NOMM-GitHub-Updater/ui.html`

**Interfaces:**
- Consumes: `GET /api/modpack/export`, `POST /api/modpack/preview`, `POST /api/modpack/apply/stream`, `api()`, `apiStream()`, `showToast()`, `showProgress()`, `hideProgress()`, `refreshStatus()`
- Produces:
  - Topbar button `#modPackBtn` ("Mod Pack") next to `#exportBtn`
  - Modal `#modPackDialog` with `Export` and `Import` tabs:
    - Export tab: enabled count summary, unmanaged local mods warning list, Download `.json` button, Copy JSON button
    - Import tab: `.json` file picker + paste textarea, `Exact match: disable other enabled mods not in this pack` checkbox (default checked), categorized preview sections (Install, Change version, Enable, Already exact, Disable, Manual/local warnings), `Apply Mod Pack` button

- [ ] **Step 1: Add CSS styles for `#modPackDialog` preview groups and tabs using existing semantic CSS variables (light & dark compatible)**
- [ ] **Step 2: Add `#modPackBtn` in topbar and `#modPackDialog` markup**
- [ ] **Step 3: Add JS handlers for Export, file/paste Import preview, and NDJSON Apply with single post-batch `refreshStatus()`**
- [ ] **Step 4: Verify all existing + new PowerShell tests (`test_updater.ps1`, `test_gui.ps1`, `test_compat.ps1`) pass**
