# Dynamic Mod Compatibility Scanner — Design Document

**Date:** 2026-12-25  
**Status:** Approved  
**Target Project:** `NOMM-GitHub-Updater` (Nuclear Option companion updater & portable Web UI)

---

## 1. Intent & Why

Nuclear Option updates frequently (including engine updates such as Unity 6), which regularly breaks older BepInEx plugins and Blueprinter aircraft/weapon addons. Today, users only discover a broken mod after installing it, launching the game, and hitting a crash, missing aircraft, or pink shaders.

The user wants an **on-demand Compatibility Scanner** built directly into `NOMM-GitHub-Updater` that:
1. Dynamically inspects any uninstalled mod, pending update, or already-installed mod against the **live Nuclear Option installation on disk** (not stale hardcoded compatibility tables).
2. Uses the user's **Command Code GOAT** subscription (via its OpenAI-compatible provider API) to synthesize technical findings plus GitHub community signals into a clear, plain-English verdict that both technical players and non-technical friends (e.g., a Project Manager) can immediately understand.
3. Still provides full, deterministic **local binary verification** even when no AI key is configured (so a friend who receives the exported portable zip gets real compatibility checks out of the box).

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Dynamic live-game verification:** Inspect mod `.dll` binaries against the user's actual `NuclearOption_Data\Managed\Assembly-CSharp.dll`, `UnityEngine*.dll`, and installed BepInEx/Blueprinter assemblies.
- **Deep coverage of common Nuclear Option breakages:**
  - Missing/renamed types, methods, or fields in `Assembly-CSharp.dll` (ABI check).
  - Broken `[HarmonyPatch]` targets and high-risk `[HarmonyTranspiler]` patches.
  - String-based reflection/Harmony lookups in IL (`AccessTools.Method`, `AccessTools.Field`, `Type.GetType`, etc.).
  - Unity engine version mismatches in AssetBundles (`.bundle`, `.nobp`, `.assets`, and `.dll` embedded `UnityFS` resources).
  - Missing dependencies, NOMNOM-declared incompatibilities, and cross-mod Harmony patch collisions.
  - Runtime errors/exceptions from the user's latest `BepInEx\LogOutput.log` for already-installed mods.
  - Community breakage signals from GitHub README, release notes, release date vs. `NuclearOption.exe` timestamp, and recent open GitHub issues/PRs.
- **Plain-English AI summary via Command Code GOAT:** Produce a clear verdict (`Likely Compatible`, `Caution`, `Likely Broken`), short summary, and bulleted risks/recommendations.
- **Graceful offline / no-key fallback:** Local deterministic checks always run and produce a complete verdict card without requiring an AI key.
- **100% portable, zero-install runtime:** Pure Windows PowerShell 5.1 + existing game-bundled `BepInEx\core\Mono.Cecil.dll` + self-contained `ui.html`.

### Non-Goals
- Automatic background scanning of all 370+ NOMNOM catalog mods (scans are strictly **on-demand** to save bandwidth, GitHub quota, and AI usage).
- Sandboxed execution or headless launching of `NuclearOption.exe` to run mods.
- Decompiling full C# source code of mods or sending mod binaries to external servers (only compact metadata/diagnostics and public GitHub text are sent to the AI).
- Supporting non-Windows platforms or PowerShell 7+-only syntax.

