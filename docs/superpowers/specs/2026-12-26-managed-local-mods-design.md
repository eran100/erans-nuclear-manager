# Managed Local Mods — Short Design

**Date:** 2026-12-26  
**Status:** Approved

## Intent & Why
Previously, local mods without a NOMM `meta.json` (and not tracked in `githubMods`) were relegated to a read-only "Unmanaged local mods" box at the bottom of the Installed view, with no way to enable or disable them—and disabled local mods in `BepInEx\disabledPlugins\` were completely invisible. Users should be able to manage local mods (toggle enable/disable, uninstall, and inspect/scan them) in the same main list as NOMM and GitHub mods.

## Goals
- Discover local mod folders and loose `.dll`/`.nobp` files across `BepInEx\plugins\`, `BepInEx\plugins\com.nikkorap.blueprinter\addons\`, and `BepInEx\disabledPlugins\` (when `includeDisabledPlugins` is enabled).
- Treat local mods as a native `Source = 'Local'` in the main mod list with normal Enable/Disable toggles, Uninstall (with backup), DLL metadata version detection, and compatibility scanner visibility.
- Auto-detect whether a disabled local mod is a Blueprinter addon (`.nobp` file or folder containing `.nobp`) vs. a standard plugin so re-enabling returns it to the right directory.
- Remove the separate "Unmanaged local mods" box from the Installed UI.
- Preserve existing Mod Pack behavior: enabled local mods remain listed in `unmanagedMods` as manual/non-downloadable items on export, and `Exact Match` plans do not try to auto-download them.

## Non-Goals / Anti-Goals
- Do **not** generate synthetic `meta.json` files or wrap loose `.dll`/`.nobp` files into folders.
- Do **not** run GitHub release checks, Pin/Pre controls, or bulk update selection on `Local` mods.
- Do **not** allow moving/removing mod files while `NuclearOption.exe` is running.

## Approaches Considered
1. **Native `Local` source in the main mod list (Chosen):** Keep files untouched on disk; represent local folders and loose `.dll`/`.nobp` files as `LocalMods` (`Source = 'Local'`) alongside `NommMods` and `GitHubMods`, with `Set-ModEnabledState` and `Remove-InstalledMod` supporting both folders and loose files.
2. **Generate fake `meta.json` files / wrap loose files (Rejected):** Mutates user-managed folders on disk, can confuse NOMM's own metadata expectations, and still requires special-casing since there is no download URL.

## Key Implementation Notes
- `Get-InstalledMods` returns `LocalMods` (and keeps `UnmanagedMods` populated with enabled local mods for backward compatibility with `Export-ModPack` and CLI/tests where expected, or derives `Export-ModPack`'s `unmanagedMods` from enabled `LocalMods`).
- Each local mod object includes `Kind` (`'folder'` or `'file'`), `Source = 'Local'`, `Type` (`'addon'` if `.nobp` file or folder containing `.nobp` or located in `addons\`, else `'plugin'`), `FolderPath` (full path to folder or file), `FolderName` (folder or file name), `Id` (folder name or file name), and `Version` read from DLL metadata (falling back to `'-'` or `''`).
- `Set-ModEnabledState` and `Remove-InstalledMod` handle both directory (`Kind = 'folder'`) and single-file (`Kind = 'file'`) targets, backing up loose files into `local\backups\<safeId>\<timestamp>\` before removal.
- `Invoke-ModScan` includes `LocalMods` in `Items` with `Status = 'LOCAL'` (no network calls).
- `ui.html` removes `#unmanagedBox`, adds a `Local` filter tab and `LOCAL` status/location styling, hides update-only actions (`Pin`, `Pre`, update checkbox) for `Local` mods, and keeps Enable/Disable, Details modal, Compatibility Check, and Uninstall working cleanly.
