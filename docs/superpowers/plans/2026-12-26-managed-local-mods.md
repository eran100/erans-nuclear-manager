# Managed Local Mods Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Promote unmanaged local mods (folders and loose `.dll`/`.nobp` files across `plugins\`, `addons\`, and `disabledPlugins\`) into first-class `Local` entries in the main mod list with Enable/Disable toggles, Uninstall (with backup), DLL version detection, and compatibility scanner support, removing the separate read-only "Unmanaged local mods" UI box.

**Architecture:** `Get-InstalledMods` returns a new `LocalMods` array (with `Source = 'Local'` and `Kind = 'folder'|'file'`) alongside `NommMods` and `GitHubMods`, while keeping `UnmanagedMods` populated with enabled local mods so `Export-ModPack` and CLI/test compatibility stay intact. `Set-ModEnabledState`, `Remove-InstalledMod`, `Backup-ModFolder`, `Get-PluginDllMetadata`, `Invoke-ModScan`, `nomm_gh_gui.ps1`, `nomm_compat_scanner.ps1`, and `ui.html` are updated to support `Local` mods (both folder and single-file forms) natively without mutating files on disk or generating synthetic `meta.json`.

**Tech Stack:** Windows PowerShell 5.1, `Mono.Cecil` (read-only `MemoryStream`), self-contained HTML/CSS/JS (`ui.html`), custom PowerShell unit/integration tests (`tests/test_updater.ps1`, `tests/test_gui.ps1`, `tests/test_compat.ps1`).

**Spec:** `docs/superpowers/specs/2026-12-26-managed-local-mods-design.md`

## Global Constraints
- Never generate synthetic `meta.json` files or wrap loose `.dll`/`.nobp` files into folders.
- Block moving or removing mod folders/files while `NuclearOption.exe` is running.
- Preserve PowerShell 5.1 safety: `ConvertTo-Json -Depth 10`, UTF-8 without BOM, safe property access under `Set-StrictMode`, no 1-element array unwrapping or 2D double-wrapping.
- Skip GitHub API calls, Pin/Pre controls, and bulk update selection for `Source = 'Local'` mods.
- Keep `Export-ModPack` listing enabled local mods in `unmanagedMods` as manual/non-downloadable warnings.
- Never lock `.dll` files on disk (read via `FileStream(..., FileShare.ReadWrite)` into `MemoryStream`).

## Review Focus
1. **Disabled local addon re-enable destination:** A disabled local folder containing `.nobp` or a disabled loose `.nobp` file in `BepInEx\disabledPlugins\` must re-enable back into `BepInEx\plugins\com.nikkorap.blueprinter\addons\`, not `BepInEx\plugins\`.
2. **Loose file enable/disable & uninstall:** A loose `.dll` or `.nobp` file directly in `BepInEx\plugins\` must move cleanly to `BepInEx\disabledPlugins\<file>` on disable, move back on enable, and create a backup before deletion on uninstall.
3. **Name collision with tracked `githubMods` in `disabledPlugins\`:** A disabled GitHub-tracked mod folder (e.g., `FS85C-Bullshark` in `config.json` `githubMods`) has no `meta.json` and must NOT be duplicated as a `Local` mod.
4. **No duplicate or orphaned `Local` mods when `includeDisabledPlugins` is toggled:** Disabled local mods respect `includeDisabledPlugins`, while `/api/mod/toggle` and `/api/mod/uninstall` always scan with `includeDisabledPlugins = $true` so toggling works regardless of the setting.
5. **Compatibility scanner on loose `.dll`/`.nobp` local mod:** Scanning a loose single-file local mod in `nomm_compat_scanner.ps1` must not crash expecting a directory (`Get-ChildItem -Directory` / `Test-Path -PathType Container`).

---

### Task 1: Core Local Mod Discovery, Toggle, Backup & Uninstall (`nomm_gh_updater.ps1`)

**Files:**
- Modify: `nomm_gh_updater.ps1` (`Get-PluginDllMetadata`, `Get-InstalledMods`, `Backup-ModFolder`, `Set-ModEnabledState`, `Remove-InstalledMod`, `Invoke-ModScan`, `Show-StatusView`)
- Test: `tests/test_updater.ps1`

**Interfaces:**
- Produces on `Get-InstalledMods`: `LocalMods` array of objects with `Source = 'Local'`, `Kind = 'folder'|'file'`, `Id`, `FolderName`, `FolderPath`, `MetaPath = $null`, `Meta = $null`, `Location = 'enabled-plugin'|'enabled-addon'|'disabled'`, `Type = 'plugin'|'addon'`, `Version`, `MetaVersion = ''`, `IsCustomBuild = $false`, `CustomBuildReason = ''`, `DllFileName`, `DllPluginName`, `DllPluginVersion`, `DllProductVersion`, `Category = 'local'`, `FileName`, `DownloadUrl = ''`, `GitHubOwner = $null`, `GitHubRepoName = $null`, `RepoKey = $null`, `IncludePrereleases = $false`, `AssetPattern = ''`, `IsPinned = $false`.
- Produces on `Get-InstalledMods`: `UnmanagedMods` still populated with enabled `LocalMods` (`Name`, `Path`, `Location`, `Kind`) for `Export-ModPack` and backward compatibility.
- Produces on `Invoke-ModScan`: `Items` includes `LocalMods` with `Status = 'LOCAL'`, `NomnomVersion = ''`, `GitHubVersion = '-'`, `GitHubRelease = $null`, `Error = $null` (zero network calls).

- [ ] **Step 1: Add unit tests in `tests/test_updater.ps1`**
  Add tests covering:
  - Discovering enabled local folder, enabled loose `.dll`, disabled local folder, disabled local addon folder (containing `.nobp`), and disabled loose `.nobp`, while NOT duplicating a disabled `githubMods` folder.
  - Disabling and re-enabling a local folder, a loose `.dll` file, and a disabled local addon folder (verifying the addon re-enables into `BepInEx\plugins\com.nikkorap.blueprinter\addons\`).
  - Uninstalling a loose `.dll` local mod (verifying backup is created and file is deleted).
  - `Export-ModPack` still flags enabled local mods (and excludes disabled local mods) in `unmanagedMods`.

- [ ] **Step 2: Run `tests/test_updater.ps1` to verify new tests fail**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "Eran's Nuclear Manager\tests\test_updater.ps1"`
  Expected: FAIL on the new local-mod assertions.