### Anti-Goals (Failure Modes to Avoid)
- **Never mutate `BepInEx\` during a scan:** Scanning an uninstalled mod or pending update must download and extract strictly to a temporary folder (`local\scan-tmp\<guid>`) and clean it up in `finally`.
- **Never lock game or mod DLLs:** `Mono.Cecil` must read assemblies in-memory (or from copied temp streams) so `NuclearOption.exe` and subsequent mod updates never hit file-lock errors.
- **Never leak the user's paid AI API key in portable exports:** `Export-PortableZip` must **never** include `aiApiKey` (even when the user opts in to export their GitHub token for friends).
- **Never let the AI hallucinate away a hard binary breakage:** The AI may elevate severity based on GitHub issues/README, but must never downgrade a deterministic missing-symbol or broken-Harmony-target failure to `Likely Compatible`.

---

## 3. Constraints

- **Runtime:** Windows PowerShell 5.1 (`powershell.exe`), .NET Framework 4.x, no Node.js, no .NET SDK, no external binaries.
- **Assembly Inspection Library:** Use `BepInEx\core\Mono.Cecil.dll` (already present in every modded Nuclear Option install). If `Mono.Cecil.dll` is missing (e.g., unmodded game), degrade gracefully with a clear notice and still run metadata/UnityFS/GitHub/AI checks.
- **PS 5.1 & Web UI Engineering Guardrails:**
  - Unary comma on all array-returning functions feeding `ConvertTo-Json -Depth 10`.
  - UTF-8 without BOM for all JSON writes.
  - Hydrate non-secret AI config (`aiProvider`, `aiBaseUrl`, `aiModel`, `hasAiKey`) into `__INITIAL_CONFIG__` on `GET /` (never gate Settings on slow async startup scans).
  - Enforce `[hidden] { display: none !important; }` and use semantic CSS variables for both Light and Dark themes.
  - Render all AI/GitHub text via safe DOM text nodes (`textContent`) or the existing allowlisted `DOMParser` renderer (zero `innerHTML`).
- **Running Game Guard:** Compatibility scanning is read-only and **allowed** while `NuclearOption.exe` is running (using `FileShare.ReadWrite` for `LogOutput.log` and in-memory streams for DLLs).

---

## 4. Approaches Considered & Selected

### Option A — Full Hybrid Scanner *(Selected)*
Combines all local deterministic checks (ABI + Harmony + IL/Reflection + UnityFS headers + Dependencies/Incompatibilities + Cross-Mod Harmony Overlap + `BepInEx\LogOutput.log` health) with Command Code GOAT AI synthesis (plus optional OpenAI-compatible provider config and full offline fallback).
- **Pros:** Highest real-world accuracy across Nuclear Option game patches; catches both compile-time ABI breaks and silent asset/shader/runtime errors; works for friends without an AI key.
- **Cons:** Largest surface area across updater, GUI server, and UI; scans take ~3–6 seconds per mod when downloading a release zip.

### Option B — Pre-Install Binary + AI Only *(Rejected)*
Runs `Mono.Cecil` ABI/Harmony + UnityFS + AI on a single target mod, omitting cross-mod Harmony overlap and `LogOutput.log` health scanning.
- **Trade-off:** Simpler, but misses two-mod conflicts and silent runtime failures on already-installed mods after a game update.

### Option C — Local Binary Scanner Only *(Rejected)*
Runs deterministic checks with no AI integration.
- **Trade-off:** Zero API config, but misses GitHub issue reports/README caveats and surfaces raw technical symbols instead of plain-English guidance for non-technical users.

**Decision:** User selected **Option A**.

---

## 5. Architecture & Component Design

### 5.1 Game Environment Profile (`Get-GameEnvironmentProfile`)
Built dynamically on demand (cached per server session with mtime invalidation on `NuclearOption.exe` and `LogOutput.log`):
- **Game Executable Timestamp:** `(Get-Item NuclearOption.exe).LastWriteTimeUtc`
- **Build Hash:** `build-hash.txt` (if present)
- **Game Version:** Extracted from `NuclearOption_Data\globalgamemanagers` (best-effort binary ASCII scan for Unity PlayerSettings `bundleVersion` / `0.\d+\.\d+` pattern) with fallback to `build-hash.txt` and `LogOutput.log`.
- **Unity Version:** Parsed from `BepInEx\LogOutput.log` (`Running under Unity v(\d+\.\d+\.\d+...)`) with fallback to `UnityPlayer.dll` `FileVersionInfo` or `globalgamemanagers`. Extracts major Unity version (e.g., `6000`).
- **BepInEx Version:** Parsed from `BepInEx\core\BepInEx.dll` `FileVersionInfo` or `LogOutput.log`.
- **Installed Mods Snapshot:** Map of enabled/disabled mod IDs, versions, and installed `Blueprinter` version.

### 5.2 Static Binary, IL, Harmony & AssetBundle Scanner (`Invoke-ModBinaryScan`)
1. **Target Acquisition (`targetMode`):**
   - **`installed`** (current on-disk files): Inspects the mod's folder on disk (reading DLLs into `MemoryStream` so files are never locked). Used when scanning an already-installed mod that is up to date, or when the user explicitly chooses "Scan Installed".
   - **`update`** (pending update for an installed mod): Downloads the pending release asset (GitHub or NOMNOM) into `local\scan-tmp\<guid>`, extracts `.zip` if zipped, inspects files, and deletes `local\scan-tmp\<guid>` in `finally`. Does **not** scan the old on-disk DLLs.
   - **`catalog` / `github`** (uninstalled mod from Browse Mods or Add GitHub Mod modal): Downloads the selected NOMNOM artifact URL or user-chosen GitHub release asset URL from Preview into `local\scan-tmp\<guid>`, extracts, inspects, and cleans up in `finally`.
2. **Live Game Assembly Index (`Mono.Cecil`):**
   - Loads `BepInEx\core\Mono.Cecil.dll` once via `[System.Reflection.Assembly]::LoadFrom(...)`.
   - Builds a lightweight lookup table (cached per server process, invalidated if `Assembly-CSharp.dll` mtime changes) of all types, methods (name + parameter count/type names), and fields in `NuclearOption_Data\Managed\Assembly-CSharp.dll` and core `UnityEngine*.dll` assemblies, plus enabled plugin DLLs (such as `Blueprinter`) for dependency resolution.
3. **Checks Performed per Mod DLL:**
   - **ABI Reference Check:** Iterates `MainModule.GetTypeReferences()` and `MainModule.GetMemberReferences()` scoped to `Assembly-CSharp`, `UnityEngine*`, and known plugin assemblies (`Blueprinter` / `NOBlueprinter`). Verifies each referenced type, method signature, and field exists in the live game/plugin index.
   - **Harmony Patch Target Check:** Scans `[HarmonyPatch(...)]` custom attributes on classes and methods; resolves target type + method name (and parameter types if specified) against the live index. Flags any `[HarmonyTranspiler]` attribute or `Transpiler` method in a Harmony patch class as an IL-sensitive risk.
   - **Deep IL & Reflection Scan:** Walks IL instructions of mod methods looking for calls to `HarmonyLib.AccessTools::Method`, `AccessTools::Field`, `AccessTools::Property`, `AccessTools::TypeByName`, `System.Type::GetType`, `Type::GetMethod`, and `Type::GetField`. When preceded by constant `ldstr` (and `ldtoken` where present), checks the referenced member/type against the live index and flags missing targets (and counts unresolved dynamic reflection calls as informational).
   - **BepInEx Dependency Attributes:** Extracts `[BepInDependency("guid", ...)]` attributes and verifies required plugins are installed and enabled.
4. **UnityFS AssetBundle Version Check:**
   - Scans standalone `.bundle`, `.nobp`, `.assets` files in the mod package **and** `EmbeddedResource` streams inside mod `.dll` files (since Nuclear Option Blueprinter addons commonly embed UnityFS bundles inside their `.dll`).
   - Checks for the `UnityFS\0` magic header; parses the null-terminated player version and generator version strings (e.g., `2022.3.42f1` vs `6000.3.28f1`).
   - Flags a **Unity major version mismatch** (e.g., bundle built for Unity `2022` running on Unity `6000`) as a `caution` / high-risk shader & asset warning.
5. **Dependency, Incompatibility & Cross-Mod Harmony Overlap:**
   - Checks NOMNOM metadata (`dependencies`, `extends`, `incompatibilities`, `gameVersion`) against installed/enabled mods and the detected game version.
   - Compares the target mod's Harmony patch targets (`Type::Method`) against a cached index of Harmony patch targets across currently enabled installed mods, flagging any exact method overlaps as potential cross-mod conflicts.

### 5.3 Live `BepInEx\LogOutput.log` Health Scanner (`Get-InstalledModLogHealth`)
- Reads `BepInEx\LogOutput.log` with `FileShare.ReadWrite` (safe while game is running).
- Extracts error/exception blocks (`TypeLoadException`, `MissingMethodException`, `MissingFieldException`, `HarmonyException`, `Could not load`, `[Error : <Source>]`).
- Correlates error sources/assembly names back to installed mod IDs/plugin names.
- Returns per-mod health entries (`hasRuntimeErrors`, `errorCount`, `snippets[]`) for both the Installed Mods table badge and as input to any compatibility scan of an installed mod.

### 5.4 GitHub Community Signals (`Get-ModGitHubSignals`)
- Uses the existing ETag-cached GitHub HTTP helper (respecting the user's GitHub token if set).
- Fetches:
  - Latest release metadata (`published_at`, `tag_name`, truncated `body`).
  - Up to 10 most recent open issues/PRs (`title`, `number`, `created_at`, `labels`, short body excerpt) — prioritizing any mentioning game versions or "broken"/"crash"/"0.35".
  - Truncated README excerpt (reusing existing raw README fetcher, 0 API quota).
- Compares release `published_at` against `NuclearOption.exe` `LastWriteTimeUtc` to flag potentially stale releases.

### 5.5 Deterministic Verdict Rules & Severity Floors
Computed locally before any AI call, split into three tiers so the AI can clarify soft heuristics without ever hiding real binary issues *(Design call — settled after review)*:
- **Hard Failure — Floor: `likely_broken`** (AI cannot downgrade):
  - One or more missing types, methods, or fields in `Assembly-CSharp.dll` or `UnityEngine*.dll`.
  - One or more broken `[HarmonyPatch]` targets.
  - A missing hard dependency (`[BepInDependency]` or NOMNOM `dependencies`/`extends` not installed or disabled).
  - An enabled mod listed in NOMNOM `incompatibilities`.
  - A critical load/ABI exception for this mod in `BepInEx\LogOutput.log` — **only when `targetMode == "installed"`**. *(When `targetMode == "update"`, `LogOutput.log` errors from the older installed version are passed to the AI as historical context only, so a bugfix release is never falsely hard-locked to `likely_broken`.)*
- **Structural Warning — Floor: `caution`** (AI may escalate to `likely_broken` or explain, but cannot downgrade to `likely_compatible`):
  - UnityFS AssetBundle major version mismatch (e.g., Unity 2022 bundle on Unity 6).
  - One or more `[HarmonyTranspiler]` patches present.
  - Cross-mod Harmony patch target overlap with another enabled mod.
  - Missing string-based reflection target (`AccessTools.*` / `GetMethod`).
- **Soft Heuristic — Overridable by AI** (deterministic local verdict is `caution`, but AI may downgrade to `likely_compatible` if README/issues/context confirm it still works):
  - NOMNOM `gameVersion` is older than detected game version.
  - Latest release predates `NuclearOption.exe` by > 1 day.
- **`likely_compatible`** if none of the above issues are detected.

### 5.6 AI Synthesis Layer (`Invoke-CompatAiAnalysis`)
- **Provider Configuration:**
  - Non-secret settings in `config.json`:
    - `aiProvider`: `"commandcode"` (default) | `"google_ai_studio"` | `"custom"` | `"disabled"`
    - `aiBaseUrl`: defaults to `"https://api.commandcode.ai/provider/v1"` for Command Code GOAT (or `"https://generativelanguage.googleapis.com/v1beta/openai"` for Google AI Studio).
    - `aiModel`: string (default selectable via `GET /models` or user-entered; e.g., empty/auto-pick first available model or user-saved model ID).
  - Secret stored strictly in `local\secrets.json`:
    - `aiApiKey`: Bearer token for the configured provider.
    - **Export safety:** `Export-PortableZip` strips `aiApiKey` even if `-IncludeGitHubToken` is checked (writing a filtered `secrets.json` containing only `githubToken` when opted in).
- **Request/Response:**
  - Sends compact structured JSON (~4–8 KB max) to `POST <aiBaseUrl>/chat/completions` with `Authorization: Bearer <aiApiKey>` and `response_format: { type: "json_object" }` (with graceful JSON-block extraction fallback if a model wraps JSON in markdown fences).
  - Expected JSON response:
    ```json
    {
      "verdict": "likely_compatible | caution | likely_broken",
      "confidence": "high | medium | low",
      "summary": "2-3 sentence plain-English explanation.",
      "risks": ["..."],
      "recommendations": ["..."]
    }
    ```
- **Severity Floor Guardrail:**
  - Rank order: `likely_compatible` (0) < `caution` (1) < `likely_broken` (2).
  - `minAllowedVerdict` is `likely_broken` if any Hard Failure exists, `caution` if any Structural Warning exists, and `likely_compatible` if only Soft Heuristics or zero issues exist.
  - Final verdict = `max(minAllowedVerdict, aiVerdict)`.
- **Fallback:** If `aiProvider == "disabled"`, `aiApiKey` is empty, or the HTTP request fails/times out (30s timeout), the scan returns the deterministic verdict with a generated plain-English summary and `aiStatus: "skipped" | "error"` + `aiNote`.

### 5.7 GUI Server API Endpoints (`nomm_gh_gui.ps1`)
- `POST /api/compat/scan/stream` (NDJSON progress stream):
  - Accepts `{ modId, targetMode: "installed" | "update" | "catalog" | "github", repo, downloadUrl, targetVersion, displayName, gameVersion, dependencies, incompatibilities }`.
  - Emits progress events (`stage`, `message`, `percent`) through each phase, ending with `{ type: "result", report: { ... } }`.
- `GET /api/compat/log-health`:
  - Returns cached `Get-InstalledModLogHealth` results keyed by mod ID.
- `GET /api/ai/models`:
  - Proxies `GET <aiBaseUrl>/models` with the stored `aiApiKey` so the Settings modal can populate a model dropdown/datalist without exposing the key to the browser.
- `POST /api/settings` & `GET /` (`__INITIAL_CONFIG__`):
  - Extended to save/hydrate `aiProvider`, `aiBaseUrl`, `aiModel`, `hasAiKey` (plus `clearAiKey` action).

### 5.8 Web UI Integration (`ui.html`)
- **Mod Details Modal (Browse & Installed):**
  - Adds a **"Check Compatibility"** button in the modal footer alongside Install/Uninstall.
  - *(Design call — settled after review)* When an installed mod has a pending update available, the primary button reads **"Check Update Compatibility"** (scans `targetMode: "update"`) with a compact secondary action **"Scan Installed"** (`targetMode: "installed"`). When an installed mod is up to date, a single **"Check Compatibility"** button scans the installed files.
  - Clicking it shows a live inline progress bar inside the modal, then renders a **Compatibility Report Card** above the README:
    - Verdict badge (`Likely Compatible` green / `Caution` amber / `Likely Broken` red) + Confidence & "Local + AI" or "Local Only" pill.
    - Plain-English summary + bulleted Risks and Recommendations.
    - Collapsible **"Technical Findings"** section showing exact counts & items for ABI/Harmony, IL/Reflection, UnityFS Bundles, Dependencies/Conflicts, `LogOutput.log`, and GitHub Issues.
- **Add GitHub Mod Modal (`addDialog`):** *(Design call — settled after review)*
  - After Preview succeeds and an asset is selected, enables a **"Check Compatibility"** button next to "Install Mod" that runs `targetMode: "github"` on the selected release asset URL and renders the same compact Compatibility Report Card inline inside the modal before installing.
- **Installed Mods Table:**
  - If `LogOutput.log` recorded runtime errors for a mod, shows a subtle amber/red warning indicator on that row (tooltip with error count; clicking opens Mod Details with the log excerpt).
- **Settings Modal:**
  - Adds an **"AI Compatibility Scanner"** section:
    - Provider preset dropdown (`Command Code GOAT`, `Google AI Studio (Free)`, `Custom OpenAI-Compatible`, `Disabled (Local Scan Only)`).
    - Base URL input (auto-filled by preset, editable for Custom).
    - Model input + **"Load Models"** button (populates a `<datalist>` from `GET /api/ai/models`).
    - API Key password input + status line (`Configured` / `Not configured — local binary scan still works`) + **Clear AI Key** button.
    - Explicit note that the AI key is stored only in `local\secrets.json` and is never included in exported zips.

---

## 6. What's Left to the Builder

- Exact PowerShell function signatures, helper decomposition, and in-memory cache invalidation details.
- Exact AI system prompt wording and truncation character budgets (within ~4–8 KB payload budget).
- Exact CSS classes and Light/Dark theme token mapping in `ui.html` (reusing existing semantic CSS variables).
- Unit tests in `tests\test_updater.ps1` (including synthetic/mocked `Mono.Cecil` checks, synthetic `UnityFS` header parsing, `LogOutput.log` parser tests, deterministic verdict floor tests, and `Export-PortableZip` AI-key exclusion tests) and GUI endpoint tests in `tests\test_gui.ps1`.
