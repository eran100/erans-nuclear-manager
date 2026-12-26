# Mod Pack Export & Import — Design Spec

**Date:** 2026-12-25
**Project:** NOMM-GitHub-Updater
**Status:** Approved

## Intent & Why
Allow a player to export their currently enabled Nuclear Option mods into a shareable file/text and let a friend import it to automatically install, version-match, and enable the exact same loadout for multiplayer.

## Goals
- Export all currently **enabled** managed mods (NOMM plugins, Blueprinter addons, and tracked GitHub-only mods) with exact version and download metadata.
- Flag any currently enabled **unmanaged/local** mods (folders or loose `.dll`/`.nobp` files without `meta.json` or GitHub tracking) in the export so the recipient knows they must be shared manually.
- Support both downloading/uploading a `.json` file and copying/pasting the JSON text (for Discord).
- Preview the exact plan before making any disk changes:
  - **Install** (not installed yet — installs exact version from the pack's `downloadUrl`, with fallback to NOMNOM/GitHub latest + warning if the exact URL is unavailable)
  - **Change version** (already installed at a different version, older or newer — backs up existing mod first, then installs exact version)
  - **Enable** (already installed at the exact matching version, currently disabled — moves back to plugins/addons without re-downloading)
  - **Already exact** (already installed at the exact matching version and enabled — skipped)
  - **Disable** (other currently enabled managed mods not in the pack — controlled by an **"Exact match: disable other enabled mods not in this pack"** checkbox, checked by default)
  - **Manual/local** (unmanaged mods listed in the pack — informational warning only)
- Handle **Blueprinter** (`com.nikkorap.blueprinter`) safely:
  - Install/enable/version-match Blueprinter **before** any addons.
  - Never wipe or overwrite `BepInEx\plugins\com.nikkorap.blueprinter\addons\` when changing Blueprinter's version (reuses `Install-ModAsset` / `Clear-ModPayload` protections).
  - When disabling mods in Exact Match mode, disable addons **before** Blueprinter (respecting the Blueprinter addon guard).
- Block applying a mod pack while `NuclearOption.exe` is running.
- Stream live progress during apply and refresh the UI once after the batch finishes.

## Non-Goals & Anti-Goals
- Do **not** bundle binary mod payloads (`.dll`, `.nobp`, `.zip`) into the mod pack export.
- Do **not** delete extra mods when Exact Match is checked — only disable them (move to `BepInEx\disabledPlugins`).
- Do **not** export secrets (`githubToken`, `aiApiKey`), local paths, or disabled mods.

## Approaches Considered
1. **Lightweight JSON Mod Pack in existing web UI (Picked):** Small `.json` file (a few KB) + copy/paste, reusing existing `Install-ModAsset`, `Backup-ModFolder`, `Set-ModEnabledState`, `Install-NomnomMod`, and GitHub release helpers, exposed via a **Mod Pack** button and tabbed modal in `ui.html`.
2. **Bundled binary `.zip` of all mod folders (Rejected):** Hundreds of MB for aircraft/weapon packs (too large for Discord) and breaks NOMM/GitHub update tracking.
3. **CLI-only script (Rejected):** Harder for non-coder friends than a single modal in the existing web UI.

## Mod Pack JSON Schema (`schemaVersion: 1`)
```json
{
  "schemaVersion": 1,
  "exportedAt": "2026-12-25T18:00:00Z",
  "toolVersion": "1.0.0",
  "mods": [
    {
      "id": "com.nikkorap.blueprinter",
      "displayName": "Blueprinter",
      "source": "NOMM",
      "type": "plugin",
      "version": "2.2.2",
      "fileName": "Blueprinter_2.2.2.dll",
      "downloadUrl": "https://github.com/nikkorap/NOBlueprinter-Releases/releases/download/2.2.2/Blueprinter_2.2.2.dll",
      "repo": "nikkorap/NOBlueprinter-Releases",
      "category": "release",
      "includePrereleases": false,
      "assetPattern": "",
      "extendsId": ""
    }
  ],
  "unmanagedMods": [
    { "name": "MapOverhaulGuard", "kind": "folder" }
  ]
}
```

## Key Engineering Calls
- **Backend logic in `nomm_gh_updater.ps1`:**
  - `Export-ModPack -GameDir -Config [-NomnomIndex]` builds the schema v1 object from enabled NOMM plugins, enabled Blueprinter addons, enabled GitHub mods, and unmanaged mods.
  - `Get-ModPackPlan -Pack -GameDir -Config [-DisableOthers $true]` computes the categorized preview (`Install`, `VersionChange`, `Enable`, `AlreadyExact`, `Disable`, `ManualMods`, `Warnings`) deterministically without touching disk.
  - `Invoke-ModPackApply -Pack -GameDir -Config -DisableOthers -ProgressCallback [-SkipProcessCheck]` executes in strict safe order:
    1. Check `NuclearOption.exe` is not running (unless `-SkipProcessCheck`).
    2. Ensure Blueprinter is handled first (install / version-change / enable) if present in the pack.
    3. Install, version-change (with `Backup-ModFolder` first), or enable remaining pack mods (plugins, then addons).
       - For each mod needing download: try exact `downloadUrl` first (validating `http(s)://` URL); if that fails, fall back to NOMNOM catalog or GitHub latest release and record a version-mismatch warning.
       - Write `meta.json` for NOMM mods (UTF-8 no BOM) or upsert `config.githubMods` entry + save `config.json` for GitHub mods.
    4. If `DisableOthers` is true, disable extra enabled managed mods **addons first, then plugins (Blueprinter last)** via `Set-ModEnabledState`.
    5. Return structured summary (`installed`, `versionChanged`, `enabled`, `disabled`, `skipped`, `warnings`, `errors`).
- **HTTP API in `nomm_gh_gui.ps1`:**
  - `GET /api/modpack/export` — returns `{ ok, pack, fileName }` (UTF-8 JSON, `-Depth 10`).
  - `POST /api/modpack/preview` — accepts `{ pack, disableOthers }`, returns `{ ok, plan }`.
  - `POST /api/modpack/apply/stream` — NDJSON stream (`progress`, `result`, `error`) wrapping `Invoke-ModPackApply`.
- **UI in `ui.html`:**
  - Topbar button `Mod Pack` next to `Export Zip` opens `#modPackDialog` with `Export` and `Import` tabs.
  - Export tab: auto-loads current enabled summary, Download `.json`, Copy JSON.
  - Import tab: file picker (`.json`) + textarea paste, `Exact match: disable other enabled mods not in this pack` checkbox (default checked), live categorized preview, `Apply Mod Pack` button with streaming progress and single post-batch `refreshStatus()`.