- [ ] **Step 3: Implement local mod support in `nomm_gh_updater.ps1`**
  - `Get-PluginDllMetadata`: Accept either a directory (`Container`) or a single `.dll` file (`Leaf`).
  - `Get-InstalledMods`:
    - Scan non-`meta.json` folders across `enabled-plugin`, `enabled-addon`, and `disabled` (skipping any folder whose name matches a tracked `$Config.githubMods` entry).
    - Scan loose `.dll` and `.nobp` files across `enabled-plugin`, `enabled-addon`, and `disabled`.
    - Infer `Type = 'addon'` when `Location -eq 'enabled-addon'`, or loose file has `.nobp` extension, or folder contains any `.nobp` file (recursive). Otherwise `Type = 'plugin'`.
    - Read DLL metadata via `Get-PluginDllMetadata` for non-addon local mods (or `.dll` files) and populate `Version` from `DllPluginVersion` (fallback `''`).
    - Populate `LocalMods` and keep `UnmanagedMods` containing enabled local mods (`Location -ne 'disabled'`).
  - `Backup-ModFolder`: Support `PathType Leaf` (copy single file into timestamped backup folder and prune old backups).
  - `Set-ModEnabledState`: Support both `Container` and `Leaf` (`Test-Path -LiteralPath $Mod.FolderPath`), moving folder or file cleanly between `plugins\`/`addons\` and `disabledPlugins\`.
  - `Remove-InstalledMod`: Support both `Container` and `Leaf` (`Backup-ModFolder` + `Remove-Item`).
  - `Invoke-ModScan`: Append `LocalMods` to `Items` with `Status = 'LOCAL'` and skip network/GitHub checks.
  - `Show-StatusView`: Format `Local` source cleanly (e.g., `plugin (Local)`, `addon (Local)`, `disabled (Local)`).

- [ ] **Step 4: Run `tests/test_updater.ps1` to verify all tests pass**
  Run: `powershell -NoProfile -ExecutionPolicy Bypass -File "Eran's Nuclear Manager\tests\test_updater.ps1"`
  Expected: All tests PASS with 0 failures.

---

### Task 2: GUI Backend & Compatibility Scanner Support (`nomm_gh_gui.ps1`, `nomm_compat_scanner.ps1`)

**Files:**
- Modify: `nomm_gh_gui.ps1` (`Build-StatusPayload`, `/api/mod/toggle`, `/api/mod/uninstall`, `/api/compat/log-health`)
- Modify: `nomm_compat_scanner.ps1` (`Invoke-ModCompatibilityScan`, `Get-ModBinaryAnalysis` / single-file target handling)
- Test: `tests/test_gui.ps1`, `tests/test_compat.ps1`

**Interfaces:**
- Consumes: `Get-InstalledMods` (`LocalMods`), `Set-ModEnabledState`, `Remove-InstalledMod`, `Invoke-ModScan` (`Items` with `Status = 'LOCAL'`).
- Produces on `GET /api/status`: `mods` array includes `Local` mods with `kind` (`'folder'|'file'`), `source: 'Local'`, `status: 'LOCAL'`, `location`, `type`, `installedVersion`, `backupCount`.
- Produces on `POST /api/mod/toggle` and `POST /api/mod/uninstall`: resolves targets across `NommMods` + `GitHubMods` + `LocalMods`.

- [ ] **Step 1: Add GUI integration tests in `tests/test_gui.ps1`**
  Add a local folder mod and a loose `.dll` mod to the mock game directory in `tests/test_gui.ps1`, and assert:
  - `GET /api/status` includes both local mods in `mods` with `source == 'Local'` and `status == 'LOCAL'`.
  - `POST /api/mod/toggle` disables and re-enables both the local folder mod and the loose `.dll` mod.
  - `POST /api/mod/uninstall` uninstalls the loose `.dll` mod cleanly and creates a backup.

- [ ] **Step 2: Update `nomm_gh_gui.ps1` and `nomm_compat_scanner.ps1`**
  - `nomm_gh_gui.ps1`:
    - Include `kind = [string](Get-ObjectProperty -Object $m -Name 'Kind' -Default 'folder')` on each mod object in `Build-StatusPayload`.
    - Include `@($installed.LocalMods)` in lookup arrays for `/api/mod/toggle`, `/api/mod/uninstall`, `/api/compat/log-health`, and `/api/rollback` (if applicable).
  - `nomm_compat_scanner.ps1`:
    - Include `@($installedScan.LocalMods)` in `$allInstalled`.
    - When scanning an installed loose-file local mod (`Test-Path -LiteralPath $instMod.FolderPath -PathType Leaf`), stage or pass the single file safely so binary analysis inspects that file without failing on directory enumeration.

- [ ] **Step 3: Run `tests/test_gui.ps1` and `tests/test_compat.ps1`**
  Run:
  `powershell -NoProfile -ExecutionPolicy Bypass -File "Eran's Nuclear Manager\tests\test_gui.ps1"`
  `powershell -NoProfile -ExecutionPolicy Bypass -File "Eran's Nuclear Manager\tests\test_compat.ps1"`
  Expected: All tests PASS with 0 failures.

---

### Task 3: UI Integration & Removal of Unmanaged Box (`ui.html`)

**Files:**
- Modify: `ui.html` (CSS, Installed view toolbar & table, mod details modal, JS filter/render logic)
- Test: `tests/test_gui.ps1` (verify HTML no longer has `unmanagedBox` and has `Local` filter tab)

**Interfaces:**
- Consumes: `GET /api/status` (`mods` with `source === 'Local'`, `status === 'LOCAL'`, `kind`), `POST /api/mod/toggle`, `POST /api/mod/uninstall`.

- [ ] **Step 1: Update `ui.html`**
  - Remove `#unmanagedBox` HTML, `.unmanaged-box`/`.unmanaged-list` CSS, and `uBox`/`uList` rendering in `renderHeaderAndKpis()`.
  - Add a `Local` filter tab (`data-filter="local"`) in `#filterTabs` and handle `state.filter === 'local'` (`m.source === 'Local'`) in `getFilteredMods()`.
  - Render `LOCAL` status badge cleanly in `renderStatusBadge()` (and `Local` location suffix in `renderLocationBadge()`, e.g., `Plugin (Local)`, `Addon (Local)`, `Disabled (Local)`).
  - For `m.source === 'Local'`:
    - Keep `isActionable(m)` false so bulk update checkboxes stay disabled.
    - Hide `Pin` and `Pre` buttons in the row actions (since local mods have no remote repo to pin or track pre-releases for).
    - Keep Enable/Disable switch, clicking the mod name to open the Details modal (with Compatibility Check and Uninstall button), and Rollback button (if backups exist).
    - In the Details modal, show local info cleanly (source `Local (folder)` or `Local (file)`, hide remote-only Pin/Pre/GitHub links when absent).

- [ ] **Step 2: Run full test suite (`test_updater.ps1`, `test_gui.ps1`, `test_compat.ps1`)**
  Run all 3 test scripts and verify 0 failures.
