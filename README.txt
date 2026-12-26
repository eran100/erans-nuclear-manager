Eran's Nuclear Manager (Portable Edition)
=========================================

A lightweight, zero-dependency Windows PowerShell mod manager and GitHub auto-updater for Nuclear Option (NOMM-compatible).

What it does:
  1. Tracks mods installed from GitHub that are NOT on NOMM/NOMNOM yet, keeps them updated,
     and automatically migrates them into NOMM's folder + meta.json once they appear on NOMNOM
     (without downgrading if your GitHub version is already newer).
  2. Automatically discovers all NOMM-installed mods (enabled plugins, Blueprinter addons,
     and disabled plugins) via their meta.json files, checks GitHub Releases for newer
     versions, previews changes, backs up the old version, installs the update, and updates
     meta.json so NOMM stays in sync.

How to install / share:
  1. Drop the "Eran's Nuclear Manager" folder directly inside your Nuclear Option game folder
     (right next to "NuclearOption.exe" and "BepInEx").
  2. Double-click "Eran's Nuclear Manager.bat" to open the desktop GUI window.
     (Uses built-in Microsoft Edge or Chrome in standalone app mode — zero installs needed.)

GUI features:
  - KPI summary cards, combinable dropdown filters (State including Old backups (not installed),
    Type, Source), Needs attention toggle, search, and clickable column sorting (with version-aware sorting)
  - Read-only compatibility scanner that checks BepInEx\LogOutput.log and Player.log
    (remembering real game runs in local\runtime_health.json so real game results count more than guesses)
  - Checkboxes to update/migrate specific mods or everything at once
  - + Add GitHub Mod modal (paste URL, preview latest release, recommended asset highlight)
  - Per-mod Pin / Pre-release / Rollback / Remove actions
  - Settings & optional GitHub token modal (stored only in local\secrets.json)
  - Export Zip button (creates a clean zip for a friend, excluding local\ cache/backups/tokens)

Optional GitHub Token (only needed if you hit the 60 req/hr limit):
  This tool uses HTTP ETag caching (304 Not Modified responses cost 0 quota).
  If you have many mods and ever hit GitHub's anonymous rate limit, you can add a free
  fine-grained read-only GitHub token (no scopes needed for public repos) via Settings,
  or set the GITHUB_TOKEN environment variable.
  Tokens are stored ONLY in local\secrets.json and are never included in exported zips.

Console / CLI mode (optional):
  "Eran's Nuclear Manager.bat" -Cli
  "Eran's Nuclear Manager.bat" -Action status -NoPause
  "Eran's Nuclear Manager.bat" -Action update -DryRun -NoPause
  "Eran's Nuclear Manager.bat" -Action update -Yes -NoPause
  "Eran's Nuclear Manager.bat" -Action add -Url "https://github.com/owner/repo"
  "Eran's Nuclear Manager.bat" -Action export -NoPause
