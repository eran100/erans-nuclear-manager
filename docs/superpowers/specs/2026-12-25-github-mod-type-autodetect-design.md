# GitHub Mod Auto-Detection (Plugin vs. Blueprinter Addon) — Design

**Date:** 2026-12-25
**Status:** Approved

## Intent & Why
When installing a mod from GitHub (e.g. `deworadityapanji-ai/FS85C-Bullshark`), the user shouldn't have to guess whether it is a standard BepInEx Plugin or a Blueprinter Addon. Today, the Mod Manager only detects Blueprinter Addons if the repo is already in NOMNOM or if a release asset literally ends in `.nobp`, so `.zip` and embedded-`.nobp` `.dll` addons default to BepInEx Plugin and install into the wrong folder.

## Goals, Non-Goals, Anti-Goals
- **Goals:**
  - Automatically detect whether a GitHub mod is a **BepInEx Plugin** or **Blueprinter Addon** in both the Web UI and CLI.
  - Give a fast, accurate suggestion during **Preview** (without downloading large archives), then definitively verify the actual downloaded `.zip`/`.dll`/`.nobp` during **Install** before placing files.
  - Extract hybrid/addon `.zip` archives (containing both `.nobp` and companion `.dll` files, or `BepInEx/plugins/com.nikkorap.blueprinter/addons/...` paths) cleanly into the mod's addon folder without nested duplicate `com.nikkorap.blueprinter\addons\` directories.
- **Non-Goals:**
  - Downloading release archives during Preview (archives like Bullshark can be 160+ MB).
  - Removing the user's ability to manually override the detected type in the UI or CLI.
- **Anti-Goals:**
  - Misclassifying `com.nikkorap.blueprinter` itself as an addon.
  - Silently overriding an explicit manual choice by the user.

## Constraints
- Windows PowerShell 5.1 (`Set-StrictMode -Version Latest`), UTF-8 without BOM.
- Keep `Export-PortableZip` allowlist intact (no new runtime files needed).
- All GitHub metadata API calls must use `Invoke-CachedJsonGet -IsGitHubApi` and fail gracefully (never block Preview if rate-limited or 404).
- DLL inspection must be read-only, non-locking, and low-memory (avoid loading 100+ MB embedded `.nobp` resources into RAM).

## Approaches Considered
1. **Metadata-only (GitHub description/README/release notes):** Fast, but can miss addons with minimal READMEs or misclassify plugins that merely mention Blueprinter compatibility.
2. **Download-during-Preview:** 100% accurate up front, but makes Preview painfully slow on 100–300 MB aircraft zips.
3. **Two-stage auto-detection (Chosen):** Fast metadata heuristic during Preview (NOMNOM → `.nobp` asset → repo description/README/release notes), followed by definitive payload inspection (`.nobp` entries, `blueprinter/addons` paths, or `.dll` embedded `.nobp` resources / `BepInDependency("com.nikkorap.blueprinter")`) after downloading during Install. Combines instant previews with 100% accurate placement.

## Design Summary
- **Stage 1 (`Get-GitHubRepoMetadata` + `Resolve-GitHubModTypePreview` in `nomm_gh_updater.ps1`):**
  - Priority: (1) NOMNOM catalog match (`high`), (2) `.nobp` release asset (`high`), (3) Blueprinter core guard (`plugin`, `high`), (4) strong Blueprinter addon signals in repo description/topics/release body/README (`medium`), (5) default `plugin` (`low`).
- **Stage 2 (`Test-ModAssetIsBlueprinterAddon` in `nomm_gh_updater.ps1`):**
  - Inspects downloaded `.nobp`, `.dll` (via `Mono.Cecil` if available on seekable stream, checking embedded `.nobp` resources and `BepInDependency("com.nikkorap.blueprinter")`), or `.zip` (checking `.nobp` entries, `blueprinter/addons` paths, and contained `.dll` entries).
  - Used automatically during Install unless the user explicitly overrode the type.
- **Clean addon zip extraction (`Install-ModAsset` in `nomm_gh_updater.ps1`):**
  - Strips redundant `BepInEx/plugins/com.nikkorap.blueprinter/addons/` (and optional single wrapper folder) as well as `BepInEx/plugins/` prefixes when installing non-Blueprinter mods so hybrid zips place both `.nobp` and `.dll` cleanly inside the target folder.
- **UI & CLI (`nomm_gh_gui.ps1`, `ui.html`, `nomm_gh_updater.ps1`):**
  - Preview shows the auto-detected type and plain-English reason badge, pre-selects the radio button, and tracks manual override (`autoDetectType: !manualOverride`).
  - Install verifies the downloaded file when `autoDetectType` is true and logs if it adjusted the destination.
