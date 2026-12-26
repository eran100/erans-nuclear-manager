# Eran's Nuclear Manager

A lightweight, zero-dependency Windows PowerShell mod manager and GitHub auto-updater for **Nuclear Option** (NOMM-compatible).

## What it does

1. **Tracks GitHub-only mods** that are not on NOMM/NOMNOM yet, keeps them updated, and automatically migrates them into NOMM's folder + `meta.json` once they appear on NOMNOM (without downgrading if your GitHub version is already newer).
2. **Manages NOMM-installed mods** (enabled plugins, Blueprinter addons, disabled plugins, and local mods), checks GitHub Releases for newer versions, previews changes, backs up the old version, installs updates, and keeps `meta.json` in sync.
3. **Compatibility scanner & mod packs:** Read-only Harmony/IL/Unity bundle compatibility scanner that checks both `BepInEx\LogOutput.log` and `Player.log` (remembering real game runs in `local\runtime_health.json` so what actually happened in the game takes priority over static guesses), mod pack export/import, and portable zip export.

## How to install & run

1. Drop the `Eran's Nuclear Manager` folder directly inside your **Nuclear Option** game folder (right next to `NuclearOption.exe` and `BepInEx`).
2. Double-click `Eran's Nuclear Manager.bat` to launch the desktop GUI window (uses built-in Microsoft Edge or Chrome in standalone app mode — no extra installs required).

## GUI features

- KPI summary cards, combinable dropdown filters (`State` including `Old backups (not installed)`, `Type`, `Source`), `Needs attention` toggle, search, and clickable column sorting (with version-aware sorting)
- Selective or bulk update/migration checkboxes
- **+ Add GitHub Mod** modal (paste URL, preview latest release, recommended asset highlight)
- Per-mod **Pin / Pre-release / Rollback / Remove** actions
- **Settings** & optional GitHub token modal (stored locally in `local\secrets.json`, never committed or exported by default)
- **Export Zip** button (creates a clean portable zip excluding `local\` cache, backups, and tokens)

## Optional GitHub Token

This tool uses HTTP ETag caching (`304 Not Modified` responses cost 0 quota). If you hit GitHub's anonymous 60 req/hr rate limit, you can add a free fine-grained read-only GitHub token (no scopes needed for public repos) via **Settings**, or set the `GITHUB_TOKEN` environment variable. Tokens are stored only in `local\secrets.json`.

## Console / CLI mode (optional)

```bat
"Eran's Nuclear Manager.bat" -Cli
"Eran's Nuclear Manager.bat" -Action status -NoPause
"Eran's Nuclear Manager.bat" -Action update -DryRun -NoPause
"Eran's Nuclear Manager.bat" -Action update -Yes -NoPause
"Eran's Nuclear Manager.bat" -Action add -Url "https://github.com/owner/repo"
"Eran's Nuclear Manager.bat" -Action export -NoPause
```
