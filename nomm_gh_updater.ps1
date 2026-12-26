<#
.SYNOPSIS
    Eran's Nuclear Manager — Portable mod manager & GitHub auto-updater for Nuclear Option.
    Works on Windows PowerShell 5.1 with zero external dependencies.
#>
[CmdletBinding()]
param(
    [ValidateSet('menu', 'update', 'status', 'add', 'remove', 'pin', 'unpin', 'rollback', 'export')]
    [string]$Action = 'menu',
    [string]$GameDir = '',
    [string]$Url = '',
    [ValidateSet('', 'plugin', 'addon')]
    [string]$Type = '',
    [string]$AssetPattern = '',
    [switch]$Prerelease,
    [string]$ModId = '',
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$NoPause,
    [switch]$IncludeGithubMods,
    [switch]$IncludeToken,
    [switch]$LibraryOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2 for GitHub API & GitHub Pages on Windows PowerShell 5.1
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch { }

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# ============================================================================
# Paths & Constants
# ============================================================================
$script:ToolVersion = '1.1.4'
$script:ToolDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:ConfigPath = Join-Path $script:ToolDir 'config.json'
$script:LocalDir = Join-Path $script:ToolDir 'local'
$script:BackupsDir = Join-Path $script:LocalDir 'backups'
$script:LogsDir = Join-Path $script:LocalDir 'logs'
$script:StatePath = Join-Path $script:LocalDir 'state.json'
$script:SecretsPath = Join-Path $script:LocalDir 'secrets.json'
$script:DefaultNomnomUrl = 'https://kopterbuzz.github.io/NOMNOM/manifest/manifest.json'
$script:BlueprinterId = 'com.nikkorap.blueprinter'

$script:LastRateLimit = @{
    Remaining = $null
    Limit     = $null
    ResetUtc  = $null
}

$script:RecoveryNotices = New-Object System.Collections.Generic.List[string]

$script:ResolvedGameDir = if ($GameDir) { $GameDir } else { Split-Path -Parent $script:ToolDir }

# ============================================================================
# Low-level Utilities
# ============================================================================
function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $targetDir = if ($parent) { $parent } else { (Get-Location).Path }
    $leaf = [System.IO.Path]::GetFileName($Path)
    $tmpPath = Join-Path $targetDir (".{0}.{1}.tmp" -f $leaf, [guid]::NewGuid().ToString('N'))
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($tmpPath, $Path, [NullString]::Value)
        } else {
            [System.IO.File]::Move($tmpPath, $Path)
        }
    } catch {
        if (Test-Path -LiteralPath $tmpPath -PathType Leaf) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Add-RecoveryNotice {
    param([Parameter(Mandatory = $true)][string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    Write-AppLog -Level 'WARN' -Message $Message
    if (-not $script:RecoveryNotices.Contains($Message)) {
        $script:RecoveryNotices.Add($Message)
    }
}

function Pop-RecoveryNotices {
    if ($script:RecoveryNotices.Count -eq 0) {
        return @()
    }
    $items = [object[]]$script:RecoveryNotices.ToArray()
    $script:RecoveryNotices.Clear()
    return $items
}

function Move-DamagedFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$DamagedDir = ''
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $targetDir = if (-not [string]::IsNullOrWhiteSpace($DamagedDir)) { $DamagedDir } else { Join-Path $script:LocalDir 'damaged' }
    if (-not (Test-Path -LiteralPath $targetDir -PathType Container)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    }
    $leaf = [System.IO.Path]::GetFileName($Path)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $dest = Join-Path $targetDir ("{0}.{1}.damaged" -f $leaf, $stamp)
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $targetDir ("{0}.{1}-{2}.damaged" -f $leaf, $stamp, ([guid]::NewGuid().ToString('N').Substring(0, 6)))
    }
    [System.IO.File]::Move($Path, $dest)
    return $dest
}

function Read-JsonObjectSafe {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Status = 'Missing'; Value = $null }
    }
    # Let IOException / UnauthorizedAccessException propagate: locked or unreadable files are NOT damage.
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{ Status = 'Damaged'; Value = $null }
    }
    try {
        $parsed = $raw | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ Status = 'Damaged'; Value = $null }
    }
    if ($null -eq $parsed -or ($parsed -is [System.Array]) -or (-not ($parsed -is [System.Management.Automation.PSCustomObject] -or $parsed -is [System.Collections.IDictionary]))) {
        return [pscustomobject]@{ Status = 'Damaged'; Value = $null }
    }
    return [pscustomobject]@{ Status = 'Ok'; Value = $parsed }
}

function Read-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try {
        return ($raw | ConvertFrom-Json)
    } catch {
        # PowerShell 5.1 ConvertFrom-Json rejects duplicate-case keys such as "downloadUrl" + "downloadURL":null in NOMM meta.json
        if ($raw -match '"downloadURL"\s*:') {
            $cleaned = [System.Text.RegularExpressions.Regex]::Replace($raw, ',\s*"downloadURL"\s*:\s*null', '')
            $cleaned = [System.Text.RegularExpressions.Regex]::Replace($cleaned, '"downloadURL"\s*:\s*null\s*,', '')
            if ($cleaned -ne $raw) {
                return ($cleaned | ConvertFrom-Json)
            }
            $cleaned2 = [System.Text.RegularExpressions.Regex]::Replace($raw, '"downloadURL"\s*:', '"_downloadURL_dup":')
            return ($cleaned2 | ConvertFrom-Json)
        }
        throw
    }
}

function Save-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Object,
        [int]$Depth = 10
    )
    $json = $Object | ConvertTo-Json -Depth $Depth
    Write-Utf8NoBom -Path $Path -Content $json
}

function Get-Sha256HashString {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $hash = Get-FileHash -LiteralPath $FilePath -Algorithm SHA256
    return ('sha256:' + $hash.Hash.ToLowerInvariant())
}

function Get-SafeFileName {
    param([Parameter(Mandatory = $true)][string]$Name)
    $invalid = [System.IO.Path]::GetInvalidFileNameChars()
    $out = $Name
    foreach ($ch in $invalid) {
        $out = $out.Replace([string]$ch, '_')
    }
    return $out
}

function Get-ObjectProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $Default
}

function Ensure-LocalDirs {
    foreach ($d in @($script:LocalDir, $script:BackupsDir, $script:LogsDir)) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }
}

function Write-AppLog {
    param([string]$Message, [string]$Level = 'INFO')
    try {
        Ensure-LocalDirs
        $logFile = Join-Path $script:LogsDir ("updater-{0}.log" -f (Get-Date -Format 'yyyy-MM-dd'))
        $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    } catch { }
}

function Test-IsGameRunning {
    return ($null -ne (Get-Process -Name 'NuclearOption' -ErrorAction SilentlyContinue))
}

function Assert-GameNotRunning {
    param(
        [string]$Action = 'modifying mods',
        [switch]$SkipProcessCheck
    )
    if ($SkipProcessCheck) { return }
    if (Test-IsGameRunning) {
        throw "Close Nuclear Option before $Action."
    }
}

function Test-GameDirectory {
    param([string]$Dir = $script:ResolvedGameDir)
    $bep = Join-Path $Dir 'BepInEx'
    return (Test-Path -LiteralPath $bep -PathType Container)
}

function Assert-GameDirectory {
    if (-not (Test-GameDirectory -Dir $script:ResolvedGameDir)) {
        Write-Host ''
        Write-Host 'ERROR: Could not find the "BepInEx" folder in the parent directory!' -ForegroundColor Red
        Write-Host ("Expected BepInEx at: {0}" -f (Join-Path $script:ResolvedGameDir 'BepInEx')) -ForegroundColor Yellow
        Write-Host ''
        Write-Host 'Please place the "Eran''s Nuclear Manager" folder directly inside your' -ForegroundColor White
        Write-Host 'Nuclear Option game directory (right next to NuclearOption.exe and BepInEx).' -ForegroundColor White
        Write-Host ''
        return $false
    }
    return $true
}

# ============================================================================
# Config, State & Secrets
# ============================================================================
function Get-AiProviderDefaults {
    param([string]$Provider = 'commandcode')
    $p = if ([string]::IsNullOrWhiteSpace($Provider)) { 'commandcode' } else { $Provider.Trim().ToLowerInvariant() }
    switch ($p) {
        'commandcode' {
            return @{
                provider     = 'commandcode'
                baseUrl      = 'https://api.commandcode.ai/provider/v1'
                defaultModel = 'deepseek/deepseek-v4.1-flash'
            }
        }
        'google_ai_studio' {
            return @{
                provider     = 'google_ai_studio'
                baseUrl      = 'https://generativelanguage.googleapis.com/v1beta/openai'
                defaultModel = 'gemini-3.5-flash-lite'
            }
        }
        'disabled' {
            return @{
                provider     = 'disabled'
                baseUrl      = ''
                defaultModel = ''
            }
        }
        default {
            return @{
                provider     = 'custom'
                baseUrl      = ''
                defaultModel = ''
            }
        }
    }
}

function Get-DefaultConfig {
    return [pscustomobject]@{
        nomnomManifestUrl      = $script:DefaultNomnomUrl
        includeDisabledPlugins = $true
        autoHandoffToNomm      = $true
        maxBackupsPerMod       = 3
        aiProvider             = 'commandcode'
        aiBaseUrl              = 'https://api.commandcode.ai/provider/v1'
        aiModel                = ''
        pinnedMods             = @()
        modOverrides           = [pscustomobject]@{}
        githubMods             = @()
    }
}

function ConvertTo-NormalizedConfig {
    param([Parameter(Mandatory = $true)]$Cfg)
    $defaults = @{
        nomnomManifestUrl      = $script:DefaultNomnomUrl
        includeDisabledPlugins = $true
        autoHandoffToNomm      = $true
        maxBackupsPerMod       = 3
        aiProvider             = 'commandcode'
        aiBaseUrl              = 'https://api.commandcode.ai/provider/v1'
        aiModel                = ''
    }
    foreach ($k in $defaults.Keys) {
        if ($null -eq $Cfg.PSObject.Properties[$k]) {
            $Cfg | Add-Member -MemberType NoteProperty -Name $k -Value $defaults[$k]
        }
    }
    if ($null -eq $Cfg.PSObject.Properties['pinnedMods'] -or $null -eq $Cfg.pinnedMods) {
        $Cfg | Add-Member -MemberType NoteProperty -Name 'pinnedMods' -Value @() -Force
    }
    if ($null -eq $Cfg.PSObject.Properties['modOverrides'] -or $null -eq $Cfg.modOverrides) {
        $Cfg | Add-Member -MemberType NoteProperty -Name 'modOverrides' -Value ([pscustomobject]@{}) -Force
    }
    if ($null -eq $Cfg.PSObject.Properties['githubMods'] -or $null -eq $Cfg.githubMods) {
        $Cfg | Add-Member -MemberType NoteProperty -Name 'githubMods' -Value @() -Force
    }
    return $Cfg
}

function Load-Config {
    $res = Read-JsonObjectSafe -Path $script:ConfigPath
    $lastGoodPath = Join-Path $script:LocalDir 'config.last-good.json'
    if ($res.Status -eq 'Missing') {
        $cfg = Get-DefaultConfig
        Save-Config -Config $cfg
        return $cfg
    }
    if ($res.Status -eq 'Damaged') {
        Ensure-LocalDirs
        Move-DamagedFile -Path $script:ConfigPath | Out-Null
        $goodRes = $null
        try { $goodRes = Read-JsonObjectSafe -Path $lastGoodPath } catch { $goodRes = $null }
        if ($null -ne $goodRes -and $goodRes.Status -eq 'Ok') {
            $cfg = ConvertTo-NormalizedConfig -Cfg $goodRes.Value
            Save-Config -Config $cfg -SkipLastGoodBackup
            Add-RecoveryNotice -Message 'Your settings file was damaged. The last good copy was restored.'
            return $cfg
        }
        $cfg = Get-DefaultConfig
        Save-Config -Config $cfg -SkipLastGoodBackup
        Add-RecoveryNotice -Message 'Your settings file was damaged and there was no good copy, so defaults are in use. Mods you added from GitHub need to be added again.'
        return $cfg
    }
    $cfg = ConvertTo-NormalizedConfig -Cfg $res.Value
    try {
        Ensure-LocalDirs
        $rawGood = [System.IO.File]::ReadAllText($script:ConfigPath, [System.Text.Encoding]::UTF8)
        Write-Utf8NoBom -Path $lastGoodPath -Content $rawGood
    } catch { }
    return $cfg
}

function Save-Config {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [switch]$SkipLastGoodBackup
    )
    # Force array types to avoid PS 5.1 collapsing empty/single arrays improperly
    $pinned = @($Config.pinnedMods | Where-Object { $_ })
    $ghMods = @($Config.githubMods | Where-Object { $_ })
    $aiProvider = [string](Get-ObjectProperty -Object $Config -Name 'aiProvider' -Default 'commandcode')
    $aiBaseUrl  = [string](Get-ObjectProperty -Object $Config -Name 'aiBaseUrl' -Default 'https://api.commandcode.ai/provider/v1')
    $aiModel    = [string](Get-ObjectProperty -Object $Config -Name 'aiModel' -Default '')
    $out = [ordered]@{
        nomnomManifestUrl      = [string]$Config.nomnomManifestUrl
        includeDisabledPlugins = [bool]$Config.includeDisabledPlugins
        autoHandoffToNomm      = [bool]$Config.autoHandoffToNomm
        maxBackupsPerMod       = [int]$Config.maxBackupsPerMod
        aiProvider             = $aiProvider
        aiBaseUrl              = $aiBaseUrl
        aiModel                = $aiModel
        pinnedMods             = @($pinned)
        modOverrides           = $Config.modOverrides
        githubMods             = @($ghMods)
    }
    Save-JsonFile -Path $script:ConfigPath -Object $out -Depth 10
    if (-not $SkipLastGoodBackup) {
        try {
            Ensure-LocalDirs
            $lastGoodPath = Join-Path $script:LocalDir 'config.last-good.json'
            Save-JsonFile -Path $lastGoodPath -Object $out -Depth 10
        } catch { }
    }
}

function Get-ModOverride {
    param($Config, [string]$ModId)
    if ($null -eq $Config -or $null -eq $Config.modOverrides) { return $null }
    $prop = $Config.modOverrides.PSObject.Properties[$ModId]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Set-ModOverride {
    param($Config, [string]$ModId, [hashtable]$Updates)
    $existing = Get-ModOverride -Config $Config -ModId $ModId
    $obj = [ordered]@{}
    if ($null -ne $existing) {
        foreach ($p in $existing.PSObject.Properties) {
            $obj[$p.Name] = $p.Value
        }
    }
    foreach ($k in $Updates.Keys) {
        $val = $Updates[$k]
        if ($null -eq $val) {
            if ($obj.Contains($k)) { $obj.Remove($k) }
        } else {
            $obj[$k] = $val
        }
    }
    if ($obj.Count -eq 0) {
        if ($null -ne $Config.modOverrides.PSObject.Properties[$ModId]) {
            $Config.modOverrides.PSObject.Properties.Remove($ModId)
        }
    } else {
        $psObj = [pscustomobject]$obj
        $Config.modOverrides | Add-Member -MemberType NoteProperty -Name $ModId -Value $psObj -Force
    }
    Save-Config -Config $Config
}

function Load-State {
    Ensure-LocalDirs
    $res = Read-JsonObjectSafe -Path $script:StatePath
    if ($res.Status -eq 'Missing') {
        return [ordered]@{
            httpCache = [ordered]@{}
        }
    }
    if ($res.Status -eq 'Damaged') {
        Move-DamagedFile -Path $script:StatePath | Out-Null
        Add-RecoveryNotice -Message 'The download cache file was damaged and has been reset.'
        return [ordered]@{
            httpCache = [ordered]@{}
        }
    }
    $state = $res.Value
    $dict = [ordered]@{ httpCache = [ordered]@{} }
    $cache = Get-ObjectProperty -Object $state -Name 'httpCache'
    if ($null -ne $cache -and ($cache -is [System.Management.Automation.PSCustomObject] -or $cache -is [System.Collections.IDictionary])) {
        foreach ($p in $cache.PSObject.Properties) {
            $dict.httpCache[$p.Name] = [ordered]@{
                etag      = Get-ObjectProperty -Object $p.Value -Name 'etag'
                body      = Get-ObjectProperty -Object $p.Value -Name 'body'
                fetchedAt = Get-ObjectProperty -Object $p.Value -Name 'fetchedAt'
            }
        }
    }
    return $dict
}

function Save-State {
    param([Parameter(Mandatory = $true)]$State)
    Ensure-LocalDirs
    Save-JsonFile -Path $script:StatePath -Object $State -Depth 8
}

function Read-SecretsSafe {
    $res = Read-JsonObjectSafe -Path $script:SecretsPath
    if ($res.Status -eq 'Missing') { return $null }
    if ($res.Status -eq 'Damaged') {
        Ensure-LocalDirs
        Move-DamagedFile -Path $script:SecretsPath | Out-Null
        Add-RecoveryNotice -Message 'Your saved credentials file was damaged and moved aside. Re-enter your GitHub token or AI key in Settings if needed.'
        return $null
    }
    return $res.Value
}

function Get-GitHubToken {
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        return $env:GITHUB_TOKEN.Trim()
    }
    $secrets = Read-SecretsSafe
    $tok = Get-ObjectProperty -Object $secrets -Name 'githubToken'
    if (-not [string]::IsNullOrWhiteSpace($tok)) {
        return $tok.Trim()
    }
    return $null
}

function Save-GitHubToken {
    param([string]$Token)
    Ensure-LocalDirs
    $existing = Read-SecretsSafe
    $aiKey = Get-ObjectProperty -Object $existing -Name 'aiApiKey'
    $out = [ordered]@{}
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $out['githubToken'] = $Token.Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace($aiKey)) {
        $out['aiApiKey'] = $aiKey.Trim()
    }
    if ($out.Count -eq 0) {
        if (Test-Path -LiteralPath $script:SecretsPath) {
            Remove-Item -LiteralPath $script:SecretsPath -Force
        }
        return
    }
    Save-JsonFile -Path $script:SecretsPath -Object $out
}

function Get-AiApiKey {
    if (-not [string]::IsNullOrWhiteSpace($env:COMMAND_CODE_API_KEY)) {
        return $env:COMMAND_CODE_API_KEY.Trim()
    }
    $secrets = Read-SecretsSafe
    $key = Get-ObjectProperty -Object $secrets -Name 'aiApiKey'
    if (-not [string]::IsNullOrWhiteSpace($key)) {
        return $key.Trim()
    }
    return $null
}

function Save-AiApiKey {
    param([string]$ApiKey)
    Ensure-LocalDirs
    $existing = Read-SecretsSafe
    $ghTok = Get-ObjectProperty -Object $existing -Name 'githubToken'
    $out = [ordered]@{}
    if (-not [string]::IsNullOrWhiteSpace($ghTok)) {
        $out['githubToken'] = $ghTok.Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace($ApiKey)) {
        $out['aiApiKey'] = $ApiKey.Trim()
    }
    if ($out.Count -eq 0) {
        if (Test-Path -LiteralPath $script:SecretsPath) {
            Remove-Item -LiteralPath $script:SecretsPath -Force
        }
        return
    }
    Save-JsonFile -Path $script:SecretsPath -Object $out
}

# ============================================================================
# Version Parsing & Comparison
# ============================================================================
function Parse-ModVersion {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return [pscustomobject]@{
            Raw        = ''
            Normalized = '0.0.0'
            Parts      = @(0, 0, 0, 0)
            PreRelease = ''
            IsValid    = $false
        }
    }
    $s = $Raw.Trim()
    # Strip tag prefixes like "ModName-v1.2.3", "release-1.2.3", "V1.0.2", "v0.7.5"
    if ($s -match '^[A-Za-z][A-Za-z0-9._-]*?[-_/]?[vV]?(\d+(?:\.\d+){1,3}(?:[-+][A-Za-z0-9.-]+)?)$') {
        $s = $Matches[1]
    } elseif ($s -match '^[vV](.+)$') {
        $s = $Matches[1]
    }

    # Strip build metadata (+...)
    $s = ($s -split '\+', 2)[0]

    $pre = ''
    $numPart = $s
    if ($s -match '^(\d+(?:\.\d+){0,3})(?:[-_ ]([A-Za-z0-9.-]+))?$') {
        $numPart = $Matches[1]
        if ($Matches.Count -ge 3 -and $Matches[2]) {
            $pre = $Matches[2].ToLowerInvariant()
        }
    } else {
        # Fallback: extract first version-like token
        if ($s -match '(\d+(?:\.\d+){1,3})(?:-([A-Za-z0-9.-]+))?') {
            $numPart = $Matches[1]
            if ($Matches.Count -ge 3 -and $Matches[2]) {
                $pre = $Matches[2].ToLowerInvariant()
            }
        } else {
            return [pscustomobject]@{
                Raw        = $Raw
                Normalized = $Raw.Trim()
                Parts      = @(0, 0, 0, 0)
                PreRelease = ''
                IsValid    = $false
            }
        }
    }

    $rawParts = @($numPart -split '\.' | ForEach-Object { [int]$_ })
    $parts = @(0, 0, 0, 0)
    for ($i = 0; $i -lt [Math]::Min(4, $rawParts.Count); $i++) {
        $parts[$i] = $rawParts[$i]
    }
    $norm = $numPart
    if ($pre) { $norm = "$norm-$pre" }
    return [pscustomobject]@{
        Raw        = $Raw
        Normalized = $norm
        Parts      = $parts
        PreRelease = $pre
        IsValid    = $true
    }
}

function Compare-PreRelease {
    param([string]$PreA, [string]$PreB)
    if ($PreA -eq $PreB) { return 0 }
    if ([string]::IsNullOrEmpty($PreA)) { return 1 }   # 1.0.0 > 1.0.0-rc1
    if ([string]::IsNullOrEmpty($PreB)) { return -1 }  # 1.0.0-rc1 < 1.0.0

    $aTokens = @($PreA -split '[.-]')
    $bTokens = @($PreB -split '[.-]')
    $max = [Math]::Max($aTokens.Count, $bTokens.Count)
    for ($i = 0; $i -lt $max; $i++) {
        if ($i -ge $aTokens.Count) { return -1 }
        if ($i -ge $bTokens.Count) { return 1 }
        $ta = $aTokens[$i]
        $tb = $bTokens[$i]
        if ($ta -eq $tb) { continue }
        $aNum = 0; $bNum = 0
        $aIsNum = [int]::TryParse($ta, [ref]$aNum)
        $bIsNum = [int]::TryParse($tb, [ref]$bNum)
        if ($aIsNum -and $bIsNum) {
            if ($aNum -lt $bNum) { return -1 } else { return 1 }
        }
        if ($aIsNum -and -not $bIsNum) { return -1 }
        if (-not $aIsNum -and $bIsNum) { return 1 }
        $cmp = [string]::Compare($ta, $tb, [System.StringComparison]::OrdinalIgnoreCase)
        if ($cmp -ne 0) { return [Math]::Sign($cmp) }
    }
    return 0
}

function Compare-ModVersion {
    param([string]$VersionA, [string]$VersionB)
    $a = Parse-ModVersion -Raw $VersionA
    $b = Parse-ModVersion -Raw $VersionB

    if (-not $a.IsValid -or -not $b.IsValid) {
        if ($a.Normalized -eq $b.Normalized) { return 0 }
        return [Math]::Sign([string]::Compare($a.Normalized, $b.Normalized, [System.StringComparison]::OrdinalIgnoreCase))
    }

    for ($i = 0; $i -lt 4; $i++) {
        if ($a.Parts[$i] -lt $b.Parts[$i]) { return -1 }
        if ($a.Parts[$i] -gt $b.Parts[$i]) { return 1 }
    }
    return (Compare-PreRelease -PreA $a.PreRelease -PreB $b.PreRelease)
}

function ConvertFrom-GitHubUrl {
    param([string]$InputUrl)
    if ([string]::IsNullOrWhiteSpace($InputUrl)) { return $null }
    $s = $InputUrl.Trim()
    # Accept "owner/repo" shorthand
    if ($s -match '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        $parts = $s -split '/'
        return [pscustomobject]@{
            Owner = $parts[0]
            Repo  = ($parts[1] -replace '\.git$', '')
            Key   = ("{0}/{1}" -f $parts[0], ($parts[1] -replace '\.git$', '')).ToLowerInvariant()
        }
    }
    if ($s -match 'github\.com[:/]([^/\s]+)/([^/\s#?]+)') {
        $owner = $Matches[1]
        $repo = $Matches[2] -replace '\.git$', ''
        return [pscustomobject]@{
            Owner = $owner
            Repo  = $repo
            Key   = ("{0}/{1}" -f $owner, $repo).ToLowerInvariant()
        }
    }
    return $null
}

# ============================================================================
# HTTP / ETag Cache Client
# ============================================================================
function Update-RateLimitInfo {
    param($Headers)
    if ($null -eq $Headers) { return }
    $rem = $Headers['X-RateLimit-Remaining']
    $lim = $Headers['X-RateLimit-Limit']
    $rst = $Headers['X-RateLimit-Reset']
    if ($rem) { $script:LastRateLimit.Remaining = [int]$rem }
    if ($lim) { $script:LastRateLimit.Limit = [int]$lim }
    if ($rst) {
        try {
            $epoch = [DateTimeOffset]::FromUnixTimeSeconds([long]$rst)
            $script:LastRateLimit.ResetUtc = $epoch.UtcDateTime
        } catch { }
    }
}

function Invoke-CachedJsonGet {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)]$State,
        [switch]$IsGitHubApi,
        [int]$TimeoutSeconds = 20,
        [scriptblock]$MockTransport = $null
    )
    $cacheEntry = $null
    if ($State.httpCache.Contains($Url)) {
        $cacheEntry = $State.httpCache[$Url]
    }
    $etag = if ($null -ne $cacheEntry) { $cacheEntry.etag } else { $null }

    if ($null -ne $MockTransport) {
        $resp = & $MockTransport $Url $etag
        if ($resp.StatusCode -eq 304 -and $null -ne $cacheEntry -and $null -ne $cacheEntry.body) {
            return [pscustomobject]@{
                Data       = ($cacheEntry.body | ConvertFrom-Json)
                FromCache  = $true
                StatusCode = 304
                Error      = $null
            }
        }
        if ($resp.StatusCode -eq 200) {
            $State.httpCache[$Url] = [ordered]@{
                etag      = $resp.ETag
                body      = $resp.Body
                fetchedAt = (Get-Date).ToUniversalTime().ToString('o')
            }
            return [pscustomobject]@{
                Data       = ($resp.Body | ConvertFrom-Json)
                FromCache  = $false
                StatusCode = 200
                Error      = $null
            }
        }
        return [pscustomobject]@{
            Data       = $null
            FromCache  = $false
            StatusCode = $resp.StatusCode
            Error      = $resp.Error
        }
    }

    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = "Erans-Nuclear-Manager/$script:ToolVersion"
    $req.Timeout = $TimeoutSeconds * 1000
    $req.ReadWriteTimeout = $TimeoutSeconds * 1000
    if ($IsGitHubApi) {
        $req.Accept = 'application/vnd.github+json'
        $req.Headers.Add('X-GitHub-Api-Version', '2022-11-28')
        $token = Get-GitHubToken
        if ($token) {
            $req.Headers.Add('Authorization', "Bearer $token")
        }
    } else {
        $req.Accept = 'application/json'
    }
    if (-not [string]::IsNullOrWhiteSpace($etag)) {
        $req.Headers.Add('If-None-Match', $etag)
    }

    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        if ($IsGitHubApi) { Update-RateLimitInfo -Headers $response.Headers }
        $stream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $reader.Dispose()
        $newEtag = $response.Headers['ETag']
        $State.httpCache[$Url] = [ordered]@{
            etag      = $newEtag
            body      = $body
            fetchedAt = (Get-Date).ToUniversalTime().ToString('o')
        }
        return [pscustomobject]@{
            Data       = ($body | ConvertFrom-Json)
            FromCache  = $false
            StatusCode = [int]$response.StatusCode
            Error      = $null
        }
    } catch [System.Net.WebException] {
        $webResp = $_.Exception.Response
        if ($null -ne $webResp) {
            $code = [int]$webResp.StatusCode
            if ($IsGitHubApi) { Update-RateLimitInfo -Headers $webResp.Headers }
            if ($code -eq 304 -and $null -ne $cacheEntry -and $null -ne $cacheEntry.body) {
                return [pscustomobject]@{
                    Data       = ($cacheEntry.body | ConvertFrom-Json)
                    FromCache  = $true
                    StatusCode = 304
                    Error      = $null
                }
            }
            if (($code -eq 403 -or $code -eq 429) -and $IsGitHubApi -and $script:LastRateLimit.Remaining -eq 0) {
                $resetLocal = if ($script:LastRateLimit.ResetUtc) { $script:LastRateLimit.ResetUtc.ToLocalTime().ToString('HH:mm:ss') } else { 'soon' }
                return [pscustomobject]@{
                    Data       = $null
                    FromCache  = $false
                    StatusCode = $code
                    Error      = "GitHub API rate limit reached (resets at $resetLocal). Add a free token in Menu -> 6. Settings & Token."
                }
            }
            return [pscustomobject]@{
                Data       = $null
                FromCache  = $false
                StatusCode = $code
                Error      = "HTTP $code from $Url"
            }
        }
        return [pscustomobject]@{
            Data       = $null
            FromCache  = $false
            StatusCode = 0
            Error      = $_.Exception.Message
        }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
    }
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [int]$TimeoutSeconds = 120,
        [long]$ExpectedSize = 0,
        [string]$ExpectedSha256 = ''
    )
    $parent = Split-Path -Parent $DestinationPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $rawName = [System.IO.Path]::GetFileName($DestinationPath)
    $displayName = $rawName -replace '^nomm-gh-[0-9a-fA-F]{32}-', ''
    if ([string]::IsNullOrWhiteSpace($displayName)) { $displayName = $rawName }

    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = "Erans-Nuclear-Manager/$script:ToolVersion"
    $req.AllowAutoRedirect = $true
    $req.Timeout = $TimeoutSeconds * 1000
    $req.ReadWriteTimeout = $TimeoutSeconds * 1000
    $response = $null
    $inStream = $null
    $outStream = $null
    $contentLength = [long]-1
    $downloadSucceeded = $false
    try {
        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        $contentLength = [long]$response.ContentLength
        $inStream = $response.GetResponseStream()
        $outStream = [System.IO.File]::Create($DestinationPath)
        $inStream.CopyTo($outStream)
        $downloadSucceeded = $true
    } finally {
        if ($null -ne $outStream) { $outStream.Dispose() }
        if ($null -ne $inStream) { $inStream.Dispose() }
        if ($null -ne $response) { $response.Dispose() }
        if (-not $downloadSucceeded -and (Test-Path -LiteralPath $DestinationPath -PathType Leaf)) {
            Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        }
    }

    $actualSize = if (Test-Path -LiteralPath $DestinationPath -PathType Leaf) { [long](Get-Item -LiteralPath $DestinationPath).Length } else { [long]0 }
    if ($actualSize -le 0 -or ($contentLength -ge 0 -and $actualSize -ne $contentLength) -or ($ExpectedSize -gt 0 -and $actualSize -ne $ExpectedSize)) {
        if (Test-Path -LiteralPath $DestinationPath -PathType Leaf) {
            Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        }
        throw "The download of $displayName was incomplete. Nothing was changed. Try again."
    }

    $trimmedHash = if ($null -ne $ExpectedSha256) { $ExpectedSha256.Trim() } else { '' }
    if ($trimmedHash -match '(?i)^sha256:[0-9a-f]{64}$') {
        $actualHash = Get-Sha256HashString -FilePath $DestinationPath
        if ($actualHash -ine $trimmedHash) {
            if (Test-Path -LiteralPath $DestinationPath -PathType Leaf) {
                Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
            }
            throw "The file for $displayName does not match the catalog's checksum. Nothing was changed."
        }
    }
}

# ============================================================================
# NOMNOM Registry Indexer
# ============================================================================
function Test-IsPreReleaseCategory {
    param([string]$Category)
    if ([string]::IsNullOrWhiteSpace($Category)) { return $false }
    return ($Category -match 'pre')
}

function Build-NomnomIndex {
    param($ManifestArray)
    $byId = @{}
    $byRepo = @{}
    if ($null -eq $ManifestArray) {
        return [pscustomobject]@{ ById = $byId; ByRepo = $byRepo; Count = 0 }
    }

    $items = @($ManifestArray)
    foreach ($entry in $items) {
        $id = [string](Get-ObjectProperty -Object $entry -Name 'id' -Default '')
        if ([string]::IsNullOrWhiteSpace($id)) { continue }

        $artifacts = @(Get-ObjectProperty -Object $entry -Name 'artifacts' -Default @() | Where-Object { $_ })
        $latestStable = $null
        $latestAny = $null

        foreach ($art in $artifacts) {
            $ver = [string](Get-ObjectProperty -Object $art -Name 'version' -Default '')
            if ([string]::IsNullOrWhiteSpace($ver)) { continue }
            $cat = [string](Get-ObjectProperty -Object $art -Name 'category' -Default 'release')
            $isPre = Test-IsPreReleaseCategory -Category $cat

            if ($null -eq $latestAny -or (Compare-ModVersion -VersionA $ver -VersionB $latestAny.version) -gt 0) {
                $latestAny = $art
            }
            if (-not $isPre) {
                if ($null -eq $latestStable -or (Compare-ModVersion -VersionA $ver -VersionB $latestStable.version) -gt 0) {
                    $latestStable = $art
                }
            }
        }

        $owner = [string](Get-ObjectProperty -Object $entry -Name 'githubOwner' -Default '')
        $repoName = [string](Get-ObjectProperty -Object $entry -Name 'githubRepoName' -Default '')
        $repoKey = $null
        if (-not [string]::IsNullOrWhiteSpace($owner) -and -not [string]::IsNullOrWhiteSpace($repoName)) {
            $repoKey = ("{0}/{1}" -f $owner, $repoName).ToLowerInvariant()
        } elseif ($null -ne $latestAny) {
            $dl = [string](Get-ObjectProperty -Object $latestAny -Name 'downloadUrl' -Default '')
            if ($dl -match '/releases/download/') {
                $gh = ConvertFrom-GitHubUrl -InputUrl $dl
                if ($null -ne $gh) {
                    $owner = $gh.Owner
                    $repoName = $gh.Repo
                    $repoKey = $gh.Key
                }
            }
        }

        $primaryArt = if ($null -ne $latestStable) { $latestStable } else { $latestAny }
        $pkgType = if ($null -ne $primaryArt) { [string](Get-ObjectProperty -Object $primaryArt -Name 'type' -Default 'plugin') } else { 'plugin' }
        $extends = if ($null -ne $primaryArt) { Get-ObjectProperty -Object $primaryArt -Name 'extends' } else { $null }

        $dlCountRaw = Get-ObjectProperty -Object $entry -Name 'downloadCount' -Default 0
        $dlCount = 0
        [void][int]::TryParse([string]$dlCountRaw, [ref]$dlCount)
        $authorsArr = @(Get-ObjectProperty -Object $entry -Name 'authors' -Default @() | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $contribArr = @(Get-ObjectProperty -Object $entry -Name 'contributors' -Default @() | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $tagsArr = @(Get-ObjectProperty -Object $entry -Name 'tags' -Default @() | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $urlsArr = @(
            Get-ObjectProperty -Object $entry -Name 'urls' -Default @() |
                Where-Object { $_ } |
                ForEach-Object {
                    $uVal = [string](Get-ObjectProperty -Object $_ -Name 'url' -Default '')
                    if (-not [string]::IsNullOrWhiteSpace($uVal)) {
                        [ordered]@{
                            name = [string](Get-ObjectProperty -Object $_ -Name 'name' -Default 'link')
                            url  = $uVal
                        }
                    }
                }
        )
        $clientOrServer = [string](Get-ObjectProperty -Object $entry -Name 'isClientOrServer' -Default '')
        if ([string]::IsNullOrWhiteSpace($clientOrServer)) {
            $clientOrServer = [string](Get-ObjectProperty -Object $entry -Name 'isClientOrServer:' -Default '')
        }

        $record = [pscustomobject]@{
            Id               = $id
            DisplayName      = [string](Get-ObjectProperty -Object $entry -Name 'displayName' -Default $id)
            Description      = [string](Get-ObjectProperty -Object $entry -Name 'description' -Default '')
            Authors          = $authorsArr
            Contributors     = $contribArr
            Tags             = $tagsArr
            Urls             = $urlsArr
            ImageUrl         = [string](Get-ObjectProperty -Object $entry -Name 'imageUrl' -Default '')
            IsAiAssisted     = [string](Get-ObjectProperty -Object $entry -Name 'isAiAssisted' -Default '')
            IsClientOrServer = $clientOrServer
            DownloadCount    = $dlCount
            GitHubOwner      = $owner
            GitHubRepoName   = $repoName
            RepoKey          = $repoKey
            Type             = $pkgType
            Extends          = $extends
            LatestStable     = $latestStable
            LatestAny        = $latestAny
            Artifacts        = $artifacts
        }

        $byId[$id.ToLowerInvariant()] = $record
        if (-not [string]::IsNullOrWhiteSpace($repoKey)) {
            # Avoid overwriting if multiple entries point to same repo; prefer first non-addon or store list
            if (-not $byRepo.ContainsKey($repoKey)) {
                $byRepo[$repoKey] = @($record)
            } else {
                $byRepo[$repoKey] = @($byRepo[$repoKey]) + $record
            }
        }
    }

    return [pscustomobject]@{
        ById   = $byId
        ByRepo = $byRepo
        Count  = $byId.Count
    }
}

function Get-NomnomIndex {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [switch]$Quiet
    )
    $url = [string]$Config.nomnomManifestUrl
    if ([string]::IsNullOrWhiteSpace($url)) { $url = $script:DefaultNomnomUrl }
    $res = Invoke-CachedJsonGet -Url $url -State $State -TimeoutSeconds 25
    if ($null -ne $res.Error) {
        if (-not $Quiet) {
            Write-Host ("WARNING: Could not fetch NOMNOM manifest: {0}" -f $res.Error) -ForegroundColor Yellow
        }
        # Fallback to stale cache if present
        if ($State.httpCache.Contains($url) -and $State.httpCache[$url].body) {
            return (Build-NomnomIndex -ManifestArray ($State.httpCache[$url].body | ConvertFrom-Json))
        }
        return (Build-NomnomIndex -ManifestArray $null)
    }
    return (Build-NomnomIndex -ManifestArray $res.Data)
}

# ============================================================================
# Local Mod Scanner
# ============================================================================
function Get-PluginDllMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [string]$ModId = '',
        [string]$GameDir = ''
    )
    if ([string]::IsNullOrWhiteSpace($FolderPath) -or -not (Test-Path -LiteralPath $FolderPath)) {
        return $null
    }
    if (Test-Path -LiteralPath $FolderPath -PathType Leaf) {
        $singleItem = Get-Item -LiteralPath $FolderPath -ErrorAction SilentlyContinue
        if ($null -eq $singleItem -or $singleItem.Extension -ine '.dll') { return $null }
        $dlls = @($singleItem)
    } else {
        $dlls = @(Get-ChildItem -LiteralPath $FolderPath -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -ieq '.dll' })
    }
    if ($dlls.Count -eq 0) { return $null }

    $resolvedGd = if (-not [string]::IsNullOrWhiteSpace($GameDir)) { $GameDir } elseif (-not [string]::IsNullOrWhiteSpace($script:ResolvedGameDir)) { $script:ResolvedGameDir } else { '' }
    $cecilAsm = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Mono.Cecil' } | Select-Object -First 1
    if ($null -eq $cecilAsm -and -not [string]::IsNullOrWhiteSpace($resolvedGd)) {
        $cecilPath = Join-Path $resolvedGd 'BepInEx\core\Mono.Cecil.dll'
        if (Test-Path -LiteralPath $cecilPath -PathType Leaf) {
            try {
                $cecilAsm = [System.Reflection.Assembly]::LoadFrom($cecilPath)
            } catch { }
        }
    }
    if ($null -eq $cecilAsm) { return $null }

    $folderName = [System.IO.Path]::GetFileName($FolderPath)
    $candidates = @()
    foreach ($dll in $dlls) {
        $ms = $null
        $asm = $null
        try {
            $fs = New-Object System.IO.FileStream($dll.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $ms = New-Object System.IO.MemoryStream
                $fs.CopyTo($ms)
                $ms.Position = 0
            } finally {
                $fs.Dispose()
            }
            $rp = New-Object Mono.Cecil.ReaderParameters
            $rp.ReadSymbols = $false
            $asm = [Mono.Cecil.AssemblyDefinition]::ReadAssembly($ms, $rp)

            $bepGuid = ''
            $bepName = ''
            $bepVer = ''
            foreach ($t in $asm.MainModule.Types) {
                if (-not $t.HasCustomAttributes) { continue }
                foreach ($ca in $t.CustomAttributes) {
                    if ($ca.AttributeType.Name -eq 'BepInPlugin' -and $ca.HasConstructorArguments -and $ca.ConstructorArguments.Count -ge 3) {
                        $bepGuid = [string]$ca.ConstructorArguments[0].Value
                        $bepName = [string]$ca.ConstructorArguments[1].Value
                        $bepVer  = [string]$ca.ConstructorArguments[2].Value
                        break
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($bepVer) -or -not [string]::IsNullOrWhiteSpace($bepName)) { break }
            }
            if ([string]::IsNullOrWhiteSpace($bepGuid) -and [string]::IsNullOrWhiteSpace($bepName) -and [string]::IsNullOrWhiteSpace($bepVer)) {
                continue
            }

            $prodVer = ''
            foreach ($ca in $asm.CustomAttributes) {
                if ($ca.AttributeType.Name -eq 'AssemblyInformationalVersionAttribute' -and $ca.HasConstructorArguments -and $ca.ConstructorArguments.Count -ge 1) {
                    $prodVer = [string]$ca.ConstructorArguments[0].Value
                    break
                }
            }

            $score = 0
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($dll.Name)
            if (-not [string]::IsNullOrWhiteSpace($ModId)) {
                if ($baseName -ieq $ModId -or $bepGuid -ieq $ModId -or $bepName -ieq $ModId) { $score += 10 }
                elseif ($baseName -imatch [regex]::Escape($ModId) -or $bepGuid -imatch [regex]::Escape($ModId)) { $score += 5 }
            }
            if (-not [string]::IsNullOrWhiteSpace($folderName)) {
                if ($baseName -ieq $folderName -or $bepGuid -ieq $folderName) { $score += 8 }
                elseif ($baseName -imatch [regex]::Escape($folderName)) { $score += 4 }
            }

            $candidates += [pscustomobject]@{
                DllFileName    = $dll.Name
                DllPath        = $dll.FullName
                PluginGuid     = $bepGuid.Trim()
                PluginName     = $bepName.Trim()
                PluginVersion  = $bepVer.Trim()
                ProductVersion = $prodVer.Trim()
                Score          = $score
            }
        } catch {
            # Ignore non-managed/native or unreadable DLLs
        } finally {
            if ($null -ne $asm) { try { $asm.Dispose() } catch { } }
            if ($null -ne $ms) { try { $ms.Dispose() } catch { } }
        }
    }

    if ($candidates.Count -eq 0) { return $null }
    return ($candidates | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'DllFileName'; Descending = $false } | Select-Object -First 1)
}

function Test-CustomBuildMismatch {
    param(
        [string]$MetaVersion = '',
        $DllMeta = $null,
        [string]$FileName = '',
        [string]$DownloadUrl = ''
    )
    if ($null -eq $DllMeta) {
        return [pscustomobject]@{
            IsCustomBuild         = $false
            EffectiveVersion      = $MetaVersion
            Reason                = ''
            HasVersionMismatch    = $false
            VersionMismatchReason = ''
        }
    }

    $bepName = [string]$DllMeta.PluginName
    $bepVer = [string]$DllMeta.PluginVersion
    $prodVer = [string]$DllMeta.ProductVersion
    $metaStr = if ([string]::IsNullOrWhiteSpace($MetaVersion)) { '0.0.0' } else { $MetaVersion.Trim() }
    $metaParsed = Parse-ModVersion -Raw $metaStr
    $metaPre = [string](Get-ObjectProperty -Object $metaParsed -Name 'PreRelease' -Default '')

    $prodNoBuild = if (-not [string]::IsNullOrWhiteSpace($prodVer)) { ($prodVer -split '\+', 2)[0].Trim() } else { '' }
    $prodNumeric = ''
    $prodTag = ''
    if (-not [string]::IsNullOrWhiteSpace($prodNoBuild)) {
        $pm = [regex]::Match($prodNoBuild, '^v?(\d+(?:\.\d+){1,3})(?:-([0-9A-Za-z._-]+))?')
        if ($pm.Success) {
            $prodNumeric = $pm.Groups[1].Value
            if ($pm.Groups[2].Success) { $prodTag = $pm.Groups[2].Value }
        }
    }

    $isCustom = $false
    $effectiveVer = $metaStr
    $reasons = @()

    # 1. BepInPlugin version is newer than meta.json version
    $bepAhead = $false
    if (-not [string]::IsNullOrWhiteSpace($bepVer) -and (Compare-ModVersion -VersionA $bepVer -VersionB $metaStr) -gt 0) {
        $isCustom = $true
        $bepAhead = $true
        $effectiveVer = $bepVer
        $reasons += "DLL BepInPlugin version ($bepVer) is newer than meta.json ($metaStr)"
    }

    # 2. ProductVersion carries a custom prerelease/suffix tag not present in meta.json (e.g. 0.4.4-eran+commit)
    if (-not [string]::IsNullOrWhiteSpace($prodTag) -and $prodTag -ine $metaPre) {
        $isCustom = $true
        if (-not $bepAhead) {
            $effectiveVer = if (-not [string]::IsNullOrWhiteSpace($bepVer) -and (Compare-ModVersion -VersionA $bepVer -VersionB $metaStr) -ne 0) { $bepVer } else { $prodNoBuild }
        }
        $reasons += "DLL ProductVersion ($prodVer) has custom tag '-$prodTag'"
    }

    # 3. ProductVersion numeric version is newer than meta.json (ignoring .NET SDK default 1.0.0 / 0.0.0.0)
    $isDefaultDotNetVer = ($prodNumeric -in @('0.0.0', '0.0.0.0', '1.0.0', '1.0.0.0')) -and [string]::IsNullOrWhiteSpace($prodTag)
    if (-not $isCustom -and -not $isDefaultDotNetVer -and -not [string]::IsNullOrWhiteSpace($prodNumeric)) {
        if ((Compare-ModVersion -VersionA $prodNumeric -VersionB $metaStr) -gt 0) {
            $isCustom = $true
            $effectiveVer = if (-not [string]::IsNullOrWhiteSpace($bepVer)) { $bepVer } else { $prodNumeric }
            $reasons += "DLL ProductVersion ($prodVer) is newer than meta.json ($metaStr)"
        }
    }

    $reasonText = ''
    if ($isCustom) {
        $dllLabel = if (-not [string]::IsNullOrWhiteSpace($bepName)) { "$bepName $bepVer".Trim() } else { $effectiveVer }
        $prodPart = if (-not [string]::IsNullOrWhiteSpace($prodVer)) { " (ProductVersion $prodVer)" } else { '' }
        $reasonText = "DLL reports $dllLabel$prodPart vs meta.json $metaStr"
    }

    # Check for mislabelled older DLL: DLL is older than meta.json AND meta.json's own fileName or downloadUrl agrees with DLL, not meta.json
    $hasVersionMismatch = $false
    $versionMismatchReason = ''
    if (-not $isCustom -and -not [string]::IsNullOrWhiteSpace($bepVer) -and (Compare-ModVersion -VersionA $bepVer -VersionB $metaStr) -lt 0) {
        $urlOnlyVer = Get-VersionFromUrlOrFileName -Url $DownloadUrl
        $fileOnlyVer = Get-VersionFromUrlOrFileName -FileName $FileName
        $matchedVer = ''
        if (-not [string]::IsNullOrWhiteSpace($urlOnlyVer) -and (Compare-ModVersion -VersionA $urlOnlyVer -VersionB $bepVer) -eq 0 -and (Compare-ModVersion -VersionA $urlOnlyVer -VersionB $metaStr) -ne 0) {
            $matchedVer = $urlOnlyVer
        } elseif (-not [string]::IsNullOrWhiteSpace($fileOnlyVer) -and (Compare-ModVersion -VersionA $fileOnlyVer -VersionB $bepVer) -eq 0 -and (Compare-ModVersion -VersionA $fileOnlyVer -VersionB $metaStr) -ne 0) {
            $matchedVer = $fileOnlyVer
        }
        if (-not [string]::IsNullOrWhiteSpace($matchedVer)) {
            $hasVersionMismatch = $true
            $versionMismatchReason = "meta.json claims $metaStr, but its file/URL ($matchedVer) and installed DLL ($bepVer) are actually $bepVer"
        }
    }

    return [pscustomobject]@{
        IsCustomBuild         = $isCustom
        EffectiveVersion      = $effectiveVer
        Reason                = $reasonText
        HasVersionMismatch    = $hasVersionMismatch
        VersionMismatchReason = $versionMismatchReason
    }
}

function Get-InstalledMods {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $NomnomIndex = $null
    )
    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $disabledDir = Join-Path $GameDir 'BepInEx\disabledPlugins'

    $nommMods = @()
    $localMods = @()
    $unmanagedMods = @()

    $scanTargets = @(
        @{ Path = $pluginsDir; Location = 'enabled-plugin' },
        @{ Path = $addonsDir; Location = 'enabled-addon' }
    )
    if ($Config.includeDisabledPlugins) {
        $scanTargets += @{ Path = $disabledDir; Location = 'disabled' }
    }

    foreach ($target in $scanTargets) {
        if (-not (Test-Path -LiteralPath $target.Path -PathType Container)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $target.Path -Directory -ErrorAction SilentlyContinue)
        foreach ($dir in $dirs) {
            $metaPath = Join-Path $dir.FullName 'meta.json'
            if (Test-Path -LiteralPath $metaPath -PathType Leaf) {
                try {
                    $meta = Read-JsonFile -Path $metaPath
                    if ($null -eq $meta) { continue }
                    $art = Get-ObjectProperty -Object $meta -Name 'artifact'
                    $id = [string](Get-ObjectProperty -Object $meta -Name 'id' -Default $dir.Name)
                    $dlUrl = [string](Get-ObjectProperty -Object $art -Name 'downloadUrl' -Default '')
                    if ([string]::IsNullOrWhiteSpace($dlUrl)) {
                        $dlUrl = [string](Get-ObjectProperty -Object $art -Name 'downloadURL' -Default '')
                    }
                    $fileName = [string](Get-ObjectProperty -Object $art -Name 'fileName' -Default '')
                    if ([string]::IsNullOrWhiteSpace($fileName) -and -not [string]::IsNullOrWhiteSpace($dlUrl)) {
                        try {
                            $fileName = [System.IO.Path]::GetFileName(([System.Uri]$dlUrl).AbsolutePath)
                        } catch { }
                    }
                    $version = [string](Get-ObjectProperty -Object $art -Name 'version' -Default '0.0.0')
                    $category = [string](Get-ObjectProperty -Object $art -Name 'category' -Default 'release')
                    $modType = [string](Get-ObjectProperty -Object $art -Name 'type' -Default '')
                    if ([string]::IsNullOrWhiteSpace($modType)) {
                        $modType = if ($target.Location -eq 'enabled-addon') { 'addon' } else { 'plugin' }
                    }

                    $gh = ConvertFrom-GitHubUrl -InputUrl $dlUrl
                    $repoKey = if ($null -ne $gh) { $gh.Key } else { $null }
                    $owner = if ($null -ne $gh) { $gh.Owner } else { $null }
                    $repoName = if ($null -ne $gh) { $gh.Repo } else { $null }

                    if (-not $repoKey -and $null -ne $NomnomIndex -and $NomnomIndex.ById.ContainsKey($id.ToLowerInvariant())) {
                        $nRec = $NomnomIndex.ById[$id.ToLowerInvariant()]
                        if ($nRec.RepoKey) {
                            $repoKey = $nRec.RepoKey
                            $owner = $nRec.GitHubOwner
                            $repoName = $nRec.GitHubRepoName
                        }
                    }

                    $override = Get-ModOverride -Config $Config -ModId $id
                    $includePre = Test-IsPreReleaseCategory -Category $category
                    if ($null -ne $override -and $null -ne $override.PSObject.Properties['includePrereleases']) {
                        $includePre = [bool]$override.includePrereleases
                    }
                    $assetPattern = if ($null -ne $override -and $null -ne $override.PSObject.Properties['assetPattern']) { [string]$override.assetPattern } else { '' }

                    $isPinned = @($Config.pinnedMods | Where-Object { $_ -ieq $id }).Count -gt 0
                    $dllMeta = $null
                    if ($modType -ne 'addon' -and $target.Location -ne 'enabled-addon') {
                        $dllMeta = Get-PluginDllMetadata -FolderPath $dir.FullName -ModId $id -GameDir $GameDir
                    }
                    $customCheck = Test-CustomBuildMismatch -MetaVersion $version -DllMeta $dllMeta -FileName $fileName -DownloadUrl $dlUrl

                    $nommMods += [pscustomobject]@{
                        Source                = 'NOMM'
                        Id                    = $id
                        FolderName            = $dir.Name
                        FolderPath            = $dir.FullName
                        MetaPath              = $metaPath
                        Meta                  = $meta
                        Location              = $target.Location
                        Type                  = $modType
                        Version               = $customCheck.EffectiveVersion
                        MetaVersion           = $version
                        IsCustomBuild         = [bool]$customCheck.IsCustomBuild
                        CustomBuildReason     = [string]$customCheck.Reason
                        HasVersionMismatch    = [bool]$customCheck.HasVersionMismatch
                        VersionMismatchReason = [string]$customCheck.VersionMismatchReason
                        DllFileName        = if ($null -ne $dllMeta) { [string]$dllMeta.DllFileName } else { '' }
                        DllPluginName      = if ($null -ne $dllMeta) { [string]$dllMeta.PluginName } else { '' }
                        DllPluginVersion   = if ($null -ne $dllMeta) { [string]$dllMeta.PluginVersion } else { '' }
                        DllProductVersion  = if ($null -ne $dllMeta) { [string]$dllMeta.ProductVersion } else { '' }
                        Category           = $category
                        FileName           = $fileName
                        DownloadUrl        = $dlUrl
                        GitHubOwner        = $owner
                        GitHubRepoName     = $repoName
                        RepoKey            = $repoKey
                        IncludePrereleases = $includePre
                        AssetPattern       = $assetPattern
                        IsPinned           = $isPinned
                    }
                } catch {
                    Write-AppLog -Level 'WARN' -Message "Failed to parse $metaPath : $($_.Exception.Message)"
                }
            } else {
                # Check if this is a tracked GitHub-only mod before treating as a local mod
                $isTrackedGh = @($Config.githubMods | Where-Object { $_.name -ieq $dir.Name }).Count -gt 0
                if (-not $isTrackedGh) {
                    $hasNobp = $false
                    if ($target.Location -ne 'enabled-addon') {
                        $nobpHit = Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Filter '*.nobp' -ErrorAction SilentlyContinue | Select-Object -First 1
                        $hasNobp = ($null -ne $nobpHit)
                    }
                    $localType = if ($target.Location -eq 'enabled-addon' -or $hasNobp) { 'addon' } else { 'plugin' }
                    $localDllMeta = $null
                    if ($localType -ne 'addon') {
                        $localDllMeta = Get-PluginDllMetadata -FolderPath $dir.FullName -ModId $dir.Name -GameDir $GameDir
                    }
                    $localVer = if ($null -ne $localDllMeta -and -not [string]::IsNullOrWhiteSpace($localDllMeta.PluginVersion)) { [string]$localDllMeta.PluginVersion } else { '' }
                    $localMods += [pscustomobject]@{
                        Source             = 'Local'
                        Kind               = 'folder'
                        Id                 = $dir.Name
                        FolderName         = $dir.Name
                        FolderPath         = $dir.FullName
                        MetaPath           = $null
                        Meta               = $null
                        Location           = $target.Location
                        Type               = $localType
                        Version            = $localVer
                        MetaVersion        = ''
                        IsCustomBuild      = $false
                        CustomBuildReason  = ''
                        DllFileName        = if ($null -ne $localDllMeta) { [string]$localDllMeta.DllFileName } else { '' }
                        DllPluginName      = if ($null -ne $localDllMeta) { [string]$localDllMeta.PluginName } else { '' }
                        DllPluginVersion   = if ($null -ne $localDllMeta) { [string]$localDllMeta.PluginVersion } else { '' }
                        DllProductVersion  = if ($null -ne $localDllMeta) { [string]$localDllMeta.ProductVersion } else { '' }
                        Category           = 'local'
                        FileName           = ''
                        DownloadUrl        = ''
                        GitHubOwner        = $null
                        GitHubRepoName     = $null
                        RepoKey            = $null
                        IncludePrereleases = $false
                        AssetPattern       = ''
                        IsPinned           = $false
                    }
                    if ($target.Location -ne 'disabled') {
                        $unmanagedMods += [pscustomobject]@{
                            Name       = $dir.Name
                            Path       = $dir.FullName
                            Location   = $target.Location
                            Kind       = 'folder'
                        }
                    }
                }
            }
        }

        $looseFiles = @(Get-ChildItem -LiteralPath $target.Path -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.dll', '.nobp') })
        foreach ($f in $looseFiles) {
            $looseType = if ($target.Location -eq 'enabled-addon' -or $f.Extension -ieq '.nobp') { 'addon' } else { 'plugin' }
            $looseDllMeta = $null
            if ($f.Extension -ieq '.dll') {
                $looseDllMeta = Get-PluginDllMetadata -FolderPath $f.FullName -ModId $f.BaseName -GameDir $GameDir
            }
            $looseVer = if ($null -ne $looseDllMeta -and -not [string]::IsNullOrWhiteSpace($looseDllMeta.PluginVersion)) { [string]$looseDllMeta.PluginVersion } else { '' }
            $localMods += [pscustomobject]@{
                Source             = 'Local'
                Kind               = 'file'
                Id                 = $f.Name
                FolderName         = $f.Name
                FolderPath         = $f.FullName
                MetaPath           = $null
                Meta               = $null
                Location           = $target.Location
                Type               = $looseType
                Version            = $looseVer
                MetaVersion        = ''
                IsCustomBuild      = $false
                CustomBuildReason  = ''
                DllFileName        = if ($f.Extension -ieq '.dll') { $f.Name } else { '' }
                DllPluginName      = if ($null -ne $looseDllMeta) { [string]$looseDllMeta.PluginName } else { '' }
                DllPluginVersion   = if ($null -ne $looseDllMeta) { [string]$looseDllMeta.PluginVersion } else { '' }
                DllProductVersion  = if ($null -ne $looseDllMeta) { [string]$looseDllMeta.ProductVersion } else { '' }
                Category           = 'local'
                FileName           = $f.Name
                DownloadUrl        = ''
                GitHubOwner        = $null
                GitHubRepoName     = $null
                RepoKey            = $null
                IncludePrereleases = $false
                AssetPattern       = ''
                IsPinned           = $false
            }
            if ($target.Location -ne 'disabled') {
                $unmanagedMods += [pscustomobject]@{
                    Name     = $f.Name
                    Path     = $f.FullName
                    Location = $target.Location
                    Kind     = 'file'
                }
            }
        }
    }

    # Build tracked GitHub-only mods list
    $ghMods = @()
    foreach ($entry in @($Config.githubMods | Where-Object { $_ })) {
        $gh = ConvertFrom-GitHubUrl -InputUrl ([string]$entry.repo)
        if ($null -eq $gh) { continue }
        $mType = if (Get-ObjectProperty -Object $entry -Name 'type') { [string]$entry.type } else { 'plugin' }
        $mName = if (Get-ObjectProperty -Object $entry -Name 'name') { [string]$entry.name } else { $gh.Repo }
        $targetRoot = if ($mType -eq 'addon') { $addonsDir } else { $pluginsDir }
        $enabledPath = Join-Path $targetRoot $mName
        $disabledPath = Join-Path $disabledDir $mName
        $isDisabled = (Test-Path -LiteralPath $disabledPath -PathType Container) -and -not (Test-Path -LiteralPath $enabledPath -PathType Container)
        $folderPath = if ($isDisabled) { $disabledPath } else { $enabledPath }
        $location = if ($isDisabled) { 'disabled' } elseif ($mType -eq 'addon') { 'enabled-addon' } else { 'enabled-plugin' }
        $isPinned = @($Config.pinnedMods | Where-Object { $_ -ieq $mName }).Count -gt 0
        $ghMetaVersion = [string](Get-ObjectProperty -Object $entry -Name 'installedVersion' -Default '0.0.0')
        $ghDllMeta = $null
        if ($mType -ne 'addon' -and $location -ne 'enabled-addon') {
            $ghDllMeta = Get-PluginDllMetadata -FolderPath $folderPath -ModId $mName -GameDir $GameDir
        }
        $ghFileName = [string](Get-ObjectProperty -Object $entry -Name 'installedAsset' -Default '')
        $ghDlUrl = [string](Get-ObjectProperty -Object $entry -Name 'downloadUrl' -Default '')
        $ghCustomCheck = Test-CustomBuildMismatch -MetaVersion $ghMetaVersion -DllMeta $ghDllMeta -FileName $ghFileName -DownloadUrl $ghDlUrl
        $ghMods += [pscustomobject]@{
            Source                = 'GitHub'
            Id                    = $mName
            FolderName            = $mName
            FolderPath            = $folderPath
            MetaPath              = $null
            Meta                  = $null
            Location              = $location
            Type                  = $mType
            Version               = $ghCustomCheck.EffectiveVersion
            MetaVersion           = $ghMetaVersion
            IsCustomBuild         = [bool]$ghCustomCheck.IsCustomBuild
            CustomBuildReason     = [string]$ghCustomCheck.Reason
            HasVersionMismatch    = [bool]$ghCustomCheck.HasVersionMismatch
            VersionMismatchReason = [string]$ghCustomCheck.VersionMismatchReason
            DllFileName        = if ($null -ne $ghDllMeta) { [string]$ghDllMeta.DllFileName } else { '' }
            DllPluginName      = if ($null -ne $ghDllMeta) { [string]$ghDllMeta.PluginName } else { '' }
            DllPluginVersion   = if ($null -ne $ghDllMeta) { [string]$ghDllMeta.PluginVersion } else { '' }
            DllProductVersion  = if ($null -ne $ghDllMeta) { [string]$ghDllMeta.ProductVersion } else { '' }
            InstalledTag       = [string](Get-ObjectProperty -Object $entry -Name 'installedTag' -Default '')
            Category           = if ([bool](Get-ObjectProperty -Object $entry -Name 'includePrereleases' -Default $false)) { 'preRelease' } else { 'release' }
            FileName           = [string](Get-ObjectProperty -Object $entry -Name 'installedAsset' -Default '')
            DownloadUrl        = [string](Get-ObjectProperty -Object $entry -Name 'downloadUrl' -Default '')
            GitHubOwner        = $gh.Owner
            GitHubRepoName     = $gh.Repo
            RepoKey            = $gh.Key
            IncludePrereleases = [bool](Get-ObjectProperty -Object $entry -Name 'includePrereleases' -Default $false)
            AssetPattern       = [string](Get-ObjectProperty -Object $entry -Name 'assetPattern' -Default '')
            IsPinned           = $isPinned
            ConfigEntry        = $entry
        }
    }

    return [pscustomobject]@{
        NommMods      = $nommMods
        GitHubMods    = $ghMods
        LocalMods     = $localMods
        UnmanagedMods = $unmanagedMods
    }
}

# ============================================================================
# GitHub Releases & Smart Asset Selection
# ============================================================================
function Get-LatestGitHubRelease {
    param(
        [Parameter(Mandatory = $true)][string]$Owner,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)]$State,
        [bool]$IncludePrereleases = $false,
        [scriptblock]$MockTransport = $null
    )
    $url = "https://api.github.com/repos/$Owner/$Repo/releases?per_page=15"
    $res = Invoke-CachedJsonGet -Url $url -State $State -IsGitHubApi -MockTransport $MockTransport
    if ($null -ne $res.Error) {
        return [pscustomobject]@{ Release = $null; Version = $null; Error = $res.Error; FromCache = $false }
    }
    $releases = @($res.Data | Where-Object { $_ -and -not [bool]$_.draft })
    if (-not $IncludePrereleases) {
        $releases = @($releases | Where-Object { -not [bool]$_.prerelease })
    }
    if ($releases.Count -eq 0) {
        $kind = if ($IncludePrereleases) { 'releases' } else { 'stable releases' }
        return [pscustomobject]@{ Release = $null; Version = $null; Error = "No $kind found"; FromCache = $res.FromCache }
    }

    # Pick highest semver release among returned candidates (handles backported tags cleanly)
    $best = $releases[0]
    $bestVer = (Parse-ModVersion -Raw ([string]$best.tag_name)).Normalized
    foreach ($rel in $releases) {
        $v = (Parse-ModVersion -Raw ([string]$rel.tag_name)).Normalized
        if ((Compare-ModVersion -VersionA $v -VersionB $bestVer) -gt 0) {
            $best = $rel
            $bestVer = $v
        }
    }

    return [pscustomobject]@{
        Release   = $best
        Version   = $bestVer
        TagName   = [string]$best.tag_name
        IsPre     = [bool]$best.prerelease
        Assets    = @($best.assets | Where-Object { $_ })
        Error     = $null
        FromCache = $res.FromCache
    }
}

function Get-GitHubRepoMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$Owner,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)]$State,
        [scriptblock]$MockTransport = $null
    )
    $description = ''
    $topics = @()
    $readmeText = ''

    try {
        $repoUrl = "https://api.github.com/repos/$Owner/$Repo"
        $repoRes = Invoke-CachedJsonGet -Url $repoUrl -State $State -IsGitHubApi -TimeoutSeconds 12 -MockTransport $MockTransport
        if ($null -eq $repoRes.Error -and $null -ne $repoRes.Data) {
            $description = [string](Get-ObjectProperty -Object $repoRes.Data -Name 'description' -Default '')
            $rawTopics = Get-ObjectProperty -Object $repoRes.Data -Name 'topics' -Default @()
            if ($null -ne $rawTopics) {
                $topics = @($rawTopics | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
        }
    } catch { }

    try {
        $readmeUrl = "https://api.github.com/repos/$Owner/$Repo/readme"
        $readmeRes = Invoke-CachedJsonGet -Url $readmeUrl -State $State -IsGitHubApi -TimeoutSeconds 12 -MockTransport $MockTransport
        if ($null -eq $readmeRes.Error -and $null -ne $readmeRes.Data) {
            $b64 = [string](Get-ObjectProperty -Object $readmeRes.Data -Name 'content' -Default '')
            $enc = [string](Get-ObjectProperty -Object $readmeRes.Data -Name 'encoding' -Default 'base64')
            if ($b64 -and $enc -ieq 'base64') {
                $cleanB64 = $b64 -replace '\s+', ''
                $bytes = [System.Convert]::FromBase64String($cleanB64)
                $decoded = [System.Text.Encoding]::UTF8.GetString($bytes)
                if ($decoded.Length -gt 16384) {
                    $decoded = $decoded.Substring(0, 16384)
                }
                $readmeText = $decoded
            }
        }
    } catch { }

    return [pscustomobject]@{
        Description = $description
        Topics      = $topics
        ReadmeText  = $readmeText
    }
}

function Resolve-GitHubModTypePreview {
    param(
        [string]$RepoKey = '',
        $ExistingNomnom = $null,
        $Candidates = @(),
        $Release = $null,
        $RepoMetadata = $null
    )
    if ($null -ne $ExistingNomnom) {
        $nomType = [string](Get-ObjectProperty -Object $ExistingNomnom -Name 'Type' -Default 'plugin')
        $nomExt = Get-ObjectProperty -Object $ExistingNomnom -Name 'Extends' -Default $null
        $nomExtId = if ($null -ne $nomExt) { [string](Get-ObjectProperty -Object $nomExt -Name 'id' -Default '') } else { '' }
        $resolved = if ($nomType -eq 'addon' -or $nomExtId -ieq $script:BlueprinterId) { 'addon' } else { 'plugin' }
        return [pscustomobject]@{
            Type       = $resolved
            Confidence = 'high'
            Reason     = 'Matched in NOMNOM catalog'
        }
    }

    if ($RepoKey -ieq 'nikkorap/noblueprinter-releases' -or $RepoKey -match '(?i)/noblueprinter(-releases)?$') {
        return [pscustomobject]@{
            Type       = 'plugin'
            Confidence = 'high'
            Reason     = 'Blueprinter core plugin'
        }
    }

    $candList = @($Candidates | Where-Object { $_ })
    if (@($candList | Where-Object { [string](Get-ObjectProperty -Object $_ -Name 'Name' -Default '') -like '*.nobp' }).Count -gt 0) {
        return [pscustomobject]@{
            Type       = 'addon'
            Confidence = 'high'
            Reason     = 'Release includes a .nobp Blueprinter package'
        }
    }

    $parts = New-Object System.Collections.Generic.List[string]
    if ($null -ne $RepoMetadata) {
        $d = [string](Get-ObjectProperty -Object $RepoMetadata -Name 'Description' -Default '')
        if ($d) { $parts.Add($d) }
        $t = Get-ObjectProperty -Object $RepoMetadata -Name 'Topics' -Default @()
        if ($null -ne $t) {
            $tJoined = (@($t) -join ' ')
            if ($tJoined) { $parts.Add($tJoined) }
        }
        $rm = [string](Get-ObjectProperty -Object $RepoMetadata -Name 'ReadmeText' -Default '')
        if ($rm) { $parts.Add($rm) }
    }
    if ($null -ne $Release) {
        $relObj = Get-ObjectProperty -Object $Release -Name 'Release' -Default $Release
        if ($null -ne $relObj) {
            $rName = [string](Get-ObjectProperty -Object $relObj -Name 'name' -Default '')
            $rBody = [string](Get-ObjectProperty -Object $relObj -Name 'body' -Default '')
            if ($rName) { $parts.Add($rName) }
            if ($rBody) { $parts.Add($rBody) }
        }
    }
    $combined = ($parts.ToArray() -join "`n")

    if (-not [string]::IsNullOrWhiteSpace($combined)) {
        if ($combined -match '(?i)\.nobp\b') {
            return [pscustomobject]@{
                Type       = 'addon'
                Confidence = 'medium'
                Reason     = 'Release notes or README mention a .nobp Blueprinter package'
            }
        }
        if ($combined -match '(?i)(com\.nikkorap\.blueprinter|blueprinter)[/\\]addons') {
            return [pscustomobject]@{
                Type       = 'addon'
                Confidence = 'medium'
                Reason     = 'Install instructions reference Blueprinter addons folder'
            }
        }
        if ($combined -match '(?i)\(blueprinter\)' -or
            $combined -match '(?i)\b(requires?|needs?|built\s+with|made\s+with|made\s+for)\b[^.\r\n]{0,60}\bblueprinter\b' -or
            $combined -match '(?i)\bblueprinter\s+(addon|add-on|aircraft|jet|plane|vehicle|pack|weapon|mod)\b') {
            return [pscustomobject]@{
                Type       = 'addon'
                Confidence = 'medium'
                Reason     = 'Repo or release notes indicate a Blueprinter addon'
            }
        }
    }

    return [pscustomobject]@{
        Type       = 'plugin'
        Confidence = 'low'
        Reason     = 'Defaulted to BepInEx Plugin (will verify package on install)'
    }
}

function Test-DllIsBlueprinterAddon {
    param(
        [Parameter(Mandatory = $true)][string]$DllPath,
        [string]$GameDir = ''
    )
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        return [pscustomobject]@{ IsAddon = $false; Confidence = 'low'; Reason = 'DLL not found' }
    }
    $resolvedGd = if (-not [string]::IsNullOrWhiteSpace($GameDir)) { $GameDir } elseif (-not [string]::IsNullOrWhiteSpace($script:ResolvedGameDir)) { $script:ResolvedGameDir } else { '' }
    $cecilAsm = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Mono.Cecil' } | Select-Object -First 1
    if ($null -eq $cecilAsm -and -not [string]::IsNullOrWhiteSpace($resolvedGd)) {
        $cecilPath = Join-Path $resolvedGd 'BepInEx\core\Mono.Cecil.dll'
        if (Test-Path -LiteralPath $cecilPath -PathType Leaf) {
            try {
                $cecilAsm = [System.Reflection.Assembly]::LoadFrom($cecilPath)
            } catch { }
        }
    }
    if ($null -eq $cecilAsm) {
        return [pscustomobject]@{ IsAddon = $false; Confidence = 'low'; Reason = 'Mono.Cecil unavailable for DLL inspection' }
    }

    $fs = $null
    $asm = $null
    try {
        $fs = New-Object System.IO.FileStream($DllPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $rp = New-Object Mono.Cecil.ReaderParameters
        $rp.ReadSymbols = $false
        $asm = [Mono.Cecil.AssemblyDefinition]::ReadAssembly($fs, $rp)

        # Guard: never classify Blueprinter itself as an addon
        foreach ($t in $asm.MainModule.Types) {
            if (-not $t.HasCustomAttributes) { continue }
            foreach ($ca in $t.CustomAttributes) {
                if ($ca.AttributeType.Name -eq 'BepInPlugin' -and $ca.HasConstructorArguments -and $ca.ConstructorArguments.Count -ge 1) {
                    $guid = [string]$ca.ConstructorArguments[0].Value
                    if ($guid -ieq $script:BlueprinterId) {
                        return [pscustomobject]@{ IsAddon = $false; Confidence = 'high'; Reason = 'Blueprinter core plugin' }
                    }
                }
            }
        }

        # Embedded .nobp resource inside DLL (standard pattern for Blueprinter addon DLLs)
        foreach ($res in $asm.MainModule.Resources) {
            if ($res.Name -match '(?i)\.nobp$') {
                return [pscustomobject]@{ IsAddon = $true; Confidence = 'high'; Reason = 'DLL contains an embedded .nobp Blueprinter package' }
            }
        }

        # Explicit BepInDependency on com.nikkorap.blueprinter
        foreach ($t in $asm.MainModule.Types) {
            if (-not $t.HasCustomAttributes) { continue }
            foreach ($ca in $t.CustomAttributes) {
                if ($ca.AttributeType.Name -eq 'BepInDependency' -and $ca.HasConstructorArguments -and $ca.ConstructorArguments.Count -ge 1) {
                    $depGuid = [string]$ca.ConstructorArguments[0].Value
                    if ($depGuid -ieq $script:BlueprinterId) {
                        return [pscustomobject]@{ IsAddon = $true; Confidence = 'high'; Reason = 'DLL declares a Blueprinter dependency' }
                    }
                }
            }
        }

        return [pscustomobject]@{ IsAddon = $false; Confidence = 'high'; Reason = 'Standard BepInEx plugin DLL' }
    } catch {
        return [pscustomobject]@{ IsAddon = $false; Confidence = 'low'; Reason = 'Could not inspect DLL metadata' }
    } finally {
        if ($null -ne $asm) { try { $asm.Dispose() } catch { } }
        if ($null -ne $fs) { try { $fs.Dispose() } catch { } }
    }
}

function Test-ModAssetIsBlueprinterAddon {
    param(
        [Parameter(Mandatory = $true)][string]$AssetPath,
        [string]$AssetFileName = '',
        [string]$GameDir = ''
    )
    $name = if (-not [string]::IsNullOrWhiteSpace($AssetFileName)) { $AssetFileName } else { [System.IO.Path]::GetFileName($AssetPath) }
    $ext = [System.IO.Path]::GetExtension($name).ToLowerInvariant()

    if ($ext -eq '.nobp') {
        return [pscustomobject]@{
            IsAddon    = $true
            Type       = 'addon'
            Confidence = 'high'
            Reason     = 'Downloaded file is a .nobp Blueprinter package'
        }
    }

    if ($ext -eq '.dll') {
        $dllRes = Test-DllIsBlueprinterAddon -DllPath $AssetPath -GameDir $GameDir
        return [pscustomobject]@{
            IsAddon    = [bool]$dllRes.IsAddon
            Type       = if ($dllRes.IsAddon) { 'addon' } else { 'plugin' }
            Confidence = [string]$dllRes.Confidence
            Reason     = [string]$dllRes.Reason
        }
    }

    if ($ext -eq '.zip') {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($AssetPath)
        try {
            $entries = @($zip.Entries | Where-Object { -not [string]::IsNullOrEmpty($_.Name) })
            foreach ($e in $entries) {
                $norm = ($e.FullName -replace '\\', '/').TrimStart('/')
                if ($norm -match '(?i)\.nobp$') {
                    return [pscustomobject]@{
                        IsAddon    = $true
                        Type       = 'addon'
                        Confidence = 'high'
                        Reason     = 'Archive contains a .nobp Blueprinter package'
                    }
                }
            }
            foreach ($e in $entries) {
                $norm = ($e.FullName -replace '\\', '/').TrimStart('/')
                if ($norm -match '(?i)(^|/)(com\.nikkorap\.blueprinter|blueprinter)/addons/') {
                    return [pscustomobject]@{
                        IsAddon    = $true
                        Type       = 'addon'
                        Confidence = 'high'
                        Reason     = 'Archive targets Blueprinter addons folder'
                    }
                }
            }
            # Inspect contained DLLs for embedded .nobp resources or Blueprinter dependency
            $dllEntries = @($entries | Where-Object { $_.Name -match '(?i)\.dll$' -and $_.Name -notmatch '(?i)^blueprinter' })
            foreach ($de in $dllEntries) {
                $tmpDll = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-inspect-{0}.dll" -f [guid]::NewGuid().ToString('N'))
                try {
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($de, $tmpDll, $true)
                    $dllRes = Test-DllIsBlueprinterAddon -DllPath $tmpDll -GameDir $GameDir
                    if ($dllRes.IsAddon) {
                        return [pscustomobject]@{
                            IsAddon    = $true
                            Type       = 'addon'
                            Confidence = 'high'
                            Reason     = [string]$dllRes.Reason
                        }
                    }
                } finally {
                    if (Test-Path -LiteralPath $tmpDll) {
                        Remove-Item -LiteralPath $tmpDll -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            return [pscustomobject]@{
                IsAddon    = $false
                Type       = 'plugin'
                Confidence = 'high'
                Reason     = 'Archive contains standard BepInEx plugin files'
            }
        } finally {
            $zip.Dispose()
        }
    }

    return [pscustomobject]@{
        IsAddon    = $false
        Type       = 'plugin'
        Confidence = 'low'
        Reason     = 'Unrecognized asset extension'
    }
}

function ConvertTo-AssetWildcard {
    param([string]$FileName)
    if ([string]::IsNullOrWhiteSpace($FileName)) { return '' }
    # Replace version numbers like 1.2.3, v0.7.5, 2.2.1.0 (and true prerelease tags only) with *
    # Do NOT swallow flavor suffixes like -nomm, -win, -x64
    $pattern = $FileName -replace '(?i)v?\d+(?:\.\d+){1,3}(?:-(?:alpha|beta|rc|pre|dev|nightly)[A-Za-z0-9.]*)?', '*'
    $pattern = $pattern -replace '\*+', '*'
    return $pattern
}

function Get-AssetRecommendationScore {
    param(
        [Parameter(Mandatory = $true)][string]$AssetName,
        [string]$ModType = 'plugin',
        [string]$ExistingFileName = ''
    )
    $lower = $AssetName.ToLowerInvariant()
    $score = 0

    if ($ExistingFileName) {
        $pat = ConvertTo-AssetWildcard -FileName $ExistingFileName
        if ($pat -and ($AssetName -like $pat)) { $score += 100 }
        $existingExt = [System.IO.Path]::GetExtension($ExistingFileName).ToLowerInvariant()
        if ($existingExt -and [System.IO.Path]::GetExtension($AssetName).ToLowerInvariant() -eq $existingExt) {
            $score += 20
        }
    }

    if ($lower -like '*-nomm.zip' -or $lower -like '*_nomm.zip') { $score += 60 }
    if ($lower -match 'win[-_]?x(86[-_]?64|64)|windows') { $score += 45 }
    if ($ModType -eq 'addon' -and $lower.EndsWith('.nobp')) { $score += 55 }
    if ($lower.EndsWith('.zip')) { $score += 30 }
    elseif ($lower.EndsWith('.nobp')) { $score += 25 }
    elseif ($lower.EndsWith('.dll')) { $score += 20 }

    return $score
}

function Get-CandidateModAssets {
    param(
        [Parameter(Mandatory = $true)]$Assets,
        [string]$ModType = 'plugin',
        [string]$ExistingFileName = ''
    )
    $valid = @()
    foreach ($a in @($Assets | Where-Object { $_ })) {
        $name = [string]$a.name
        $lower = $name.ToLowerInvariant()
        # Exclude non-mod or non-Windows files
        if ($lower -match '\.(pdb|sha256|sha512|md5|txt|md|json|xml|sig|asc|appimage|dmg|deb|rpm|so|dylib)$') { continue }
        if ($lower.EndsWith('.tar.gz') -or $lower.EndsWith('.tgz') -or $lower.EndsWith('.tar.xz')) { continue }
        if ($lower -match '(linux|macos|osx|darwin|android|source|debug|symbols|src)') { continue }
        if (-not ($lower.EndsWith('.zip') -or $lower.EndsWith('.dll') -or $lower.EndsWith('.nobp'))) { continue }

        $score = Get-AssetRecommendationScore -AssetName $name -ModType $ModType -ExistingFileName $ExistingFileName
        $valid += [pscustomobject]@{
            Asset = $a
            Name  = $name
            Size  = [long](Get-ObjectProperty -Object $a -Name 'size' -Default 0)
            Url   = [string]$a.browser_download_url
            Score = $score
        }
    }
    return @($valid | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
}

function Select-ReleaseAsset {
    param(
        [Parameter(Mandatory = $true)]$Assets,
        [string]$ModType = 'plugin',
        [string]$ExistingFileName = '',
        [string]$AssetPattern = '',
        [switch]$Interactive
    )
    $candidates = @(Get-CandidateModAssets -Assets $Assets -ModType $ModType -ExistingFileName $ExistingFileName)
    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{ Selected = $null; Candidates = @(); Ambiguous = $false; DerivedPattern = ''; Error = 'No compatible Windows mod assets (.zip, .dll, .nobp) found.' }
    }

    # 1. Explicit saved assetPattern match
    if (-not [string]::IsNullOrWhiteSpace($AssetPattern)) {
        $matched = @($candidates | Where-Object { $_.Name -like $AssetPattern })
        if ($matched.Count -eq 1) {
            return [pscustomobject]@{ Selected = $matched[0]; Candidates = $candidates; Ambiguous = $false; DerivedPattern = $AssetPattern; Error = $null }
        }
    }

    # 2. Only one valid asset
    if ($candidates.Count -eq 1) {
        return [pscustomobject]@{ Selected = $candidates[0]; Candidates = $candidates; Ambiguous = $false; DerivedPattern = (ConvertTo-AssetWildcard -FileName $candidates[0].Name); Error = $null }
    }

    # 3. Clear pattern match against existing NOMM fileName
    if (-not [string]::IsNullOrWhiteSpace($ExistingFileName)) {
        $existingPat = ConvertTo-AssetWildcard -FileName $ExistingFileName
        if ($existingPat) {
            $matched = @($candidates | Where-Object { $_.Name -like $existingPat })
            if ($matched.Count -eq 1) {
                return [pscustomobject]@{ Selected = $matched[0]; Candidates = $candidates; Ambiguous = $false; DerivedPattern = $existingPat; Error = $null }
            }
        }
    }

    # 4. Ambiguous — multiple valid candidates
    $recommended = $candidates[0]
    if (-not $Interactive) {
        return [pscustomobject]@{
            Selected       = $recommended
            Candidates     = $candidates
            Ambiguous      = $true
            DerivedPattern = (ConvertTo-AssetWildcard -FileName $recommended.Name)
            Error          = $null
        }
    }

    Write-Host ''
    Write-Host 'Multiple compatible release assets found. Please choose one:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        $sizeKb = [Math]::Round($c.Size / 1KB, 1)
        $tag = if ($i -eq 0) { ' [Recommended]' } else { '' }
        $color = if ($i -eq 0) { 'Green' } else { 'White' }
        Write-Host ("  [{0}] {1} ({2} KB){3}" -f ($i + 1), $c.Name, $sizeKb, $tag) -ForegroundColor $color
    }
    Write-Host '  [0] Skip / Cancel' -ForegroundColor DarkGray
    $choice = Read-Host 'Select asset number (Enter for Recommended [1])'
    if ([string]::IsNullOrWhiteSpace($choice)) { $choice = '1' }
    $idx = 0
    if (-not [int]::TryParse($choice, [ref]$idx) -or $idx -lt 0 -or $idx -gt $candidates.Count) {
        return [pscustomobject]@{ Selected = $null; Candidates = $candidates; Ambiguous = $true; DerivedPattern = ''; Error = 'Cancelled by user.' }
    }
    if ($idx -eq 0) {
        return [pscustomobject]@{ Selected = $null; Candidates = $candidates; Ambiguous = $true; DerivedPattern = ''; Error = 'Skipped by user.' }
    }
    $picked = $candidates[$idx - 1]
    return [pscustomobject]@{
        Selected       = $picked
        Candidates     = $candidates
        Ambiguous      = $false
        DerivedPattern = (ConvertTo-AssetWildcard -FileName $picked.Name)
        Error          = $null
    }
}

# ============================================================================
# Backup, Safe Extraction, Installation & Rollback
# ============================================================================
function Copy-ModFolderFiltered {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$DestDir,
        [string]$ModId = '',
        [switch]$SkipExistingCfg,
        [switch]$ContinueOnLocked,
        [System.Collections.Generic.List[string]]$FailedItems = $null
    )
    if (-not (Test-Path -LiteralPath $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $children = @(Get-ChildItem -LiteralPath $SourceDir -Force -ErrorAction SilentlyContinue)
    foreach ($item in $children) {
        if ($item.PSIsContainer) {
            if ($item.Name -ieq 'addons' -and $ModId -ieq $script:BlueprinterId) { continue }
            if ($item.Name -ieq 'maps') { continue }
            Copy-ModFolderFiltered -SourceDir $item.FullName -DestDir (Join-Path $DestDir $item.Name) -ModId $ModId -SkipExistingCfg:$SkipExistingCfg -ContinueOnLocked:$ContinueOnLocked -FailedItems $FailedItems
        } else {
            if ($item.Extension -ieq '.nomapz') { continue }
            $targetFile = Join-Path $DestDir $item.Name
            if ($SkipExistingCfg -and $item.Extension -ieq '.cfg' -and (Test-Path -LiteralPath $targetFile -PathType Leaf)) {
                continue
            }
            if ($ContinueOnLocked) {
                try {
                    Copy-Item -LiteralPath $item.FullName -Destination $targetFile -Force -ErrorAction Stop
                } catch {
                    if ($null -ne $FailedItems -and -not $FailedItems.Contains($item.Name)) { $FailedItems.Add($item.Name) }
                }
            } else {
                Copy-Item -LiteralPath $item.FullName -Destination $targetFile -Force
            }
        }
    }
}

function Remove-NonPreservedItems {
    param(
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [string]$ModId = '',
        [switch]$KeepMetaAndBak,
        [switch]$SingleFileMode,
        [switch]$ContinueOnLocked,
        [System.Collections.Generic.List[string]]$FailedItems = $null
    )
    if (-not (Test-Path -LiteralPath $FolderPath -PathType Container)) { return $false }
    $hasPreserved = $false
    $items = @(Get-ChildItem -LiteralPath $FolderPath -Force -ErrorAction SilentlyContinue)
    foreach ($item in $items) {
        if ($item.PSIsContainer) {
            if ($item.Name -ieq 'addons' -and $ModId -ieq $script:BlueprinterId) { $hasPreserved = $true; continue }
            if ($item.Name -ieq 'maps') { $hasPreserved = $true; continue }
            if ($SingleFileMode) { $hasPreserved = $true; continue }
            $childKept = Remove-NonPreservedItems -FolderPath $item.FullName -ModId $ModId -KeepMetaAndBak:$KeepMetaAndBak -ContinueOnLocked:$ContinueOnLocked -FailedItems $FailedItems
            if ($childKept) {
                $hasPreserved = $true
            } else {
                if ($ContinueOnLocked) {
                    try { Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop } catch {
                        $hasPreserved = $true
                        if ($null -ne $FailedItems -and -not $FailedItems.Contains($item.Name)) { $FailedItems.Add($item.Name) }
                    }
                } else {
                    Remove-Item -LiteralPath $item.FullName -Recurse -Force
                }
            }
        } else {
            if ($KeepMetaAndBak -and ($item.Name -ieq 'meta.json' -or $item.Name -like '*.bak*')) { $hasPreserved = $true; continue }
            if ($item.Extension -ieq '.nomapz' -or $item.Extension -ieq '.cfg') { $hasPreserved = $true; continue }
            if ($SingleFileMode) {
                if ($item.Extension -in @('.dll', '.nobp')) {
                    if ($ContinueOnLocked) {
                        try { Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop } catch {
                            $hasPreserved = $true
                            if ($null -ne $FailedItems -and -not $FailedItems.Contains($item.Name)) { $FailedItems.Add($item.Name) }
                        }
                    } else {
                        Remove-Item -LiteralPath $item.FullName -Force
                    }
                } else {
                    $hasPreserved = $true
                }
            } else {
                if ($ContinueOnLocked) {
                    try { Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop } catch {
                        $hasPreserved = $true
                        if ($null -ne $FailedItems -and -not $FailedItems.Contains($item.Name)) { $FailedItems.Add($item.Name) }
                    }
                } else {
                    Remove-Item -LiteralPath $item.FullName -Force
                }
            }
        }
    }
    return $hasPreserved
}

function Get-BackupBinarySignature {
    param([Parameter(Mandatory = $true)][string]$BackupDir)
    try {
        $rootFull = [System.IO.Path]::GetFullPath($BackupDir).TrimEnd('\', '/')
        $prefixLen = $rootFull.Length + 1
        $bins = @(Get-ChildItem -LiteralPath $BackupDir -Recurse -File -Force -ErrorAction Stop | Where-Object {
            $_.Extension -ieq '.dll' -or $_.Extension -ieq '.nobp'
        })
        if ($bins.Count -eq 0) { return '' }
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($f in ($bins | Sort-Object { [System.IO.Path]::GetFullPath($_.FullName).Substring($prefixLen).ToLowerInvariant() })) {
            $rel = ([System.IO.Path]::GetFullPath($f.FullName).Substring($prefixLen) -replace '\\', '/').ToLowerInvariant()
            $h = Get-Sha256HashString -FilePath $f.FullName
            $parts.Add("$rel=$h")
        }
        return ($parts.ToArray() -join '|')
    } catch {
        return ''
    }
}

function Test-BackupIsOwnBuild {
    param(
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][string]$ModId
    )
    try {
        $metaPath = Join-Path $BackupDir 'meta.json'
        $sidecarPath = "$BackupDir.json"
        $hasMeta = Test-Path -LiteralPath $metaPath -PathType Leaf
        $hasSidecar = Test-Path -LiteralPath $sidecarPath -PathType Leaf
        if (-not $hasMeta -and -not $hasSidecar) {
            return $true
        }

        $recordedVer = ''
        if ($hasMeta) {
            $meta = Read-JsonFile -Path $metaPath
            if ($null -eq $meta) { return $true }
            $metaArt = Get-ObjectProperty -Object $meta -Name 'artifact'
            if ($null -ne $metaArt) {
                $recordedVer = [string](Get-ObjectProperty -Object $metaArt -Name 'version' -Default '')
            }
            if ([string]::IsNullOrWhiteSpace($recordedVer)) {
                $recordedVer = [string](Get-ObjectProperty -Object $meta -Name 'version' -Default '')
            }
        }
        if ([string]::IsNullOrWhiteSpace($recordedVer) -and $hasSidecar) {
            $sidecar = Read-JsonFile -Path $sidecarPath
            if ($null -eq $sidecar) { return $true }
            $recordedVer = [string](Get-ObjectProperty -Object $sidecar -Name 'installedVersion' -Default '')
            if ([string]::IsNullOrWhiteSpace($recordedVer)) {
                $recordedVer = [string](Get-ObjectProperty -Object $sidecar -Name 'installedTag' -Default '')
            }
        }

        $dllMeta = Get-PluginDllMetadata -FolderPath $BackupDir -ModId $ModId
        if ($null -ne $dllMeta) {
            $cb = Test-CustomBuildMismatch -MetaVersion $recordedVer -DllMeta $dllMeta
            if ([bool]$cb.IsCustomBuild) { return $true }
        }
        return $false
    } catch {
        return $true
    }
}

function Backup-ModFolder {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [int]$MaxBackups = 3,
        $GitHubMetadata = $null,
        [string]$ProtectedBackupPath = ''
    )
    if (-not (Test-Path -LiteralPath $FolderPath)) { return $null }
    Ensure-LocalDirs
    $safeId = Get-SafeFileName -Name $ModId
    $modBackupRoot = Join-Path $script:BackupsDir $safeId
    if (-not (Test-Path -LiteralPath $modBackupRoot)) {
        New-Item -ItemType Directory -Path $modBackupRoot -Force | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $dest = Join-Path $modBackupRoot $stamp

    try {
        New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null

        if (Test-Path -LiteralPath $FolderPath -PathType Leaf) {
            $leafName = [System.IO.Path]::GetFileName($FolderPath)
            Copy-Item -LiteralPath $FolderPath -Destination (Join-Path $dest $leafName) -Force -ErrorAction Stop
        } else {
            # Copy everything except Blueprinter's addons\ and large user maps (maps\, *.nomapz)
            Copy-ModFolderFiltered -SourceDir $FolderPath -DestDir $dest -ModId $ModId
        }

        if ($null -ne $GitHubMetadata) {
            $sidecar = [ordered]@{
                installedVersion = [string](Get-ObjectProperty -Object $GitHubMetadata -Name 'installedVersion' -Default '')
                installedTag     = [string](Get-ObjectProperty -Object $GitHubMetadata -Name 'installedTag' -Default '')
                installedAsset   = [string](Get-ObjectProperty -Object $GitHubMetadata -Name 'installedAsset' -Default '')
                downloadUrl      = [string](Get-ObjectProperty -Object $GitHubMetadata -Name 'downloadUrl' -Default '')
            }
            Save-JsonFile -Path "$dest.json" -Object $sidecar -Depth 4
        }
    } catch {
        if (Test-Path -LiteralPath $dest) {
            Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath "$dest.json" -PathType Leaf) {
            Remove-Item -LiteralPath "$dest.json" -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    # Prune old backups only after the new backup is fully written (and remove matching sidecar .json)
    $protectedFull = ''
    if (-not [string]::IsNullOrWhiteSpace($ProtectedBackupPath)) {
        try { $protectedFull = [System.IO.Path]::GetFullPath($ProtectedBackupPath).TrimEnd('\', '/') } catch { $protectedFull = $ProtectedBackupPath.TrimEnd('\', '/') }
    }
    $destFull = [System.IO.Path]::GetFullPath($dest).TrimEnd('\', '/')
    $existing = @(Get-ChildItem -LiteralPath $modBackupRoot -Directory | Sort-Object Name -Descending)
    if ($existing.Count -gt $MaxBackups) {
        $keepSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [void]$keepSet.Add($destFull)
        if ($protectedFull) { [void]$keepSet.Add($protectedFull) }

        $ownBuilds = New-Object System.Collections.Generic.List[object]
        $ordinary = New-Object System.Collections.Generic.List[object]
        foreach ($b in $existing) {
            if (Test-BackupIsOwnBuild -BackupDir $b.FullName -ModId $ModId) {
                $ownBuilds.Add($b)
            } else {
                $ordinary.Add($b)
            }
        }

        $ordKept = 0
        foreach ($b in $ordinary) {
            $bFull = [System.IO.Path]::GetFullPath($b.FullName).TrimEnd('\', '/')
            if ($ordKept -lt $MaxBackups) {
                [void]$keepSet.Add($bFull)
                $ordKept++
            }
        }

        $seenSigs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        $ownKept = 0
        foreach ($b in $ownBuilds) {
            $bFull = [System.IO.Path]::GetFullPath($b.FullName).TrimEnd('\', '/')
            $sig = Get-BackupBinarySignature -BackupDir $b.FullName
            $isMustKeep = ($bFull -ieq $destFull) -or ($protectedFull -and $bFull -ieq $protectedFull)
            if ($isMustKeep) {
                [void]$keepSet.Add($bFull)
                if ($sig) { [void]$seenSigs.Add($sig) }
                $ownKept++
                continue
            }
            if ($sig -and $seenSigs.Contains($sig)) {
                continue
            }
            if ($ownKept -lt $MaxBackups) {
                [void]$keepSet.Add($bFull)
                if ($sig) { [void]$seenSigs.Add($sig) }
                $ownKept++
            }
        }

        foreach ($b in $existing) {
            $bFull = [System.IO.Path]::GetFullPath($b.FullName).TrimEnd('\', '/')
            if ($keepSet.Contains($bFull)) { continue }
            Remove-Item -LiteralPath $b.FullName -Recurse -Force -ErrorAction SilentlyContinue
            $sidecarPath = "$($b.FullName).json"
            if (Test-Path -LiteralPath $sidecarPath -PathType Leaf) {
                Remove-Item -LiteralPath $sidecarPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
    return $dest
}

function Get-UninstalledModBackups {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $NomnomIndex = $null
    )
    $list = New-Object System.Collections.Generic.List[object]
    if (-not $script:BackupsDir -or -not (Test-Path -LiteralPath $script:BackupsDir -PathType Container)) {
        return , ([object[]]$list.ToArray())
    }

    $scanCfg = [pscustomobject]@{
        includeDisabledPlugins = $true
        pinnedMods             = Get-ObjectProperty -Object $Config -Name 'pinnedMods' -Default @()
        modOverrides           = Get-ObjectProperty -Object $Config -Name 'modOverrides' -Default @{}
        githubMods             = Get-ObjectProperty -Object $Config -Name 'githubMods' -Default @()
        maxBackupsPerMod       = Get-ObjectProperty -Object $Config -Name 'maxBackupsPerMod' -Default 3
        nomnomManifestUrl      = Get-ObjectProperty -Object $Config -Name 'nomnomManifestUrl' -Default ''
        autoHandoffToNomm      = [bool](Get-ObjectProperty -Object $Config -Name 'autoHandoffToNomm' -Default $true)
    }
    $installed = Get-InstalledMods -GameDir $GameDir -Config $scanCfg -NomnomIndex $NomnomIndex

    $installedRawIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $installedSafeIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($im in (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods))) {
        if ($null -eq $im) { continue }
        $rawId = [string](Get-ObjectProperty -Object $im -Name 'Id' -Default '')
        if ([string]::IsNullOrWhiteSpace($rawId)) { continue }
        [void]$installedRawIds.Add($rawId)
        [void]$installedSafeIds.Add((Get-SafeFileName -Name $rawId))
    }

    $backupFolders = @(Get-ChildItem -LiteralPath $script:BackupsDir -Directory -ErrorAction SilentlyContinue)
    foreach ($folder in $backupFolders) {
        try {
            if ($installedSafeIds.Contains($folder.Name)) { continue }

            $subDirs = @(Get-ChildItem -LiteralPath $folder.FullName -Directory -ErrorAction SilentlyContinue)
            $validSnaps = New-Object System.Collections.Generic.List[object]
            foreach ($sd in $subDirs) {
                $parsedDt = [datetime]::MinValue
                if ([datetime]::TryParseExact($sd.Name, 'yyyyMMdd-HHmmss-fff', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsedDt)) {
                    $validSnaps.Add([pscustomobject]@{
                        Dir  = $sd
                        Date = $parsedDt
                    })
                }
            }
            if ($validSnaps.Count -eq 0) { continue }

            $sortedSnaps = @($validSnaps.ToArray() | Sort-Object { $_.Dir.Name } -Descending)
            $newest = $sortedSnaps[0]
            $newestDir = $newest.Dir
            $lastBackupIso = $newest.Date.ToString('yyyy-MM-ddTHH:mm:ss.fff', [System.Globalization.CultureInfo]::InvariantCulture)

            $sidecarPath = "$($newestDir.FullName).json"
            $hasSidecar = Test-Path -LiteralPath $sidecarPath -PathType Leaf
            $sidecar = $null
            if ($hasSidecar) {
                $sidecar = Read-JsonFile -Path $sidecarPath
                if ($null -eq $sidecar) {
                    throw "Backup sidecar metadata is empty: $sidecarPath"
                }
            }

            $metaPath = Join-Path $newestDir.FullName 'meta.json'
            $hasMeta = Test-Path -LiteralPath $metaPath -PathType Leaf
            $meta = $null
            if ($hasMeta) {
                $meta = Read-JsonFile -Path $metaPath
                if ($null -eq $meta) {
                    throw "Backup meta.json is empty: $metaPath"
                }
            }

            $modId = $folder.Name
            if ($null -ne $meta) {
                $metaId = [string](Get-ObjectProperty -Object $meta -Name 'id' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($metaId)) {
                    $modId = $metaId.Trim()
                }
            }

            if ($installedRawIds.Contains($modId) -or $installedSafeIds.Contains((Get-SafeFileName -Name $modId))) {
                continue
            }

            $metaArt = if ($null -ne $meta) { Get-ObjectProperty -Object $meta -Name 'artifact' } else { $null }
            $modType = ''
            if ($null -ne $metaArt) {
                $modType = [string](Get-ObjectProperty -Object $metaArt -Name 'type' -Default '')
            }
            if ([string]::IsNullOrWhiteSpace($modType) -and $null -ne $meta) {
                $modType = [string](Get-ObjectProperty -Object $meta -Name 'type' -Default '')
            }
            if ($modType -ieq 'addon') {
                $modType = 'addon'
            } elseif ($modType -ieq 'plugin') {
                $modType = 'plugin'
            } else {
                $hasNobp = $null -ne (Get-ChildItem -LiteralPath $newestDir.FullName -Recurse -File -Filter '*.nobp' -ErrorAction SilentlyContinue | Select-Object -First 1)
                $modType = if ($hasNobp) { 'addon' } else { 'plugin' }
            }

            $source = if ($hasSidecar) { 'GitHub' } elseif ($hasMeta) { 'NOMM' } else { 'Unknown' }

            $version = ''
            if ($null -ne $sidecar) {
                $version = [string](Get-ObjectProperty -Object $sidecar -Name 'installedVersion' -Default '')
                if ([string]::IsNullOrWhiteSpace($version)) {
                    $version = [string](Get-ObjectProperty -Object $sidecar -Name 'installedTag' -Default '')
                }
            }
            if ([string]::IsNullOrWhiteSpace($version) -and $null -ne $metaArt) {
                $version = [string](Get-ObjectProperty -Object $metaArt -Name 'version' -Default '')
            }

            $nomnomRec = $null
            if ($null -ne $NomnomIndex) {
                $byId = Get-ObjectProperty -Object $NomnomIndex -Name 'ById'
                if ($null -ne $byId -and $byId.ContainsKey($modId.ToLowerInvariant())) {
                    $nomnomRec = $byId[$modId.ToLowerInvariant()]
                }
            }

            $displayName = if ($null -ne $nomnomRec -and -not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty -Object $nomnomRec -Name 'DisplayName' -Default ''))) {
                [string]$nomnomRec.DisplayName
            } elseif ($modId -notmatch '\.') {
                ([string]$modId -replace '[-_]+', ' ').Trim()
            } else {
                [string]$modId
            }

            $authorsText = ''
            if ($null -ne $nomnomRec -and @(Get-ObjectProperty -Object $nomnomRec -Name 'Authors' -Default @()).Count -gt 0) {
                $authorsText = (@($nomnomRec.Authors) -join ', ')
            } elseif ($null -ne $sidecar) {
                $scUrl = [string](Get-ObjectProperty -Object $sidecar -Name 'downloadUrl' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($scUrl)) {
                    $gh = ConvertFrom-GitHubUrl -InputUrl $scUrl
                    if ($null -ne $gh -and -not [string]::IsNullOrWhiteSpace($gh.Owner)) {
                        $authorsText = [string]$gh.Owner
                    }
                }
            }

            $list.Add([ordered]@{
                id          = [string]$modId
                displayName = [string]$displayName
                authors     = [string]$authorsText
                type        = [string]$modType
                source      = [string]$source
                version     = [string]$version
                backupCount = [int]$sortedSnaps.Count
                lastBackup  = [string]$lastBackupIso
            })
        } catch {
            Write-AppLog -Message ("Skipping broken backup folder '{0}': {1}" -f $folder.Name, $_.Exception.Message) -Level 'WARN'
            continue
        }
    }

    $ordered = @($list.ToArray() | Sort-Object { $_['lastBackup'] } -Descending)
    return , ([object[]]$ordered)
}

function Assert-FilesUnlocked {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [string]$ModId = '',
        [switch]$SkipPreservedUserData,
        [string]$Action = 'modifying this mod'
    )
    if (-not (Test-Path -LiteralPath $TargetPath)) { return }
    if (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
        try {
            $fs = [System.IO.File]::Open($TargetPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $fs.Dispose()
        } catch {
            $leaf = [System.IO.Path]::GetFileName($TargetPath)
            throw "Cannot complete $Action because '$leaf' is locked by another program. Close any program using it and try again."
        }
        return
    }
    $rootFull = [System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\')
    $prefixLen = $rootFull.Length + 1
    $files = @(Get-ChildItem -LiteralPath $TargetPath -Recurse -File -Force -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        $rel = [System.IO.Path]::GetFullPath($f.FullName).Substring($prefixLen)
        $parts = @($rel -split '[\\/]')
        if ($ModId -ieq $script:BlueprinterId -and $parts.Count -gt 1 -and $parts[0] -ieq 'addons') { continue }
        if ($SkipPreservedUserData) {
            if ($parts.Count -gt 1 -and ($parts[0..($parts.Count - 2)] -contains 'maps')) { continue }
            if ($f.Extension -ieq '.nomapz' -or $f.Extension -ieq '.cfg') { continue }
        }
        try {
            $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $fs.Dispose()
        } catch {
            throw "Cannot complete $Action because '$rel' is locked by another program. Close any program using it and try again."
        }
    }
}

function Restore-ModBackup {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$TargetFolder,
        [switch]$ContinueOnLocked,
        [System.Collections.Generic.List[string]]$FailedItems = $null
    )
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Container)) {
        throw "Backup folder not found: $BackupPath"
    }

    if (-not $ContinueOnLocked) {
        Assert-FilesUnlocked -TargetPath $TargetFolder -ModId $ModId -SkipPreservedUserData -Action 'rollback'
    }

    # Single-file local mod rollback (loose .dll / .nobp)
    if (Test-Path -LiteralPath $TargetFolder -PathType Leaf) {
        $targetLeafName = [System.IO.Path]::GetFileName($TargetFolder)
        $bakItems = @(Get-ChildItem -LiteralPath $BackupPath -Force -ErrorAction SilentlyContinue)
        if ($bakItems.Count -ne 1 -or $bakItems[0].PSIsContainer -or $bakItems[0].Name -ine $targetLeafName) {
            throw "Backup '$BackupPath' must contain exactly one file named '$targetLeafName' to restore this single-file mod."
        }
        $parentDir = Split-Path -Parent $TargetFolder
        $tmpRestore = Join-Path $parentDir (".{0}.restore-{1}.tmp" -f $targetLeafName, [guid]::NewGuid().ToString('N'))
        try {
            Copy-Item -LiteralPath $bakItems[0].FullName -Destination $tmpRestore -Force -ErrorAction Stop
            [System.IO.File]::Replace($tmpRestore, $TargetFolder, [NullString]::Value)
        } catch {
            if (Test-Path -LiteralPath $tmpRestore -PathType Leaf) {
                Remove-Item -LiteralPath $tmpRestore -Force -ErrorAction SilentlyContinue
            }
            throw
        }
        return
    }

    if (-not (Test-Path -LiteralPath $TargetFolder)) {
        New-Item -ItemType Directory -Path $TargetFolder -Force | Out-Null
    }

    # Clean current mod files except Blueprinter addons\, maps\, *.nomapz, and *.cfg
    Remove-NonPreservedItems -FolderPath $TargetFolder -ModId $ModId -ContinueOnLocked:$ContinueOnLocked -FailedItems $FailedItems | Out-Null

    # Restore backup without clobbering existing edited *.cfg or maps\
    Copy-ModFolderFiltered -SourceDir $BackupPath -DestDir $TargetFolder -ModId $ModId -SkipExistingCfg -ContinueOnLocked:$ContinueOnLocked -FailedItems $FailedItems
}

function Invoke-ModRollback {
    param(
        [Parameter(Mandatory = $true)]$Mod,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)]$Config,
        [string]$GameDir = '',
        [switch]$SkipProcessCheck
    )
    Assert-GameNotRunning -Action 'rolling back mods' -SkipProcessCheck:$SkipProcessCheck
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Container)) {
        throw "Backup folder not found: $BackupPath"
    }
    Assert-FilesUnlocked -TargetPath $Mod.FolderPath -ModId $Mod.Id -SkipPreservedUserData -Action 'rollback'

    $modSource = [string](Get-ObjectProperty -Object $Mod -Name 'Source' -Default '')
    $ghEntry = $null
    if ($modSource -eq 'GitHub') {
        $ghEntry = @($Config.githubMods | Where-Object { $_ -and $_.name -ieq $Mod.Id }) | Select-Object -First 1
        if ($null -eq $ghEntry) {
            $ghEntry = Get-ObjectProperty -Object $Mod -Name 'ConfigEntry' -Default $null
        }
    }

    $maxBaks = [int](Get-ObjectProperty -Object $Config -Name 'maxBackupsPerMod' -Default 3)
    $wasLeaf = Test-Path -LiteralPath $Mod.FolderPath -PathType Leaf
    $savedBackupPath = [string](Backup-ModFolder -ModId $Mod.Id -FolderPath $Mod.FolderPath -MaxBackups $maxBaks -GitHubMetadata $ghEntry -ProtectedBackupPath $BackupPath)
    if ([string]::IsNullOrWhiteSpace($savedBackupPath)) {
        throw "Could not back up the current version of '$($Mod.Id)' before rollback. Nothing was changed."
    }
    $savedBackupName = [System.IO.Path]::GetFileName($savedBackupPath)

    try {
        Restore-ModBackup -ModId $Mod.Id -BackupPath $BackupPath -TargetFolder $Mod.FolderPath
    } catch {
        $origErr = $_.Exception.Message
        $recoverErr = ''
        try {
            if ($wasLeaf -and -not (Test-Path -LiteralPath $Mod.FolderPath -PathType Leaf)) {
                $leafFile = Join-Path $savedBackupPath ([System.IO.Path]::GetFileName($Mod.FolderPath))
                if (Test-Path -LiteralPath $leafFile -PathType Leaf) {
                    Copy-Item -LiteralPath $leafFile -Destination $Mod.FolderPath -Force -ErrorAction Stop
                }
            } else {
                $recoverFailed = New-Object System.Collections.Generic.List[string]
                Restore-ModBackup -ModId $Mod.Id -BackupPath $savedBackupPath -TargetFolder $Mod.FolderPath -ContinueOnLocked -FailedItems $recoverFailed
                if ($recoverFailed.Count -gt 0) {
                    $recoverErr = " Could not restore locked item(s): $($recoverFailed -join ', ')."
                }
            }
        } catch {
            $recoverErr = " Automatic recovery also hit an error: $($_.Exception.Message)"
        }
        throw "Rollback of '$($Mod.Id)' failed: $origErr Your previous version was saved at '$savedBackupPath' and put back.$recoverErr"
    }

    $warning = ''
    if ($modSource -eq 'GitHub') {
        if ($null -ne $ghEntry) {
            $sidecarPath = "$BackupPath.json"
            $sidecar = if (Test-Path -LiteralPath $sidecarPath -PathType Leaf) { Read-JsonFile -Path $sidecarPath } else { $null }
            if ($null -ne $sidecar) {
                $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedVersion' -Value ([string](Get-ObjectProperty -Object $sidecar -Name 'installedVersion' -Default '')) -Force
                $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedTag' -Value ([string](Get-ObjectProperty -Object $sidecar -Name 'installedTag' -Default '')) -Force
                $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedAsset' -Value ([string](Get-ObjectProperty -Object $sidecar -Name 'installedAsset' -Default '')) -Force
                $ghEntry | Add-Member -MemberType NoteProperty -Name 'downloadUrl' -Value ([string](Get-ObjectProperty -Object $sidecar -Name 'downloadUrl' -Default '')) -Force
                Save-Config -Config $Config
            } else {
                $dllMeta = Get-PluginDllMetadata -FolderPath $Mod.FolderPath -ModId $Mod.Id -GameDir $GameDir
                if ($null -ne $dllMeta -and -not [string]::IsNullOrWhiteSpace($dllMeta.PluginVersion)) {
                    $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedVersion' -Value ([string]$dllMeta.PluginVersion) -Force
                    $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedTag' -Value '' -Force
                    $ghEntry | Add-Member -MemberType NoteProperty -Name 'installedAsset' -Value '' -Force
                    $ghEntry | Add-Member -MemberType NoteProperty -Name 'downloadUrl' -Value '' -Force
                    Save-Config -Config $Config
                } else {
                    $warning = "Restored files for '$($Mod.Id)', but its version is unknown (older backup without metadata and no readable plugin DLL). Config entry was left unchanged."
                }
            }
        }
    }

    $keptMapsRes = $null
    if (Test-Path -LiteralPath $Mod.FolderPath -PathType Container) {
        $keptMapsRes = Restore-KeptMaps -ModId $Mod.Id -TargetFolder $Mod.FolderPath
        if ($null -ne $keptMapsRes -and -not [string]::IsNullOrWhiteSpace($keptMapsRes.Warning)) {
            $warning = if ([string]::IsNullOrWhiteSpace($warning)) { $keptMapsRes.Warning } else { "$warning $($keptMapsRes.Warning)" }
        }
    }

    return [pscustomobject]@{
        Id              = $Mod.Id
        Warning         = $warning
        KeptMaps        = $keptMapsRes
        SavedBackupPath = $savedBackupPath
        SavedBackupName = $savedBackupName
    }
}

function Clear-ModPayload {
    param(
        [Parameter(Mandatory = $true)][string]$TargetFolder,
        [string]$ModId = '',
        [switch]$SingleFileMode
    )
    if (-not (Test-Path -LiteralPath $TargetFolder)) { return }
    Remove-NonPreservedItems -FolderPath $TargetFolder -ModId $ModId -KeepMetaAndBak -SingleFileMode:$SingleFileMode | Out-Null
}

function Install-ModAsset {
    param(
        [Parameter(Mandatory = $true)][string]$AssetPath,
        [Parameter(Mandatory = $true)][string]$AssetFileName,
        [Parameter(Mandatory = $true)][string]$TargetFolder,
        [string]$ModId = '',
        [string]$BackupPath = '',
        [System.Collections.Generic.List[string]]$Notices = $null
    )
    if (-not (Test-Path -LiteralPath $TargetFolder)) {
        New-Item -ItemType Directory -Path $TargetFolder -Force | Out-Null
    }
    $hash = Get-Sha256HashString -FilePath $AssetPath
    $ext = [System.IO.Path]::GetExtension($AssetFileName).ToLowerInvariant()

    if ($ext -in @('.dll', '.nobp')) {
        $cleared = $false
        try {
            $cleared = $true
            Clear-ModPayload -TargetFolder $TargetFolder -ModId $ModId -SingleFileMode
            Copy-Item -LiteralPath $AssetPath -Destination (Join-Path $TargetFolder $AssetFileName) -Force
            return $hash
        } catch {
            $origErr = $_.Exception.Message
            if ($cleared -and -not [string]::IsNullOrWhiteSpace($BackupPath) -and (Test-Path -LiteralPath $BackupPath -PathType Container)) {
                $restoreFailed = New-Object System.Collections.Generic.List[string]
                try { Restore-ModBackup -ModId $ModId -BackupPath $BackupPath -TargetFolder $TargetFolder -ContinueOnLocked -FailedItems $restoreFailed } catch { }
                if ($restoreFailed.Count -gt 0) {
                    $failedStr = ($restoreFailed -join ', ')
                    if ($null -ne $Notices) { $Notices.Add("Could not restore locked item(s): $failedStr") }
                    throw "$origErr (Previous version restored except locked item(s): $failedStr)"
                }
            }
            throw
        }
    }

    if ($ext -eq '.zip') {
        $existingUsesNestedBepInEx = Test-Path -LiteralPath (Join-Path $TargetFolder 'BepInEx') -PathType Container
        $zip = [System.IO.Compression.ZipFile]::OpenRead($AssetPath)
        $cleared = $false
        try {
            $fileEntries = @($zip.Entries | Where-Object { -not [string]::IsNullOrEmpty($_.Name) })
            $normalized = @()
            foreach ($e in $fileEntries) {
                $norm = ($e.FullName -replace '\\', '/').TrimStart('/')
                if ($norm -match '\.\./') { continue } # Zip-slip guard
                $normalized += [pscustomobject]@{ Entry = $e; NormPath = $norm }
            }

            # Detect redundant BepInEx/plugins/ or Blueprinter addons/ prefix
            $stripPrefix = ''
            $hybridStripMode = $false
            $addonPrefixRegex = '(?i)^BepInEx/plugins/(?:com\.nikkorap\.blueprinter|blueprinter)/addons/'
            if (-not $existingUsesNestedBepInEx) {
                $allUnderBepPlugins = ($normalized.Count -gt 0) -and (@($normalized | Where-Object { $_.NormPath -notmatch '(?i)^BepInEx/plugins/' }).Count -eq 0)
                if ($allUnderBepPlugins) {
                    $underAddonCount = @($normalized | Where-Object { $_.NormPath -match $addonPrefixRegex }).Count
                    if ($ModId -ine $script:BlueprinterId -and $underAddonCount -eq $normalized.Count) {
                        $afterAddons = @($normalized | ForEach-Object { $_.NormPath -replace $addonPrefixRegex, '' })
                        $addonTopDirs = @($afterAddons | Where-Object { $_ -match '/' } | ForEach-Object { ($_ -split '/', 2)[0] } | Sort-Object -Unique)
                        $addonRootFiles = @($afterAddons | Where-Object { $_ -notmatch '/' })
                        $firstAddonMatch = [regex]::Match($normalized[0].NormPath, $addonPrefixRegex)
                        $baseAddonPrefix = if ($firstAddonMatch.Success) { $firstAddonMatch.Value } else { '' }
                        if ($addonTopDirs.Count -eq 1 -and $addonRootFiles.Count -eq 0 -and $baseAddonPrefix) {
                            $stripPrefix = "$baseAddonPrefix$($addonTopDirs[0])/"
                        } else {
                            $stripPrefix = $baseAddonPrefix
                        }
                    } elseif ($ModId -ine $script:BlueprinterId -and $underAddonCount -gt 0) {
                        # Hybrid archive (e.g. .nobp in Blueprinter addons/ + companion .dll in BepInEx/plugins/)
                        $hybridStripMode = $true
                    } else {
                        $afterPlugins = @($normalized | ForEach-Object { $_.NormPath -replace '(?i)^BepInEx/plugins/', '' })
                        $topDirs = @($afterPlugins | Where-Object { $_ -match '/' } | ForEach-Object { ($_ -split '/', 2)[0] } | Sort-Object -Unique)
                        $rootFiles = @($afterPlugins | Where-Object { $_ -notmatch '/' })
                        if ($topDirs.Count -eq 1 -and $rootFiles.Count -eq 0) {
                            $stripPrefix = "BepInEx/plugins/$($topDirs[0])/"
                        } else {
                            $stripPrefix = 'BepInEx/plugins/'
                        }
                    }
                }
            }

            $cleared = $true
            Clear-ModPayload -TargetFolder $TargetFolder -ModId $ModId
            foreach ($item in $normalized) {
                $rel = $item.NormPath
                if ($hybridStripMode) {
                    if ($rel -match $addonPrefixRegex) {
                        $rel = $rel -replace $addonPrefixRegex, ''
                    } elseif ($rel -match '(?i)^BepInEx/plugins/') {
                        $rel = $rel -replace '(?i)^BepInEx/plugins/', ''
                    }
                } elseif ($stripPrefix -and $rel.ToLowerInvariant().StartsWith($stripPrefix.ToLowerInvariant())) {
                    $rel = $rel.Substring($stripPrefix.Length)
                }
                if ([string]::IsNullOrWhiteSpace($rel)) { continue }
                # Never overwrite meta.json from inside a zip
                if ($rel -ieq 'meta.json') { continue }
                # Protect Blueprinter addons\ from zip contents
                if ($ModId -ieq $script:BlueprinterId -and $rel -match '(?i)^addons/') { continue }

                $destPath = Join-Path $TargetFolder ($rel -replace '/', '\')
                $fullDest = [System.IO.Path]::GetFullPath($destPath)
                $fullRoot = [System.IO.Path]::GetFullPath($TargetFolder)
                if (-not $fullDest.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
                # Never overwrite existing user map files
                if ([System.IO.Path]::GetExtension($destPath) -ieq '.nomapz' -and (Test-Path -LiteralPath $destPath -PathType Leaf)) {
                    continue
                }
                # Preserve existing *.cfg; if package has a different cfg, save beside it as <name>.cfg.new
                if ([System.IO.Path]::GetExtension($destPath) -ieq '.cfg' -and (Test-Path -LiteralPath $destPath -PathType Leaf)) {
                    $tmpCfg = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-cfg-" + [guid]::NewGuid().ToString('N') + '.cfg')
                    try {
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $tmpCfg, $true)
                        $oldHash = Get-Sha256HashString -FilePath $destPath
                        $newHash = Get-Sha256HashString -FilePath $tmpCfg
                        if ($oldHash -ne $newHash) {
                            $newCfgPath = "$destPath.new"
                            Copy-Item -LiteralPath $tmpCfg -Destination $newCfgPath -Force
                            $msg = "Preserved existing '$rel'; saved new package config as '$rel.new'."
                            if ($null -ne $Notices) { $Notices.Add($msg) }
                        }
                    } finally {
                        if (Test-Path -LiteralPath $tmpCfg) { Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue }
                    }
                    continue
                }
                $destParent = Split-Path -Parent $destPath
                if (-not (Test-Path -LiteralPath $destParent)) {
                    New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $destPath, $true)
            }
        } catch {
            $origErr = $_.Exception.Message
            if ($cleared -and -not [string]::IsNullOrWhiteSpace($BackupPath) -and (Test-Path -LiteralPath $BackupPath -PathType Container)) {
                $restoreFailed = New-Object System.Collections.Generic.List[string]
                try { Restore-ModBackup -ModId $ModId -BackupPath $BackupPath -TargetFolder $TargetFolder -ContinueOnLocked -FailedItems $restoreFailed } catch { }
                if ($restoreFailed.Count -gt 0) {
                    $failedStr = ($restoreFailed -join ', ')
                    if ($null -ne $Notices) { $Notices.Add("Could not restore locked item(s): $failedStr") }
                    throw "$origErr (Previous version restored except locked item(s): $failedStr)"
                }
            }
            throw
        } finally {
            $zip.Dispose()
        }
        return $hash
    }

    throw "Unsupported mod asset extension: $ext"
}

function ConvertTo-NommMetaJson {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$FileName = $null,
        [Parameter(Mandatory = $true)][string]$Version,
        [string]$Category = 'release',
        [string]$Type = 'plugin',
        $GameVersion = $null,
        [string]$DownloadUrl = $null,
        $Hash = $null,
        $Extends = $null,
        $Dependencies = @(),
        $Incompatibilities = @()
    )
    $deps = @($Dependencies | Where-Object { $_ })
    $incomp = @($Incompatibilities | Where-Object { $_ })
    # Use a case-sensitive dictionary so both "downloadUrl" and "downloadURL" can coexist in PS 5.1
    $art = New-Object 'System.Collections.Specialized.OrderedDictionary' ([System.StringComparer]::Ordinal)
    $art['fileName'] = $FileName
    $art['version'] = $Version
    $art['category'] = $Category
    $art['type'] = $Type
    $art['gameVersion'] = $GameVersion
    $art['downloadUrl'] = $DownloadUrl
    $art['downloadURL'] = $null
    $art['hash'] = $Hash
    $art['extends'] = $Extends
    $art['dependencies'] = @($deps)
    $art['incompatibilities'] = @($incomp)
    $meta = New-Object 'System.Collections.Specialized.OrderedDictionary' ([System.StringComparer]::Ordinal)
    $meta['id'] = $Id
    $meta['artifact'] = $art
    return ($meta | ConvertTo-Json -Depth 10 -Compress)
}

function Update-ModMetaJson {
    param(
        [Parameter(Mandatory = $true)][string]$MetaPath,
        [Parameter(Mandatory = $true)]$ExistingMeta,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][string]$FileName,
        [Parameter(Mandatory = $true)][string]$DownloadUrl,
        [Parameter(Mandatory = $true)][string]$Hash,
        [bool]$IsPreRelease = $false
    )
    $art = Get-ObjectProperty -Object $ExistingMeta -Name 'artifact'
    $json = ConvertTo-NommMetaJson `
        -Id ([string](Get-ObjectProperty -Object $ExistingMeta -Name 'id')) `
        -FileName $FileName `
        -Version $Version `
        -Category $(if ($IsPreRelease) { 'preRelease' } else { 'release' }) `
        -Type (Get-ObjectProperty -Object $art -Name 'type' -Default 'plugin') `
        -GameVersion (Get-ObjectProperty -Object $art -Name 'gameVersion' -Default $null) `
        -DownloadUrl $DownloadUrl `
        -Hash $Hash `
        -Extends (Get-ObjectProperty -Object $art -Name 'extends' -Default $null) `
        -Dependencies (Get-ObjectProperty -Object $art -Name 'dependencies' -Default @()) `
        -Incompatibilities (Get-ObjectProperty -Object $art -Name 'incompatibilities' -Default @())
    Write-Utf8NoBom -Path $MetaPath -Content $json
}

function Invoke-NommHandoff {
    param(
        [Parameter(Mandatory = $true)]$GitHubMod,
        [Parameter(Mandatory = $true)]$NomnomRecord,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        [int]$MaxBackups = 3,
        [string]$DownloadOverridePath = '',
        [switch]$SkipProcessCheck
    )
    Assert-GameNotRunning -Action 'migrating mods' -SkipProcessCheck:$SkipProcessCheck
    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $disabledDir = Join-Path $GameDir 'BepInEx\disabledPlugins'
    $isAddon = ($NomnomRecord.Type -eq 'addon') -or ($null -ne $NomnomRecord.Extends -and $NomnomRecord.Extends.id -ieq $script:BlueprinterId)
    $isDisabled = ([string](Get-ObjectProperty -Object $GitHubMod -Name 'Location' -Default '') -eq 'disabled')

    $targetRoot = if ($isDisabled) { $disabledDir } elseif ($isAddon) { $addonsDir } else { $pluginsDir }
    $targetFolder = Join-Path $targetRoot $NomnomRecord.Id

    # Block if official ID is already installed in the opposite state (enabled vs disabled)
    if ($isDisabled) {
        $otherEnabledPlugin = Join-Path $pluginsDir $NomnomRecord.Id
        $otherEnabledAddon = Join-Path $addonsDir $NomnomRecord.Id
        if ((Test-Path -LiteralPath $otherEnabledPlugin) -or (Test-Path -LiteralPath $otherEnabledAddon)) {
            throw "Cannot migrate '$($GitHubMod.Id)' to '$($NomnomRecord.Id)': '$($NomnomRecord.Id)' is already installed and enabled. Remove one copy first."
        }
    } else {
        $otherDisabled = Join-Path $disabledDir $NomnomRecord.Id
        if (Test-Path -LiteralPath $otherDisabled) {
            throw "Cannot migrate '$($GitHubMod.Id)' to '$($NomnomRecord.Id)': '$($NomnomRecord.Id)' is already installed but disabled. Remove one copy first."
        }
    }

    $nomnomArt = if ($GitHubMod.IncludePrereleases -and $null -ne $NomnomRecord.LatestAny) {
        $NomnomRecord.LatestAny
    } elseif ($null -ne $NomnomRecord.LatestStable) {
        $NomnomRecord.LatestStable
    } else {
        $NomnomRecord.LatestAny
    }

    $nomnomVer = if ($null -ne $nomnomArt) { [string]$nomnomArt.version } else { '0.0.0' }
    $installedVer = [string]$GitHubMod.Version
    $cmp = Compare-ModVersion -VersionA $nomnomVer -VersionB $installedVer
    $needsUpgrade = ($cmp -gt 0 -and $null -ne $nomnomArt)

    $finalVersion = $installedVer
    $finalFileName = [string]$GitHubMod.FileName
    $finalUrl = [string]$GitHubMod.DownloadUrl
    $finalHash = $null
    $finalCategory = $GitHubMod.Category
    $upgraded = $false

    $tmpFile = ''
    $cleanupTmp = $false
    $artFileName = ''
    $artUrl = ''
    $origTargetCfgStage = ''

    try {
        # 1. Download and verify BEFORE touching any installed folder or backup
        if ($needsUpgrade) {
            $tmpFile = $DownloadOverridePath
            $artFileName = [string](Get-ObjectProperty -Object $nomnomArt -Name 'fileName' -Default '')
            $artUrl = [string](Get-ObjectProperty -Object $nomnomArt -Name 'downloadUrl' -Default '')
            if ([string]::IsNullOrWhiteSpace($artFileName) -and $artUrl) {
                $artFileName = [System.IO.Path]::GetFileName(([System.Uri]$artUrl).AbsolutePath)
            }
            if ([string]::IsNullOrWhiteSpace($tmpFile)) {
                $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $artFileName)
                $cleanupTmp = $true
                $artHash = [string](Get-ObjectProperty -Object $nomnomArt -Name 'hash' -Default '')
                Invoke-DownloadFile -Url $artUrl -DestinationPath $tmpFile -ExpectedSha256 $artHash
            }
        }

        # 2. Check game closed and files unlocked before backing up or moving
        Assert-GameNotRunning -Action 'migrating mods' -SkipProcessCheck:$SkipProcessCheck
        $isDifferentFolder = ($GitHubMod.FolderPath -ine $targetFolder)
        $targetExistedBefore = Test-Path -LiteralPath $targetFolder
        if (Test-Path -LiteralPath $GitHubMod.FolderPath) {
            Assert-FilesUnlocked -TargetPath $GitHubMod.FolderPath -ModId $GitHubMod.Id -Action 'migrating this mod'
        }
        if ($isDifferentFolder -and $targetExistedBefore) {
            Assert-GameNotRunning -Action 'overwriting an installed mod' -SkipProcessCheck:$SkipProcessCheck
            Assert-FilesUnlocked -TargetPath $targetFolder -ModId $NomnomRecord.Id -SkipPreservedUserData -Action 'migrating this mod'
        }

        # 3. Back up GitHub folder AND any existing official target folder
        $handoffBackup = ''
        if (Test-Path -LiteralPath $GitHubMod.FolderPath) {
            $handoffBackup = [string](Backup-ModFolder -ModId $GitHubMod.Id -FolderPath $GitHubMod.FolderPath -MaxBackups $MaxBackups -GitHubMetadata (Get-ObjectProperty -Object $GitHubMod -Name 'ConfigEntry' -Default $null))
            if ([string]::IsNullOrWhiteSpace($handoffBackup)) {
                throw "Failed to create backup before migrating '$($GitHubMod.Id)'."
            }
        }
        $targetBackup = ''
        if ($isDifferentFolder -and $targetExistedBefore) {
            $targetBackup = [string](Backup-ModFolder -ModId $NomnomRecord.Id -FolderPath $targetFolder -MaxBackups $MaxBackups)
            if ([string]::IsNullOrWhiteSpace($targetBackup)) {
                throw "Failed to create backup of existing '$($NomnomRecord.Id)' folder before migrating."
            }
        }

        $isMerge = $isDifferentFolder -and $targetExistedBefore
        $isSimpleMove = $isDifferentFolder -and (-not $targetExistedBefore)
        $movedSimple = $false

        $origTargetFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $origTargetDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        if ($isMerge) {
            $tRootFull = [System.IO.Path]::GetFullPath($targetFolder).TrimEnd('\', '/')
            $tPrefixLen = $tRootFull.Length + 1
            foreach ($d in @(Get-ChildItem -LiteralPath $targetFolder -Recurse -Directory -Force -ErrorAction SilentlyContinue)) {
                [void]$origTargetDirs.Add([System.IO.Path]::GetFullPath($d.FullName).Substring($tPrefixLen))
            }
            $origTargetCfgStage = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-handoff-cfg-" + [guid]::NewGuid().ToString('N'))
            foreach ($f in @(Get-ChildItem -LiteralPath $targetFolder -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                $rel = [System.IO.Path]::GetFullPath($f.FullName).Substring($tPrefixLen)
                [void]$origTargetFiles.Add($rel)
                if ($f.Extension -ieq '.cfg') {
                    $cfgDest = Join-Path $origTargetCfgStage $rel
                    $cfgParent = Split-Path -Parent $cfgDest
                    if (-not (Test-Path -LiteralPath $cfgParent)) { New-Item -ItemType Directory -Path $cfgParent -Force | Out-Null }
                    Copy-Item -LiteralPath $f.FullName -Destination $cfgDest -Force
                }
            }
        }

        # 4. Move/merge, install, write meta.json; roll back both folders completely on any failure
        try {
            if ($isSimpleMove) {
                if (-not (Test-Path -LiteralPath $targetRoot)) {
                    New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
                }
                if (Test-Path -LiteralPath $GitHubMod.FolderPath) {
                    Move-Item -LiteralPath $GitHubMod.FolderPath -Destination $targetFolder -Force
                    $movedSimple = $true
                } else {
                    New-Item -ItemType Directory -Path $targetFolder -Force | Out-Null
                }
            } elseif ($isMerge) {
                $srcRootFull = [System.IO.Path]::GetFullPath($GitHubMod.FolderPath).TrimEnd('\', '/')
                $srcPrefixLen = $srcRootFull.Length + 1
                foreach ($sf in @(Get-ChildItem -LiteralPath $GitHubMod.FolderPath -Recurse -File -Force -ErrorAction Stop)) {
                    $rel = [System.IO.Path]::GetFullPath($sf.FullName).Substring($srcPrefixLen)
                    $destFile = Join-Path $targetFolder $rel
                    $destParent = Split-Path -Parent $destFile
                    if (-not (Test-Path -LiteralPath $destParent -PathType Container)) {
                        New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                    }
                    $parts = @($rel -split '[\\/]')
                    $isMapFile = ($sf.Extension -ieq '.nomapz') -or ($parts.Count -gt 1 -and ($parts[0..($parts.Count - 2)] -contains 'maps'))
                    if ($isMapFile -and (Test-Path -LiteralPath $destFile -PathType Leaf)) {
                        $srcHash = Get-Sha256HashString -FilePath $sf.FullName
                        $dstHash = Get-Sha256HashString -FilePath $destFile
                        if ($srcHash -ieq $dstHash) {
                            continue
                        }
                        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($sf.Name)
                        $ext = $sf.Extension
                        $n = 1
                        $altDest = Join-Path $destParent ("{0}-{1}{2}" -f $baseName, $n, $ext)
                        while (Test-Path -LiteralPath $altDest) {
                            $n++
                            $altDest = Join-Path $destParent ("{0}-{1}{2}" -f $baseName, $n, $ext)
                        }
                        Copy-Item -LiteralPath $sf.FullName -Destination $altDest -Force
                    } else {
                        Copy-Item -LiteralPath $sf.FullName -Destination $destFile -Force
                    }
                }
            }

            if ($needsUpgrade) {
                $backupForInstall = if ($isMerge) { $targetBackup } else { $handoffBackup }
                $finalHash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $artFileName -TargetFolder $targetFolder -ModId $NomnomRecord.Id -BackupPath $backupForInstall
                $finalVersion = $nomnomVer
                $finalFileName = $artFileName
                $finalUrl = $artUrl
                $finalCategory = [string](Get-ObjectProperty -Object $nomnomArt -Name 'category' -Default 'release')
                $upgraded = $true
            } else {
                if ($finalFileName) {
                    $candidateFile = Join-Path $targetFolder $finalFileName
                    if (Test-Path -LiteralPath $candidateFile -PathType Leaf) {
                        $finalHash = Get-Sha256HashString -FilePath $candidateFile
                    }
                }
            }

            $deps = if ($null -ne $nomnomArt) { @(Get-ObjectProperty -Object $nomnomArt -Name 'dependencies' -Default @() | Where-Object { $_ }) } else { @() }
            $incomp = if ($null -ne $nomnomArt) { @(Get-ObjectProperty -Object $nomnomArt -Name 'incompatibilities' -Default @() | Where-Object { $_ }) } else { @() }
            $metaJson = ConvertTo-NommMetaJson `
                -Id $NomnomRecord.Id `
                -FileName $finalFileName `
                -Version $finalVersion `
                -Category $(if (Test-IsPreReleaseCategory -Category $finalCategory) { 'preRelease' } else { 'release' }) `
                -Type $(if ($isAddon) { 'addon' } else { 'plugin' }) `
                -GameVersion $(if ($null -ne $nomnomArt) { Get-ObjectProperty -Object $nomnomArt -Name 'gameVersion' } else { $null }) `
                -DownloadUrl $finalUrl `
                -Hash $finalHash `
                -Extends $NomnomRecord.Extends `
                -Dependencies $deps `
                -Incompatibilities $incomp
            $metaPath = Join-Path $targetFolder 'meta.json'
            Write-Utf8NoBom -Path $metaPath -Content $metaJson

            # For merge, delete the old GitHub folder ONLY after everything else has succeeded
            if ($isMerge -and (Test-Path -LiteralPath $GitHubMod.FolderPath)) {
                Remove-Item -LiteralPath $GitHubMod.FolderPath -Recurse -Force
            }
        } catch {
            try {
                if ($isSimpleMove -and $movedSimple) {
                    if (-not [string]::IsNullOrWhiteSpace($handoffBackup) -and (Test-Path -LiteralPath $handoffBackup -PathType Container) -and (Test-Path -LiteralPath $targetFolder -PathType Container)) {
                        Restore-ModBackup -ModId $GitHubMod.Id -BackupPath $handoffBackup -TargetFolder $targetFolder -ContinueOnLocked
                    }
                    if ((Test-Path -LiteralPath $targetFolder) -and -not (Test-Path -LiteralPath $GitHubMod.FolderPath)) {
                        Move-Item -LiteralPath $targetFolder -Destination $GitHubMod.FolderPath -Force
                    }
                } elseif ($isMerge) {
                    if (-not [string]::IsNullOrWhiteSpace($targetBackup) -and (Test-Path -LiteralPath $targetBackup -PathType Container)) {
                        Restore-ModBackup -ModId $NomnomRecord.Id -BackupPath $targetBackup -TargetFolder $targetFolder -ContinueOnLocked
                    }
                    $tRootFull = [System.IO.Path]::GetFullPath($targetFolder).TrimEnd('\', '/')
                    $tPrefixLen = $tRootFull.Length + 1
                    foreach ($f in @(Get-ChildItem -LiteralPath $targetFolder -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                        $rel = [System.IO.Path]::GetFullPath($f.FullName).Substring($tPrefixLen)
                        if (-not $origTargetFiles.Contains($rel)) {
                            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
                        }
                    }
                    foreach ($d in @(Get-ChildItem -LiteralPath $targetFolder -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
                        $rel = [System.IO.Path]::GetFullPath($d.FullName).Substring($tPrefixLen)
                        if (-not $origTargetDirs.Contains($rel) -and @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                            Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($origTargetCfgStage) -and (Test-Path -LiteralPath $origTargetCfgStage -PathType Container)) {
                        $cfgRootFull = [System.IO.Path]::GetFullPath($origTargetCfgStage).TrimEnd('\', '/')
                        $cfgPrefixLen = $cfgRootFull.Length + 1
                        foreach ($cf in @(Get-ChildItem -LiteralPath $origTargetCfgStage -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                            $rel = [System.IO.Path]::GetFullPath($cf.FullName).Substring($cfgPrefixLen)
                            $destCfg = Join-Path $targetFolder $rel
                            $destParent = Split-Path -Parent $destCfg
                            if (-not (Test-Path -LiteralPath $destParent)) { New-Item -ItemType Directory -Path $destParent -Force | Out-Null }
                            Copy-Item -LiteralPath $cf.FullName -Destination $destCfg -Force -ErrorAction SilentlyContinue
                        }
                    }
                } elseif (-not [string]::IsNullOrWhiteSpace($handoffBackup) -and (Test-Path -LiteralPath $handoffBackup -PathType Container)) {
                    Restore-ModBackup -ModId $GitHubMod.Id -BackupPath $handoffBackup -TargetFolder $targetFolder -ContinueOnLocked
                }
            } catch { }
            throw
        }

        # 5. Very last step: remove from githubMods and save config
        $Config.githubMods = @($Config.githubMods | Where-Object { $_.repo -ine $GitHubMod.RepoKey -and $_.name -ine $GitHubMod.Id })
        Save-Config -Config $Config

        return [pscustomobject]@{
            NommId       = $NomnomRecord.Id
            TargetFolder = $targetFolder
            Version      = $finalVersion
            Upgraded     = $upgraded
            KeptDisabled = $isDisabled
        }
    } finally {
        if ($cleanupTmp -and -not [string]::IsNullOrWhiteSpace($tmpFile) -and (Test-Path -LiteralPath $tmpFile)) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
        if (-not [string]::IsNullOrWhiteSpace($origTargetCfgStage) -and (Test-Path -LiteralPath $origTargetCfgStage)) {
            Remove-Item -LiteralPath $origTargetCfgStage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# Portable Zip Export
# ============================================================================
function Export-PortableZip {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$DestinationZip,
        [bool]$IncludeGitHubModList = $false,
        [bool]$IncludeGitHubToken = $false
    )
    $tempStage = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-export-" + [guid]::NewGuid().ToString('N'))
    $pkgDir = Join-Path $tempStage 'Erans-Nuclear-Manager'
    New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null

    try {
        foreach ($fname in @("Eran's Nuclear Manager.bat", 'nomm_gh_updater.ps1', 'nomm_compat_scanner.ps1', 'nomm_gh_gui.ps1', 'ui.html', 'README.txt')) {
            $src = Join-Path $script:ToolDir $fname
            if (Test-Path -LiteralPath $src) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $pkgDir $fname) -Force
            }
        }

        $sanitizedGhMods = @()
        if ($IncludeGitHubModList) {
            foreach ($m in @($Config.githubMods | Where-Object { $_ })) {
                $sanitizedGhMods += [ordered]@{
                    name               = $m.name
                    repo               = $m.repo
                    type               = $m.type
                    includePrereleases = [bool](Get-ObjectProperty -Object $m -Name 'includePrereleases' -Default $false)
                    assetPattern       = (Get-ObjectProperty -Object $m -Name 'assetPattern' -Default $null)
                }
            }
        }

        $cleanConfig = [ordered]@{
            nomnomManifestUrl      = [string]$Config.nomnomManifestUrl
            includeDisabledPlugins = [bool]$Config.includeDisabledPlugins
            autoHandoffToNomm      = [bool]$Config.autoHandoffToNomm
            maxBackupsPerMod       = [int]$Config.maxBackupsPerMod
            aiProvider             = 'commandcode'
            aiBaseUrl              = 'https://api.commandcode.ai/provider/v1'
            aiModel                = ''
            pinnedMods             = @()
            modOverrides           = [ordered]@{}
            githubMods             = @($sanitizedGhMods)
        }
        Save-JsonFile -Path (Join-Path $pkgDir 'config.json') -Object $cleanConfig -Depth 10

        if ($IncludeGitHubToken) {
            $tok = Get-GitHubToken
            if (-not [string]::IsNullOrWhiteSpace($tok)) {
                $stageLocal = Join-Path $pkgDir 'local'
                New-Item -ItemType Directory -Path $stageLocal -Force | Out-Null
                Save-JsonFile -Path (Join-Path $stageLocal 'secrets.json') -Object ([ordered]@{ githubToken = $tok }) -Depth 4
            }
        }

        if (Test-Path -LiteralPath $DestinationZip) {
            Remove-Item -LiteralPath $DestinationZip -Force
        }
        [System.IO.Compression.ZipFile]::CreateFromDirectory($tempStage, $DestinationZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
        return $DestinationZip
    } finally {
        if (Test-Path -LiteralPath $tempStage) {
            Remove-Item -LiteralPath $tempStage -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# Direct Install from NOMNOM Catalog
# ============================================================================
function Find-DisabledModCopy {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [string[]]$ModIds = @(),
        [string]$RepoKey = '',
        $Config = $null,
        $NomnomIndex = $null
    )
    $disabledDir = Join-Path $GameDir 'BepInEx\disabledPlugins'
    if (-not (Test-Path -LiteralPath $disabledDir -PathType Container)) { return $null }

    $idSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in @($ModIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        [void]$idSet.Add($id.Trim())
    }
    $repoNorm = ''
    if (-not [string]::IsNullOrWhiteSpace($RepoKey)) {
        $ghParsed = ConvertFrom-GitHubUrl -InputUrl $RepoKey
        $repoNorm = if ($null -ne $ghParsed) { $ghParsed.Key.ToLowerInvariant() } else { $RepoKey.Trim().ToLowerInvariant() }
    }

    $isMultiModRepo = $false
    if ($repoNorm -and $null -ne $NomnomIndex) {
        $byRepo = Get-ObjectProperty -Object $NomnomIndex -Name 'ByRepo'
        if ($null -ne $byRepo -and $byRepo.ContainsKey($repoNorm)) {
            if (@($byRepo[$repoNorm]).Count -gt 1) {
                $isMultiModRepo = $true
            }
        }
    }

    if ($repoNorm -and $null -ne $Config) {
        $ghMods = @(Get-ObjectProperty -Object $Config -Name 'githubMods' -Default @() | Where-Object { $_ })
        foreach ($gm in $ghMods) {
            $gmRepoRaw = [string](Get-ObjectProperty -Object $gm -Name 'repo' -Default '')
            $gmGh = if (-not [string]::IsNullOrWhiteSpace($gmRepoRaw)) { ConvertFrom-GitHubUrl -InputUrl $gmRepoRaw } else { $null }
            $gmKey = if ($null -ne $gmGh) { $gmGh.Key.ToLowerInvariant() } else { $gmRepoRaw.Trim().ToLowerInvariant() }
            if ($gmKey -eq $repoNorm) {
                $gmName = [string](Get-ObjectProperty -Object $gm -Name 'name' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($gmName)) {
                    $candDir = Join-Path $disabledDir $gmName
                    if (Test-Path -LiteralPath $candDir -PathType Container) {
                        return [pscustomobject]@{ Id = $gmName; FolderName = $gmName; FolderPath = $candDir; MatchedBy = 'repo' }
                    }
                }
            }
        }
    }

    $subDirs = @(Get-ChildItem -LiteralPath $disabledDir -Directory -ErrorAction SilentlyContinue)
    foreach ($sd in $subDirs) {
        if ($idSet.Contains($sd.Name)) {
            return [pscustomobject]@{ Id = $sd.Name; FolderName = $sd.Name; FolderPath = $sd.FullName; MatchedBy = 'folder' }
        }
        $metaPath = Join-Path $sd.FullName 'meta.json'
        if (Test-Path -LiteralPath $metaPath -PathType Leaf) {
            try {
                $meta = Read-JsonFile -Path $metaPath
                if ($null -ne $meta) {
                    $metaId = [string](Get-ObjectProperty -Object $meta -Name 'id' -Default '')
                    if (-not [string]::IsNullOrWhiteSpace($metaId) -and $idSet.Contains($metaId.Trim())) {
                        return [pscustomobject]@{ Id = $metaId.Trim(); FolderName = $sd.Name; FolderPath = $sd.FullName; MatchedBy = 'metaId' }
                    }
                    if ($repoNorm -and -not $isMultiModRepo) {
                        $art = Get-ObjectProperty -Object $meta -Name 'artifact'
                        $dlUrl = if ($null -ne $art) { [string](Get-ObjectProperty -Object $art -Name 'downloadUrl' -Default '') } else { '' }
                        if (-not [string]::IsNullOrWhiteSpace($dlUrl)) {
                            $dlGh = ConvertFrom-GitHubUrl -InputUrl $dlUrl
                            if ($null -ne $dlGh -and $dlGh.Key.ToLowerInvariant() -eq $repoNorm) {
                                $foundId = if (-not [string]::IsNullOrWhiteSpace($metaId)) { $metaId.Trim() } else { $sd.Name }
                                return [pscustomobject]@{ Id = $foundId; FolderName = $sd.Name; FolderPath = $sd.FullName; MatchedBy = 'metaRepo' }
                            }
                        }
                    }
                }
            } catch { }
        }
    }

    return $null
}

function Install-NomnomMod {
    param(
        [Parameter(Mandatory = $true)]$NomnomRecord,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [bool]$IncludePrereleases = $false,
        [scriptblock]$ProgressCallback = $null,
        [string]$DownloadOverridePath = '',
        [int]$MaxBackups = 3,
        $GitHubMetadata = $null,
        $Config = $null,
        $NomnomIndex = $null,
        [switch]$SkipProcessCheck
    )
    $art = if ($IncludePrereleases -and $null -ne $NomnomRecord.LatestAny) {
        $NomnomRecord.LatestAny
    } elseif ($null -ne $NomnomRecord.LatestStable) {
        $NomnomRecord.LatestStable
    } else {
        $NomnomRecord.LatestAny
    }
    if ($null -eq $art) {
        throw "No installable artifact found in NOMNOM for '$($NomnomRecord.Id)'."
    }
    $artUrl = [string](Get-ObjectProperty -Object $art -Name 'downloadUrl' -Default '')
    if ([string]::IsNullOrWhiteSpace($artUrl)) {
        throw "No download URL found in NOMNOM for '$($NomnomRecord.Id)'."
    }
    $artFileName = [string](Get-ObjectProperty -Object $art -Name 'fileName' -Default '')
    if ([string]::IsNullOrWhiteSpace($artFileName)) {
        try { $artFileName = [System.IO.Path]::GetFileName(([System.Uri]$artUrl).AbsolutePath) } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($artFileName)) {
        throw "Could not determine filename for '$($NomnomRecord.Id)'."
    }

    $ext = Get-ObjectProperty -Object $art -Name 'extends'
    $extId = if ($null -ne $ext) { [string](Get-ObjectProperty -Object $ext -Name 'id' -Default '') } else { '' }
    $artType = [string](Get-ObjectProperty -Object $art -Name 'type' -Default 'plugin')
    $isAddon = ($artType -eq 'addon') -or ($extId -ieq $script:BlueprinterId)

    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $targetRoot = if ($isAddon) { $addonsDir } else { $pluginsDir }
    $targetFolder = Join-Path $targetRoot $NomnomRecord.Id

    # Block duplicate install if a disabled copy already exists (even when includeDisabledPlugins is off)
    $recRepoKey = [string](Get-ObjectProperty -Object $NomnomRecord -Name 'RepoKey' -Default '')
    if ([string]::IsNullOrWhiteSpace($recRepoKey) -and -not [string]::IsNullOrWhiteSpace($artUrl)) {
        $artGh = ConvertFrom-GitHubUrl -InputUrl $artUrl
        if ($null -ne $artGh) { $recRepoKey = $artGh.Key }
    }
    $disabledHit = Find-DisabledModCopy -GameDir $GameDir -ModIds @([string]$NomnomRecord.Id) -RepoKey $recRepoKey -Config $Config -NomnomIndex $NomnomIndex
    if ($null -ne $disabledHit) {
        throw "$($disabledHit.Id) is already installed but disabled. Enable it, then update it."
    }

    if (Test-Path -LiteralPath $targetFolder) {
        Assert-GameNotRunning -Action 'overwriting an installed mod' -SkipProcessCheck:$SkipProcessCheck
    }

    $tmpFile = $DownloadOverridePath
    $cleanupTmp = $false
    if ([string]::IsNullOrWhiteSpace($tmpFile)) {
        $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $artFileName)
        $cleanupTmp = $true
        if ($null -ne $ProgressCallback) {
            & $ProgressCallback ("Downloading {0}..." -f $artFileName) 1 3 $NomnomRecord.Id
        }
        $artHash = [string](Get-ObjectProperty -Object $art -Name 'hash' -Default '')
        Invoke-DownloadFile -Url $artUrl -DestinationPath $tmpFile -ExpectedSha256 $artHash
    }

    try {
        if ($null -ne $ProgressCallback) {
            & $ProgressCallback ("Installing {0}..." -f $NomnomRecord.DisplayName) 2 3 $NomnomRecord.Id
        }
        $backupPath = ''
        if (Test-Path -LiteralPath $targetFolder) {
            Assert-GameNotRunning -Action 'overwriting an installed mod' -SkipProcessCheck:$SkipProcessCheck
            $backupPath = [string](Backup-ModFolder -ModId $NomnomRecord.Id -FolderPath $targetFolder -MaxBackups $MaxBackups -GitHubMetadata $GitHubMetadata)
            if ([string]::IsNullOrWhiteSpace($backupPath)) {
                throw "Failed to create backup before overwriting '$($NomnomRecord.Id)'."
            }
        }
        $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $artFileName -TargetFolder $targetFolder -ModId $NomnomRecord.Id -BackupPath $backupPath

        if ($null -ne $ProgressCallback) {
            & $ProgressCallback 'Writing meta.json...' 3 3 $NomnomRecord.Id
        }
        $cat = [string](Get-ObjectProperty -Object $art -Name 'category' -Default 'release')
        $deps = @(Get-ObjectProperty -Object $art -Name 'dependencies' -Default @() | Where-Object { $_ })
        $incomp = @(Get-ObjectProperty -Object $art -Name 'incompatibilities' -Default @() | Where-Object { $_ })
        $metaJson = ConvertTo-NommMetaJson `
            -Id $NomnomRecord.Id `
            -FileName $artFileName `
            -Version ([string]$art.version) `
            -Category $(if (Test-IsPreReleaseCategory -Category $cat) { 'preRelease' } else { 'release' }) `
            -Type $(if ($isAddon) { 'addon' } else { 'plugin' }) `
            -GameVersion (Get-ObjectProperty -Object $art -Name 'gameVersion' -Default $null) `
            -DownloadUrl $artUrl `
            -Hash $hash `
            -Extends $ext `
            -Dependencies $deps `
            -Incompatibilities $incomp
        Write-Utf8NoBom -Path (Join-Path $targetFolder 'meta.json') -Content $metaJson
        $keptMapsRes = Restore-KeptMaps -ModId $NomnomRecord.Id -TargetFolder $targetFolder

        return [pscustomobject]@{
            Id           = $NomnomRecord.Id
            DisplayName  = $NomnomRecord.DisplayName
            Version      = [string]$art.version
            Location     = if ($isAddon) { 'enabled-addon' } else { 'enabled-plugin' }
            TargetFolder = $targetFolder
            BackupPath   = $backupPath
            KeptMaps     = $keptMapsRes
        }
    } finally {
        if ($cleanupTmp -and (Test-Path -LiteralPath $tmpFile)) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}

# ============================================================================
# Enable / Disable Mods (NOMM-compatible folder moves)
# ============================================================================
function Set-ModEnabledState {
    param(
        [Parameter(Mandatory = $true)]$Mod,
        [Parameter(Mandatory = $true)][bool]$Enable,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [switch]$SkipProcessCheck
    )
    if (-not $SkipProcessCheck) {
        $proc = Get-Process -Name 'NuclearOption' -ErrorAction SilentlyContinue
        if ($null -ne $proc) {
            throw 'Close Nuclear Option before enabling or disabling mods.'
        }
    }

    if (-not (Test-Path -LiteralPath $Mod.FolderPath)) {
        throw "Mod path not found: $($Mod.FolderPath)"
    }

    $extId = $null
    if ($null -ne $Mod.Meta) {
        $art = Get-ObjectProperty -Object $Mod.Meta -Name 'artifact'
        $ext = Get-ObjectProperty -Object $art -Name 'extends'
        if ($null -ne $ext) {
            $extId = [string](Get-ObjectProperty -Object $ext -Name 'id' -Default '')
        }
    }
    $isAddon = ($Mod.Type -eq 'addon') -or ($extId -ieq $script:BlueprinterId)

    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $disabledDir = Join-Path $GameDir 'BepInEx\disabledPlugins'

    if (-not $Enable) {
        if ($Mod.Id -ieq $script:BlueprinterId) {
            $bpAddons = Join-Path $Mod.FolderPath 'addons'
            if (Test-Path -LiteralPath $bpAddons -PathType Container) {
                $activeAddons = @(Get-ChildItem -LiteralPath $bpAddons -Directory -ErrorAction SilentlyContinue)
                if ($activeAddons.Count -gt 0) {
                    throw "Disable your $($activeAddons.Count) enabled Blueprinter addon(s) first before disabling Blueprinter."
                }
            }
        }
        $targetRoot = $disabledDir
        $newLocation = 'disabled'
    } else {
        $targetRoot = if ($isAddon) { $addonsDir } else { $pluginsDir }
        $newLocation = if ($isAddon) { 'enabled-addon' } else { 'enabled-plugin' }
    }

    $targetFolder = Join-Path $targetRoot $Mod.FolderName
    $fullSrc = [System.IO.Path]::GetFullPath($Mod.FolderPath)
    $fullDst = [System.IO.Path]::GetFullPath($targetFolder)
    if ($fullSrc -ieq $fullDst) {
        return [pscustomobject]@{
            Id         = $Mod.Id
            Enabled    = $Enable
            Location   = $newLocation
            FolderPath = $targetFolder
        }
    }

    if (-not (Test-Path -LiteralPath $targetRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
    }
    if (Test-Path -LiteralPath $targetFolder) {
        throw "Destination folder already exists: $targetFolder"
    }

    Move-Item -LiteralPath $Mod.FolderPath -Destination $targetFolder -Force
    return [pscustomobject]@{
        Id         = $Mod.Id
        Enabled    = $Enable
        Location   = $newLocation
        FolderPath = $targetFolder
    }
}

function Restore-KeptMaps {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$TargetFolder
    )
    $restoredList = New-Object System.Collections.Generic.List[string]
    $leftBehindList = New-Object System.Collections.Generic.List[object]
    $modKeptRoot = ''
    try {
        if ([string]::IsNullOrWhiteSpace($ModId) -or [string]::IsNullOrWhiteSpace($TargetFolder)) {
            return [pscustomobject]@{ Restored = @(); LeftBehind = @(); KeptPath = ''; Message = ''; Warning = '' }
        }
        if (-not (Test-Path -LiteralPath $TargetFolder -PathType Container)) {
            return [pscustomobject]@{ Restored = @(); LeftBehind = @(); KeptPath = ''; Message = ''; Warning = '' }
        }
        $safeId = Get-SafeFileName -Name $ModId
        $modKeptRoot = Join-Path (Join-Path $script:LocalDir 'kept-maps') $safeId
        if (-not (Test-Path -LiteralPath $modKeptRoot -PathType Container)) {
            return [pscustomobject]@{ Restored = @(); LeftBehind = @(); KeptPath = ''; Message = ''; Warning = '' }
        }

        $stamps = @(Get-ChildItem -LiteralPath $modKeptRoot -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        foreach ($stampDir in $stamps) {
            $stampFull = [System.IO.Path]::GetFullPath($stampDir.FullName).TrimEnd('\')
            $prefixLen = $stampFull.Length + 1
            $files = @(Get-ChildItem -LiteralPath $stampDir.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName)
            foreach ($f in $files) {
                $rel = [System.IO.Path]::GetFullPath($f.FullName).Substring($prefixLen)
                $destPath = Join-Path $TargetFolder $rel
                if ([System.IO.File]::Exists($destPath) -or (Test-Path -LiteralPath $destPath)) {
                    $leftBehindList.Add([pscustomobject]@{
                        Name         = $f.Name
                        RelativePath = $rel
                        Reason       = 'already exists in mod folder'
                        KeptFilePath = $f.FullName
                    })
                    continue
                }
                try {
                    $destParent = Split-Path -Parent $destPath
                    if (-not [string]::IsNullOrWhiteSpace($destParent) -and -not (Test-Path -LiteralPath $destParent -PathType Container)) {
                        New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                    }
                    [System.IO.File]::Move($f.FullName, $destPath)
                    $restoredList.Add($f.Name)
                } catch {
                    $leftBehindList.Add([pscustomobject]@{
                        Name         = $f.Name
                        RelativePath = $rel
                        Reason       = $_.Exception.Message
                        KeptFilePath = $f.FullName
                    })
                }
            }
        }

        # Remove ONLY empty folders inside kept-maps\<mod> (never delete any file)
        $subDirs = @(Get-ChildItem -LiteralPath $modKeptRoot -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)
        foreach ($d in $subDirs) {
            try {
                if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                    Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
                }
            } catch { }
        }
        try {
            if (@(Get-ChildItem -LiteralPath $modKeptRoot -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                Remove-Item -LiteralPath $modKeptRoot -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    } catch {
        # Never throw from Restore-KeptMaps
    }

    $msg = ''
    if ($restoredList.Count -gt 0) {
        $noun = if ($restoredList.Count -eq 1) { 'map' } else { 'maps' }
        $msg = "Put back $($restoredList.Count) ${noun}: $($restoredList -join ', ')."
        Write-AppLog -Message ("[$ModId] $msg")
    }
    $warn = ''
    if ($leftBehindList.Count -gt 0) {
        $parts = @($leftBehindList | ForEach-Object { "$($_.Name) ($($_.Reason))" })
        $warn = "Left $($leftBehindList.Count) kept file(s) in ${modKeptRoot}: $($parts -join '; ')."
        Write-AppLog -Level 'WARN' -Message ("[$ModId] $warn")
    }

    return [pscustomobject]@{
        Restored   = [object[]]$restoredList.ToArray()
        LeftBehind = [object[]]$leftBehindList.ToArray()
        KeptPath   = $modKeptRoot
        Message    = $msg
        Warning    = $warn
    }
}

function Move-ModMapsToKeptFolder {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$FolderPath
    )
    if (-not (Test-Path -LiteralPath $FolderPath -PathType Container)) { return $null }
    $rootFull = [System.IO.Path]::GetFullPath($FolderPath).TrimEnd('\')
    $rootPrefixLen = $rootFull.Length + 1

    # Collect top-most maps\ directories and any *.nomapz files outside them
    $mapDirs = @(Get-ChildItem -LiteralPath $FolderPath -Recurse -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq 'maps' } | Sort-Object { $_.FullName.Length })
    $selectedDirs = New-Object System.Collections.Generic.List[object]
    foreach ($d in $mapDirs) {
        $dFull = [System.IO.Path]::GetFullPath($d.FullName)
        $isNested = $false
        foreach ($p in $selectedDirs) {
            if ($dFull.StartsWith(([System.IO.Path]::GetFullPath($p.FullName).TrimEnd('\') + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                $isNested = $true
                break
            }
        }
        if (-not $isNested) { $selectedDirs.Add($d) }
    }

    $looseMaps = New-Object System.Collections.Generic.List[object]
    $allNomapz = @(Get-ChildItem -LiteralPath $FolderPath -Recurse -File -Filter '*.nomapz' -Force -ErrorAction SilentlyContinue)
    foreach ($f in $allNomapz) {
        $fFull = [System.IO.Path]::GetFullPath($f.FullName)
        $underDir = $false
        foreach ($p in $selectedDirs) {
            if ($fFull.StartsWith(([System.IO.Path]::GetFullPath($p.FullName).TrimEnd('\') + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                $underDir = $true
                break
            }
        }
        if (-not $underDir) { $looseMaps.Add($f) }
    }

    if ($selectedDirs.Count -eq 0 -and $looseMaps.Count -eq 0) { return $null }

    Ensure-LocalDirs
    $safeId = Get-SafeFileName -Name $ModId
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $keptRoot = Join-Path (Join-Path (Join-Path $script:LocalDir 'kept-maps') $safeId) $stamp
    New-Item -ItemType Directory -Path $keptRoot -Force | Out-Null

    $moved = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($d in $selectedDirs) {
            $rel = [System.IO.Path]::GetFullPath($d.FullName).Substring($rootPrefixLen)
            $dest = Join-Path $keptRoot $rel
            $destParent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destParent)) {
                New-Item -ItemType Directory -Path $destParent -Force | Out-Null
            }
            Move-Item -LiteralPath $d.FullName -Destination $dest -ErrorAction Stop
            $moved.Add([pscustomobject]@{ Source = $d.FullName; Dest = $dest })
        }
        foreach ($f in $looseMaps) {
            $rel = [System.IO.Path]::GetFullPath($f.FullName).Substring($rootPrefixLen)
            $dest = Join-Path $keptRoot $rel
            $destParent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destParent)) {
                New-Item -ItemType Directory -Path $destParent -Force | Out-Null
            }
            Move-Item -LiteralPath $f.FullName -Destination $dest -ErrorAction Stop
            $moved.Add([pscustomobject]@{ Source = $f.FullName; Dest = $dest })
        }
        return $keptRoot
    } catch {
        # Roll back any already-moved items so the mod stays unchanged
        for ($i = $moved.Count - 1; $i -ge 0; $i--) {
            try {
                if (Test-Path -LiteralPath $moved[$i].Dest) {
                    $srcParent = Split-Path -Parent $moved[$i].Source
                    if (-not (Test-Path -LiteralPath $srcParent)) {
                        New-Item -ItemType Directory -Path $srcParent -Force | Out-Null
                    }
                    Move-Item -LiteralPath $moved[$i].Dest -Destination $moved[$i].Source -Force -ErrorAction SilentlyContinue
                }
            } catch { }
        }
        try {
            if (Test-Path -LiteralPath $keptRoot) {
                Remove-Item -LiteralPath $keptRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        throw "Could not safely move custom maps out of '$ModId' before uninstalling ($($_.Exception.Message)). Mod was left unchanged."
    }
}

function Remove-InstalledMod {
    param(
        [Parameter(Mandatory = $true)]$Mod,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        [switch]$SkipProcessCheck
    )
    if (-not $SkipProcessCheck) {
        $proc = Get-Process -Name 'NuclearOption' -ErrorAction SilentlyContinue
        if ($null -ne $proc) {
            throw 'Close Nuclear Option before uninstalling mods.'
        }
    }
    if ($Mod.Id -ieq $script:BlueprinterId) {
        $bpAddons = Join-Path $Mod.FolderPath 'addons'
        if (Test-Path -LiteralPath $bpAddons -PathType Container) {
            $activeAddons = @(Get-ChildItem -LiteralPath $bpAddons -Directory -ErrorAction SilentlyContinue)
            if ($activeAddons.Count -gt 0) {
                throw "Disable or uninstall your $($activeAddons.Count) Blueprinter addon(s) first before uninstalling Blueprinter."
            }
        }
    }

    $backupPath = $null
    $keptMapsPath = $null
    if (Test-Path -LiteralPath $Mod.FolderPath) {
        Assert-FilesUnlocked -TargetPath $Mod.FolderPath -ModId $Mod.Id -Action 'uninstall'
        $keptMapsPath = Move-ModMapsToKeptFolder -ModId $Mod.Id -FolderPath $Mod.FolderPath
        try {
            Remove-Item -LiteralPath $Mod.FolderPath -Recurse -Force
        } catch {
            $uninstErr = $_.Exception.Message
            if (-not [string]::IsNullOrWhiteSpace($keptMapsPath) -and (Test-Path -LiteralPath $keptMapsPath -PathType Container)) {
                $putBackOk = $false
                if (Test-Path -LiteralPath $Mod.FolderPath -PathType Container) {
                    try {
                        foreach ($ki in @(Get-ChildItem -LiteralPath $keptMapsPath -Force -ErrorAction Stop)) {
                            Move-Item -LiteralPath $ki.FullName -Destination (Join-Path $Mod.FolderPath $ki.Name) -Force -ErrorAction Stop
                        }
                        Remove-Item -LiteralPath $keptMapsPath -Recurse -Force -ErrorAction SilentlyContinue
                        $putBackOk = $true
                    } catch { $putBackOk = $false }
                }
                if (-not $putBackOk) {
                    throw "$uninstErr (Your custom maps are safe in: $keptMapsPath)"
                }
            }
            throw
        }
    }

    $Config.pinnedMods = @($Config.pinnedMods | Where-Object { $_ -and $_ -ine $Mod.Id })
    if ($Mod.Source -eq 'GitHub') {
        $Config.githubMods = @($Config.githubMods | Where-Object { $_.name -ine $Mod.Id -and $_.repo -ine $Mod.RepoKey })
    }
    Save-Config -Config $Config

    return [pscustomobject]@{
        Id           = $Mod.Id
        BackupPath   = $backupPath
        KeptMapsPath = $keptMapsPath
    }
}

# ============================================================================
# Mod Pack Export, Preview Planning, and Apply
# ============================================================================
function Write-ModPackLog {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('export', 'import')][string]$Action,
        [string]$PackName = '',
        [object[]]$Entries = @()
    )
    try {
        Ensure-LocalDirs
        $logFile = Join-Path $script:LogsDir 'modpack.log'
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $safePack = if ([string]::IsNullOrWhiteSpace($PackName)) { "(unnamed-$Action)" } else { $PackName.Trim() }
        $header = "[$stamp] MODPACK $($Action.ToUpperInvariant()) pack='$safePack' mods=$(@($Entries).Count)"
        Add-Content -LiteralPath $logFile -Value $header -Encoding UTF8
        foreach ($e in @($Entries | Where-Object { $_ })) {
            $mId = [string](Get-ObjectProperty -Object $e -Name 'id' -Default '')
            $oldV = [string](Get-ObjectProperty -Object $e -Name 'oldVersion' -Default '-')
            $newV = [string](Get-ObjectProperty -Object $e -Name 'newVersion' -Default '-')
            $res = [string](Get-ObjectProperty -Object $e -Name 'result' -Default 'ok')
            $line = "  - $mId | old=$oldV | new=$newV | result=$res"
            Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
        }
        Write-AppLog -Message $header
    } catch { }
}

function Assert-SupportedModPackFileName {
    param([string]$FileName = '')
    if (-not [string]::IsNullOrWhiteSpace($FileName) -and $FileName.Trim().EndsWith('.nommpack', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "This is a NOMM pack (.nommpack) and is not supported here. Use a .json or .zip pack exported by Eran's Nuclear Manager."
    }
}

function Get-AssetPluginDllMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$AssetPath,
        [Parameter(Mandatory = $true)][string]$AssetFileName,
        [string]$ModId = '',
        [string]$GameDir = ''
    )
    if ([string]::IsNullOrWhiteSpace($AssetPath) -or -not (Test-Path -LiteralPath $AssetPath -PathType Leaf)) {
        return $null
    }
    $ext = [System.IO.Path]::GetExtension($AssetFileName).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($ext)) {
        $ext = [System.IO.Path]::GetExtension($AssetPath).ToLowerInvariant()
    }
    if ($ext -eq '.dll') {
        return (Get-PluginDllMetadata -FolderPath $AssetPath -ModId $ModId -GameDir $GameDir)
    }
    if ($ext -eq '.zip') {
        $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-inspect-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        $zip = $null
        try {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($AssetPath)
            $dllIdx = 0
            foreach ($entry in $zip.Entries) {
                if ([string]::IsNullOrEmpty($entry.Name)) { continue }
                if ([System.IO.Path]::GetExtension($entry.Name) -ine '.dll') { continue }
                $dllIdx++
                $safeLeaf = Get-SafeFileName -Name $entry.Name
                $outPath = Join-Path $tmpDir $safeLeaf
                if (Test-Path -LiteralPath $outPath) {
                    $outPath = Join-Path $tmpDir ("{0}_{1}" -f $dllIdx, $safeLeaf)
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $outPath, $true)
            }
            if ($dllIdx -eq 0) { return $null }
            return (Get-PluginDllMetadata -FolderPath $tmpDir -ModId $ModId -GameDir $GameDir)
        } catch {
            return $null
        } finally {
            if ($null -ne $zip) { try { $zip.Dispose() } catch { } }
            if (Test-Path -LiteralPath $tmpDir) {
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    return $null
}

function Set-VerifiedCustomModSource {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        [string]$DownloadOverridePath = ''
    )
    $trimmedUrl = if ($null -ne $Url) { $Url.Trim() } else { '' }
    $ghMatch = [regex]::Match($trimmedUrl, '^https://github\.com/([^/\s]+)/([^/\s]+)/releases/download/([^/\s]+)/(.+)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $ghMatch.Success) {
        return [ordered]@{
            Ok    = $false
            Error = 'Enter a direct GitHub release asset URL (https://github.com/<owner>/<repo>/releases/download/<tag>/<file>).'
        }
    }
    $owner = $ghMatch.Groups[1].Value
    $repo = $ghMatch.Groups[2].Value
    $fileName = [System.Uri]::UnescapeDataString(($ghMatch.Groups[4].Value -split '\?', 2)[0])
    if ($fileName -match '[/\\]') {
        $fileName = [System.IO.Path]::GetFileName($fileName)
    }

    $installed = Get-InstalledMods -GameDir $GameDir -Config $Config
    $allManaged = @($installed.NommMods) + @($installed.GitHubMods)
    $mod = @($allManaged | Where-Object { $_.Id -ieq $ModId }) | Select-Object -First 1
    if ($null -eq $mod) {
        return [ordered]@{
            Ok    = $false
            Error = "Installed mod '$ModId' was not found."
        }
    }

    $installedDllVer = if (-not [string]::IsNullOrWhiteSpace($mod.DllPluginVersion)) { [string]$mod.DllPluginVersion } else { [string]$mod.Version }
    $tmpFile = $null
    $cleanup = $false
    try {
        if (-not [string]::IsNullOrWhiteSpace($DownloadOverridePath)) {
            $tmpFile = $DownloadOverridePath
        } else {
            $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-verify-{0}-{1}" -f [guid]::NewGuid().ToString('N'), (Get-SafeFileName -Name $fileName))
            Invoke-DownloadFile -Url $trimmedUrl -DestinationPath $tmpFile
            $cleanup = $true
        }

        $assetDllMeta = Get-AssetPluginDllMetadata -AssetPath $tmpFile -AssetFileName $fileName -ModId $mod.Id -GameDir $GameDir
        if ($null -eq $assetDllMeta -or [string]::IsNullOrWhiteSpace($assetDllMeta.PluginVersion)) {
            return [ordered]@{
                Ok              = $false
                Error           = "Could not read a BepInEx plugin DLL version from '$fileName'."
                ExpectedVersion = $installedDllVer
                ActualVersion   = ''
            }
        }

        $actualVer = [string]$assetDllMeta.PluginVersion
        if ((Compare-ModVersion -VersionA $actualVer -VersionB $installedDllVer) -ne 0) {
            return [ordered]@{
                Ok              = $false
                Error           = "Downloaded DLL version ($actualVer) does not match installed DLL version ($installedDllVer)."
                ExpectedVersion = $installedDllVer
                ActualVersion   = $actualVer
            }
        }

        Set-ModOverride -Config $Config -ModId $mod.Id -Updates @{
            verifiedCustomUrl      = $trimmedUrl
            verifiedCustomFileName = $fileName
            verifiedCustomVersion  = $installedDllVer
            verifiedCustomRepo     = "$owner/$repo"
        }
        return [ordered]@{
            Ok       = $true
            ModId    = $mod.Id
            Url      = $trimmedUrl
            FileName = $fileName
            Repo     = "$owner/$repo"
            Version  = $installedDllVer
        }
    } catch {
        return [ordered]@{
            Ok    = $false
            Error = "Failed to verify URL: $($_.Exception.Message)"
        }
    } finally {
        if ($cleanup -and $tmpFile -and (Test-Path -LiteralPath $tmpFile)) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Export-ModPack {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $NomnomIndex = $null,
        [string]$PackName = ''
    )
    $installed = Get-InstalledMods -GameDir $GameDir -Config $Config -NomnomIndex $NomnomIndex
    $allManaged = @($installed.NommMods) + @($installed.GitHubMods)
    $enabledManaged = @($allManaged | Where-Object { $_.Location -ne 'disabled' })

    $sorted = @($enabledManaged | Sort-Object `
        @{ Expression = { if ($_.Id -ieq $script:BlueprinterId) { 0 } elseif ($_.Type -eq 'addon' -or $_.Location -eq 'enabled-addon') { 2 } else { 1 } } }, `
        @{ Expression = { $_.Id } })

    $modsList = New-Object System.Collections.Generic.List[object]
    foreach ($m in $sorted) {
        $displayName = [string]$m.Id
        if ($null -ne $NomnomIndex -and $null -ne $NomnomIndex.ById -and $NomnomIndex.ById.ContainsKey($m.Id.ToLowerInvariant())) {
            $nRec = $NomnomIndex.ById[$m.Id.ToLowerInvariant()]
            if ($nRec.DisplayName) { $displayName = [string]$nRec.DisplayName }
        }
        $extendsId = ''
        if ($null -ne $m.Meta) {
            $art = Get-ObjectProperty -Object $m.Meta -Name 'artifact'
            $ext = Get-ObjectProperty -Object $art -Name 'extends'
            if ($null -ne $ext) {
                $extendsId = [string](Get-ObjectProperty -Object $ext -Name 'id' -Default '')
            }
        }
        if ([string]::IsNullOrWhiteSpace($extendsId) -and ($m.Type -eq 'addon' -or $m.Location -eq 'enabled-addon')) {
            $extendsId = $script:BlueprinterId
        }
        $repoStr = if ($m.GitHubOwner -and $m.GitHubRepoName) { "$($m.GitHubOwner)/$($m.GitHubRepoName)" } else { '' }

        $isCustom = [bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false)
        $hasMismatch = [bool](Get-ObjectProperty -Object $m -Name 'HasVersionMismatch' -Default $false)
        $metaVer = [string](Get-ObjectProperty -Object $m -Name 'MetaVersion' -Default $m.Version)
        $dllVer = [string](Get-ObjectProperty -Object $m -Name 'DllPluginVersion' -Default '')
        $outVersion = [string]$m.Version
        $outUrl = [string]$m.DownloadUrl
        $outFile = [string]$m.FileName
        $outRepo = $repoStr
        $sourceStatus = 'verified'

        if ($isCustom) {
            $ov = Get-ModOverride -Config $Config -ModId $m.Id
            $vUrl = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomUrl' -Default '') } else { '' }
            $vVer = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomVersion' -Default '') } else { '' }
            $vFile = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomFileName' -Default '') } else { '' }
            $vRepo = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomRepo' -Default '') } else { '' }
            $cmpTarget = if (-not [string]::IsNullOrWhiteSpace($dllVer)) { $dllVer } else { [string]$m.Version }

            if (-not [string]::IsNullOrWhiteSpace($vUrl) -and -not [string]::IsNullOrWhiteSpace($vVer) -and (Compare-ModVersion -VersionA $vVer -VersionB $cmpTarget) -eq 0) {
                $outUrl = $vUrl
                $outFile = $vFile
                if (-not [string]::IsNullOrWhiteSpace($vRepo)) { $outRepo = $vRepo }
                $sourceStatus = 'verified'
            } else {
                $outUrl = ''
                $outFile = ''
                $sourceStatus = 'unverified'
            }
        } elseif ($hasMismatch -and -not [string]::IsNullOrWhiteSpace($dllVer)) {
            $outVersion = $dllVer
            $linkVer = Get-VersionFromUrlOrFileName -Url $outUrl -FileName $outFile
            if (-not [string]::IsNullOrWhiteSpace($linkVer) -and (Compare-ModVersion -VersionA $linkVer -VersionB $dllVer) -eq 0) {
                $sourceStatus = 'verified'
            } else {
                $ov = Get-ModOverride -Config $Config -ModId $m.Id
                $vUrl = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomUrl' -Default '') } else { '' }
                $vVer = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomVersion' -Default '') } else { '' }
                $vFile = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomFileName' -Default '') } else { '' }
                $vRepo = if ($null -ne $ov) { [string](Get-ObjectProperty -Object $ov -Name 'verifiedCustomRepo' -Default '') } else { '' }
                if (-not [string]::IsNullOrWhiteSpace($vUrl) -and -not [string]::IsNullOrWhiteSpace($vVer) -and (Compare-ModVersion -VersionA $vVer -VersionB $dllVer) -eq 0) {
                    $outUrl = $vUrl
                    $outFile = $vFile
                    if (-not [string]::IsNullOrWhiteSpace($vRepo)) { $outRepo = $vRepo }
                    $sourceStatus = 'verified'
                } else {
                    $outUrl = ''
                    $outFile = ''
                    $sourceStatus = 'unverified'
                }
            }
        }

        $modsList.Add([ordered]@{
            id                 = [string]$m.Id
            displayName        = $displayName
            source             = [string]$m.Source
            type               = if ($m.Type -eq 'addon' -or $m.Location -eq 'enabled-addon') { 'addon' } else { 'plugin' }
            version            = $outVersion
            metaVersion        = $metaVer
            dllVersion         = $dllVer
            isCustomBuild      = $isCustom
            hasVersionMismatch = $hasMismatch
            sourceStatus       = $sourceStatus
            fileName           = $outFile
            downloadUrl        = $outUrl
            repo               = $outRepo
            category           = [string]$m.Category
            includePrereleases = [bool]$m.IncludePrereleases
            assetPattern       = [string]$m.AssetPattern
            extendsId          = $extendsId
        })
    }

    $unmanagedList = New-Object System.Collections.Generic.List[object]
    foreach ($u in @($installed.UnmanagedMods | Sort-Object Name)) {
        $unmanagedList.Add([ordered]@{
            name = [string]$u.Name
            kind = [string]$u.Kind
        })
    }

    $resultPack = [ordered]@{
        schemaVersion = 1
        exportedAt    = (Get-Date).ToUniversalTime().ToString('o')
        toolVersion   = $script:ToolVersion
        mods          = [object[]]$modsList.ToArray()
        unmanagedMods = [object[]]$unmanagedList.ToArray()
    }
    if (-not [string]::IsNullOrWhiteSpace($PackName)) {
        $logEntries = @($modsList | ForEach-Object {
            [ordered]@{
                id         = [string]$_['id']
                oldVersion = [string]$_['version']
                newVersion = [string]$_['version']
                result     = if ($_[ 'sourceStatus'] -eq 'unverified') { 'exported-unverified' } else { 'exported' }
            }
        })
        Write-ModPackLog -Action 'export' -PackName $PackName -Entries $logEntries
    }
    return $resultPack
}

function Get-VersionFromUrlOrFileName {
    param(
        [string]$Url = '',
        [string]$FileName = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($Url)) {
        $tagMatch = [regex]::Match($Url, '/releases/download/([^/\s]+)/', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($tagMatch.Success) {
            $tagRaw = [System.Uri]::UnescapeDataString($tagMatch.Groups[1].Value)
            $p = Parse-ModVersion -Raw $tagRaw
            if ($p.IsValid) { return [string]$p.Normalized }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($FileName)) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
        $m = [regex]::Match($base, '(?:^|[-_. ]|v)(\d+(?:\.\d+){1,3}(?:-[0-9A-Za-z.-]+)?)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($m.Success) {
            $p = Parse-ModVersion -Raw $m.Groups[1].Value
            if ($p.IsValid) { return [string]$p.Normalized }
        }
    }
    return ''
}

function Test-AssetVersionMismatch {
    param(
        [Parameter(Mandatory = $true)][string]$ExpectedVersion,
        [Parameter(Mandatory = $true)][string]$AssetPath,
        [Parameter(Mandatory = $true)][string]$AssetFileName,
        [string]$DownloadUrl = '',
        [string]$ModId = '',
        [bool]$IsAddon = $false,
        [string]$GameDir = ''
    )
    if ($IsAddon) {
        return [pscustomobject]@{ Blocked = $false; Reason = ''; ExpectedVersion = $ExpectedVersion; ActualDllVersion = ''; UrlVersion = '' }
    }
    $dllMeta = Get-AssetPluginDllMetadata -AssetPath $AssetPath -AssetFileName $AssetFileName -ModId $ModId -GameDir $GameDir
    if ($null -eq $dllMeta -or [string]::IsNullOrWhiteSpace($dllMeta.PluginVersion)) {
        return [pscustomobject]@{ Blocked = $false; Reason = ''; ExpectedVersion = $ExpectedVersion; ActualDllVersion = ''; UrlVersion = '' }
    }
    $dllVer = [string]$dllMeta.PluginVersion
    if ((Compare-ModVersion -VersionA $dllVer -VersionB $ExpectedVersion) -eq 0) {
        return [pscustomobject]@{ Blocked = $false; Reason = ''; ExpectedVersion = $ExpectedVersion; ActualDllVersion = $dllVer; UrlVersion = '' }
    }
    $urlVer = Get-VersionFromUrlOrFileName -Url $DownloadUrl -FileName $AssetFileName
    if (-not [string]::IsNullOrWhiteSpace($urlVer) -and (Compare-ModVersion -VersionA $urlVer -VersionB $ExpectedVersion) -ne 0) {
        return [pscustomobject]@{
            Blocked          = $true
            ExpectedVersion  = $ExpectedVersion
            ActualDllVersion = $dllVer
            UrlVersion       = $urlVer
            Reason           = "Version mismatch for '$ModId': pack expects $ExpectedVersion, but downloaded file ($AssetFileName) contains DLL $dllVer (URL/file names $urlVer). Installed mod left unchanged."
        }
    }
    return [pscustomobject]@{ Blocked = $false; Reason = ''; ExpectedVersion = $ExpectedVersion; ActualDllVersion = $dllVer; UrlVersion = $urlVer }
}

function Get-RawSha256Hex {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-StreamSha256Hex {
    param([Parameter(Mandatory = $true)][System.IO.Stream]$Stream)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($Stream)
        return ([System.BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Test-IsSafeRelativePath {
    param([string]$RelPath)
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return $false }
    $norm = ($RelPath -replace '\\', '/')
    if ($norm.StartsWith('/') -or $norm -match '^[A-Za-z]:' -or $norm -match '\0') { return $false }
    $segments = $norm -split '/'
    foreach ($seg in $segments) {
        if ([string]::IsNullOrEmpty($seg) -or $seg -eq '.' -or $seg -eq '..') { return $false }
    }
    return $true
}

function Test-IsExcludedBundleFile {
    param(
        [Parameter(Mandatory = $true)][string]$FullPath,
        [Parameter(Mandatory = $true)][string]$RelPath,
        [string]$ModId = ''
    )
    $fullNorm = [System.IO.Path]::GetFullPath($FullPath)
    if (-not [string]::IsNullOrWhiteSpace($script:LocalDir)) {
        $localRoot = [System.IO.Path]::GetFullPath($script:LocalDir).TrimEnd('\') + '\'
        if ($fullNorm.StartsWith($localRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $relNorm = ($RelPath -replace '\\', '/').TrimStart('/')
    $leaf = [System.IO.Path]::GetFileName($relNorm)
    if ($leaf -ieq 'secrets.json') { return $true }
    if ($leaf -like '*.bak*') { return $true }
    if ([System.IO.Path]::GetExtension($leaf) -ieq '.log') { return $true }
    if ([System.IO.Path]::GetExtension($leaf) -ieq '.nomapz') { return $true }
    $parts = @($relNorm -split '/')
    for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
        $seg = $parts[$i]
        if ($seg -iin @('obj', 'logs', 'backups')) { return $true }
        if ($ModId -ieq $script:BlueprinterId -and $seg -ieq 'addons') { return $true }
    }
    return $false
}

function Get-BundleableModOptions {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $NomnomIndex = $null
    )
    $installed = Get-InstalledMods -GameDir $GameDir -Config $Config -NomnomIndex $NomnomIndex
    $options = New-Object System.Collections.Generic.List[object]

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($lm in @($installed.LocalMods | Where-Object { $_.Location -ne 'disabled' })) {
        $candidates.Add($lm)
    }
    foreach ($m in (@($installed.NommMods) + @($installed.GitHubMods))) {
        if ($m.Location -ne 'disabled' -and [bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false)) {
            $candidates.Add($m)
        }
    }

    foreach ($c in @($candidates | Sort-Object Id)) {
        $kind = [string](Get-ObjectProperty -Object $c -Name 'Kind' -Default 'folder')
        $totalBytes = [long]0
        $fileCount = 0
        if ($kind -eq 'file') {
            if (Test-Path -LiteralPath $c.FolderPath -PathType Leaf) {
                $fi = Get-Item -LiteralPath $c.FolderPath
                if (-not (Test-IsExcludedBundleFile -FullPath $fi.FullName -RelPath $fi.Name -ModId $c.Id)) {
                    $totalBytes = [long]$fi.Length
                    $fileCount = 1
                }
            }
        } elseif (Test-Path -LiteralPath $c.FolderPath -PathType Container) {
            $rootLen = $c.FolderPath.TrimEnd('\').Length + 1
            $files = @(Get-ChildItem -LiteralPath $c.FolderPath -Recurse -File -Force -ErrorAction SilentlyContinue)
            foreach ($f in $files) {
                $rel = $f.FullName.Substring($rootLen) -replace '\\', '/'
                if (Test-IsExcludedBundleFile -FullPath $f.FullName -RelPath $rel -ModId $c.Id) { continue }
                $totalBytes += [long]$f.Length
                $fileCount++
            }
        }
        $displayName = [string]$c.Id
        if ($null -ne $NomnomIndex -and $null -ne $NomnomIndex.ById -and $NomnomIndex.ById.ContainsKey($c.Id.ToLowerInvariant())) {
            $nRec = $NomnomIndex.ById[$c.Id.ToLowerInvariant()]
            if ($nRec.DisplayName) { $displayName = [string]$nRec.DisplayName }
        }
        $options.Add([ordered]@{
            id            = [string]$c.Id
            displayName   = $displayName
            source        = [string]$c.Source
            kind          = $kind
            type          = if ($c.Type -eq 'addon' -or $c.Location -eq 'enabled-addon') { 'addon' } else { 'plugin' }
            version       = [string]$c.Version
            isCustomBuild = [bool](Get-ObjectProperty -Object $c -Name 'IsCustomBuild' -Default $false)
            totalBytes    = $totalBytes
            fileCount     = $fileCount
            folderPath    = [string]$c.FolderPath
        })
    }
    return , ([object[]]$options.ToArray())
}

function Export-ModPackZip {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$DestinationZip,
        [string[]]$IncludeModIds = @(),
        $NomnomIndex = $null
    )
    $pack = Export-ModPack -GameDir $GameDir -Config $Config -NomnomIndex $NomnomIndex
    $pack['schemaVersion'] = 2

    $includeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($iid in @($IncludeModIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        [void]$includeSet.Add([string]$iid)
    }

    $installed = Get-InstalledMods -GameDir $GameDir -Config $Config -NomnomIndex $NomnomIndex
    $bundleOptions = Get-BundleableModOptions -GameDir $GameDir -Config $Config -NomnomIndex $NomnomIndex
    $bundledModsList = New-Object System.Collections.Generic.List[object]
    $mapFilesList = New-Object System.Collections.Generic.List[object]
    $bundledIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # Collect .nomapz map files across all enabled mods so friends know what to copy
    $allEnabledFolders = New-Object System.Collections.Generic.List[object]
    foreach ($m in (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods))) {
        if ($m.Location -ne 'disabled' -and (Test-Path -LiteralPath $m.FolderPath -PathType Container)) {
            $allEnabledFolders.Add($m)
        }
    }
    foreach ($m in $allEnabledFolders) {
        $rootLen = $m.FolderPath.TrimEnd('\').Length + 1
        $maps = @(Get-ChildItem -LiteralPath $m.FolderPath -Recurse -File -Filter '*.nomapz' -ErrorAction SilentlyContinue)
        foreach ($mf in $maps) {
            $rel = $mf.FullName.Substring($rootLen) -replace '\\', '/'
            $mapFilesList.Add([ordered]@{
                modId        = [string]$m.Id
                relativePath = $rel
                name         = [string]$mf.Name
                size         = [long]$mf.Length
                sha256       = (Get-RawSha256Hex -FilePath $mf.FullName)
            })
        }
    }

    if (Test-Path -LiteralPath $DestinationZip) {
        Remove-Item -LiteralPath $DestinationZip -Force
    }
    $destParent = Split-Path -Parent $DestinationZip
    if (-not [string]::IsNullOrWhiteSpace($destParent) -and -not (Test-Path -LiteralPath $destParent)) {
        New-Item -ItemType Directory -Path $destParent -Force | Out-Null
    }

    $zip = [System.IO.Compression.ZipFile]::Open($DestinationZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($opt in @($bundleOptions)) {
            if (-not $includeSet.Contains([string]$opt.id)) { continue }
            $modId = [string]$opt.id
            if (-not (Test-IsSafeRelativePath -RelPath $modId)) { continue }

            $filesMeta = New-Object System.Collections.Generic.List[object]
            $totalSize = [long]0
            if ($opt.kind -eq 'file') {
                if (Test-Path -LiteralPath $opt.folderPath -PathType Leaf) {
                    $fi = Get-Item -LiteralPath $opt.folderPath
                    if (-not (Test-IsExcludedBundleFile -FullPath $fi.FullName -RelPath $fi.Name -ModId $modId)) {
                        $entryName = "local-mods/$modId/$($fi.Name)"
                        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $fi.FullName, $entryName, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
                        $sha = Get-RawSha256Hex -FilePath $fi.FullName
                        $filesMeta.Add([ordered]@{
                            path   = [string]$fi.Name
                            size   = [long]$fi.Length
                            sha256 = $sha
                        })
                        $totalSize += [long]$fi.Length
                    }
                }
            } elseif (Test-Path -LiteralPath $opt.folderPath -PathType Container) {
                $rootLen = $opt.folderPath.TrimEnd('\').Length + 1
                $files = @(Get-ChildItem -LiteralPath $opt.folderPath -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName)
                foreach ($f in $files) {
                    $rel = $f.FullName.Substring($rootLen) -replace '\\', '/'
                    if (Test-IsExcludedBundleFile -FullPath $f.FullName -RelPath $rel -ModId $modId) { continue }
                    if (-not (Test-IsSafeRelativePath -RelPath $rel)) { continue }
                    $entryName = "local-mods/$modId/$rel"
                    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $entryName, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
                    $sha = Get-RawSha256Hex -FilePath $f.FullName
                    $filesMeta.Add([ordered]@{
                        path   = $rel
                        size   = [long]$f.Length
                        sha256 = $sha
                    })
                    $totalSize += [long]$f.Length
                }
            }

            if ($filesMeta.Count -gt 0) {
                [void]$bundledIdSet.Add($modId)
                $bundledModsList.Add([ordered]@{
                    id            = $modId
                    displayName   = [string]$opt.displayName
                    source        = [string]$opt.source
                    type          = [string]$opt.type
                    kind          = [string]$opt.kind
                    version       = [string]$opt.version
                    isCustomBuild = [bool]$opt.isCustomBuild
                    totalBytes    = $totalSize
                    files         = [object[]]$filesMeta.ToArray()
                })
            }
        }

        # Mark bundled custom builds in pack.mods as sourceStatus='bundled' and remove bundled local mods from unmanagedMods
        foreach ($pm in @($pack['mods'])) {
            if ($bundledIdSet.Contains([string]$pm['id'])) {
                $pm['sourceStatus'] = 'bundled'
            }
        }
        $remainingUnmanaged = New-Object System.Collections.Generic.List[object]
        foreach ($um in @($pack['unmanagedMods'])) {
            if (-not $bundledIdSet.Contains([string]$um['name'])) {
                $remainingUnmanaged.Add($um)
            }
        }
        $pack['unmanagedMods'] = [object[]]$remainingUnmanaged.ToArray()
        $pack['bundledMods'] = [object[]]$bundledModsList.ToArray()
        $pack['mapFiles'] = [object[]]$mapFilesList.ToArray()

        $jsonText = $pack | ConvertTo-Json -Depth 12
        $manifestEntry = $zip.CreateEntry('modpack.json', [System.IO.Compression.CompressionLevel]::Optimal)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $sw = New-Object System.IO.StreamWriter($manifestEntry.Open(), $utf8NoBom)
        try {
            $sw.Write($jsonText)
        } finally {
            $sw.Dispose()
        }
    } finally {
        $zip.Dispose()
    }

    $zipLogEntries = New-Object System.Collections.Generic.List[object]
    foreach ($pm in @($pack['mods'])) {
        $zipLogEntries.Add([ordered]@{
            id         = [string]$pm['id']
            oldVersion = [string]$pm['version']
            newVersion = [string]$pm['version']
            result     = if ($pm['sourceStatus'] -eq 'bundled') { 'exported-bundled' } elseif ($pm['sourceStatus'] -eq 'unverified') { 'exported-unverified' } else { 'exported' }
        })
    }
    foreach ($bm in @($pack['bundledMods'])) {
        if (@($pack['mods'] | Where-Object { $_['id'] -ieq $bm['id'] }).Count -eq 0) {
            $zipLogEntries.Add([ordered]@{
                id         = [string]$bm['id']
                oldVersion = [string]$bm['version']
                newVersion = [string]$bm['version']
                result     = 'exported-bundled'
            })
        }
    }
    Write-ModPackLog -Action 'export' -PackName ([System.IO.Path]::GetFileName($DestinationZip)) -Entries @($zipLogEntries.ToArray())

    return $pack
}

function Read-ModPackZip {
    param([Parameter(Mandatory = $true)][string]$ZipPath)
    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
        throw "Mod pack zip not found: $ZipPath"
    }
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        # Check every zip entry for path traversal
        $entryMap = @{}
        foreach ($e in $zip.Entries) {
            $norm = ($e.FullName -replace '\\', '/')
            if ($norm.EndsWith('/')) { continue }
            if (-not (Test-IsSafeRelativePath -RelPath $norm)) {
                throw "Rejected unsafe zip entry path outside target folder: '$($e.FullName)'."
            }
            $entryMap[$norm.ToLowerInvariant()] = $e
        }

        if (-not $entryMap.ContainsKey('modpack.json')) {
            throw 'This zip does not contain a modpack.json manifest.'
        }
        $sr = New-Object System.IO.StreamReader($entryMap['modpack.json'].Open(), [System.Text.Encoding]::UTF8)
        try {
            $jsonText = $sr.ReadToEnd()
        } finally {
            $sr.Dispose()
        }
        $pack = $jsonText | ConvertFrom-Json
        Assert-ValidModPack -Pack $pack

        foreach ($bm in @(Get-ObjectProperty -Object $pack -Name 'bundledMods' -Default @() | Where-Object { $_ })) {
            $bId = [string](Get-ObjectProperty -Object $bm -Name 'id' -Default '')
            if (-not (Test-IsSafeRelativePath -RelPath $bId) -or $bId -match '[/\\]') {
                throw "Rejected invalid bundled mod id: '$bId'."
            }
            foreach ($f in @(Get-ObjectProperty -Object $bm -Name 'files' -Default @() | Where-Object { $_ })) {
                $relPath = [string](Get-ObjectProperty -Object $f -Name 'path' -Default '')
                if (-not (Test-IsSafeRelativePath -RelPath $relPath)) {
                    throw "Rejected unsafe bundled file path outside target folder: '$relPath' (mod '$bId')."
                }
                $expectedHash = ([string](Get-ObjectProperty -Object $f -Name 'sha256' -Default '')).Trim().ToLowerInvariant()
                if ($expectedHash -notmatch '^[0-9a-f]{64}$') {
                    throw "Bundled file '$relPath' in mod '$bId' is missing a valid SHA-256 hash."
                }
                $zipKey = ("local-mods/$bId/" + ($relPath -replace '\\', '/')).ToLowerInvariant()
                if (-not $entryMap.ContainsKey($zipKey)) {
                    throw "Bundled file '$relPath' for mod '$bId' is missing from the zip archive."
                }
                $entryStream = $entryMap[$zipKey].Open()
                try {
                    $actualHash = Get-StreamSha256Hex -Stream $entryStream
                } finally {
                    $entryStream.Dispose()
                }
                if ($actualHash -ne $expectedHash) {
                    throw "SHA-256 hash mismatch for bundled file '$relPath' in mod '$bId' (expected $expectedHash, got $actualHash)."
                }
            }
        }

        return [pscustomobject]@{
            Pack    = $pack
            ZipPath = $ZipPath
        }
    } finally {
        $zip.Dispose()
    }
}

function Assert-ValidModPack {
    param([Parameter(Mandatory = $true)]$Pack)
    if ($null -eq $Pack) {
        throw 'Mod pack is empty or invalid JSON.'
    }
    $sv = Get-ObjectProperty -Object $Pack -Name 'schemaVersion'
    if ($null -eq $sv -or ([int]$sv -notin @(1, 2))) {
        throw "Unsupported mod pack schemaVersion: '$sv'. Expected 1 or 2."
    }
    $hasMods = ($Pack -is [System.Collections.IDictionary] -and $Pack.Contains('mods')) -or ($null -ne $Pack.PSObject.Properties['mods'])
    if (-not $hasMods) {
        throw 'Mod pack is missing the "mods" list.'
    }
}

function Get-ModPackPlan {
    param(
        [Parameter(Mandatory = $true)]$Pack,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        [bool]$DisableOthers = $true
    )
    Assert-ValidModPack -Pack $Pack

    # Always scan disabledPlugins too so we can re-enable matching disabled mods
    $scanCfg = [pscustomobject]@{
        nomnomManifestUrl      = Get-ObjectProperty -Object $Config -Name 'nomnomManifestUrl' -Default ''
        includeDisabledPlugins = $true
        pinnedMods             = @(Get-ObjectProperty -Object $Config -Name 'pinnedMods' -Default @())
        modOverrides           = Get-ObjectProperty -Object $Config -Name 'modOverrides' -Default ([pscustomobject]@{})
        githubMods             = @(Get-ObjectProperty -Object $Config -Name 'githubMods' -Default @())
    }
    $installed = Get-InstalledMods -GameDir $GameDir -Config $scanCfg
    $allLocal = @($installed.NommMods) + @($installed.GitHubMods)
    $localById = @{}
    foreach ($lm in $allLocal) {
        $k = $lm.Id.ToLowerInvariant()
        if (-not $localById.ContainsKey($k)) { $localById[$k] = $lm }
    }
    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"

    $installList = New-Object System.Collections.Generic.List[object]
    $versionChangeList = New-Object System.Collections.Generic.List[object]
    $enableList = New-Object System.Collections.Generic.List[object]
    $alreadyExactList = New-Object System.Collections.Generic.List[object]
    $disableList = New-Object System.Collections.Generic.List[object]
    $customBuildsList = New-Object System.Collections.Generic.List[object]
    $bundledModsPlanList = New-Object System.Collections.Generic.List[object]
    $mapFilesPlanList = New-Object System.Collections.Generic.List[object]
    $manualList = New-Object System.Collections.Generic.List[object]
    $warningsList = New-Object System.Collections.Generic.List[string]

    $packIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $bundledIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($bm in @(Get-ObjectProperty -Object $Pack -Name 'bundledMods' -Default @() | Where-Object { $_ })) {
        $bId = [string](Get-ObjectProperty -Object $bm -Name 'id' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($bId)) { [void]$bundledIdSet.Add($bId) }
    }
    $packMods = @(Get-ObjectProperty -Object $Pack -Name 'mods' -Default @() | Where-Object { $_ })

    foreach ($pm in $packMods) {
        $pmId = [string](Get-ObjectProperty -Object $pm -Name 'id' -Default '')
        if ([string]::IsNullOrWhiteSpace($pmId)) { continue }
        [void]$packIdSet.Add($pmId)

        $pmName = [string](Get-ObjectProperty -Object $pm -Name 'displayName' -Default $pmId)
        if ([string]::IsNullOrWhiteSpace($pmName)) { $pmName = $pmId }
        $pmVer = [string](Get-ObjectProperty -Object $pm -Name 'version' -Default '0.0.0')
        $pmType = [string](Get-ObjectProperty -Object $pm -Name 'type' -Default 'plugin')
        $pmSource = [string](Get-ObjectProperty -Object $pm -Name 'source' -Default 'NOMM')
        $pmUrl = [string](Get-ObjectProperty -Object $pm -Name 'downloadUrl' -Default '')
        $pmRepo = [string](Get-ObjectProperty -Object $pm -Name 'repo' -Default '')
        $pmSourceStatus = [string](Get-ObjectProperty -Object $pm -Name 'sourceStatus' -Default '')
        $pmIsCustom = [bool](Get-ObjectProperty -Object $pm -Name 'isCustomBuild' -Default $false)
        if ($bundledIdSet.Contains($pmId)) {
            # Handled via explicit bundledMods approval section
            continue
        }
        $isUnverifiedCustom = (($pmSourceStatus -ieq 'unverified') -or ($pmIsCustom -and [string]::IsNullOrWhiteSpace($pmUrl))) -and [string]::IsNullOrWhiteSpace($pmUrl)

        $localKey = $pmId.ToLowerInvariant()
        if (-not $localById.ContainsKey($localKey)) {
            if ($isUnverifiedCustom) {
                $manualList.Add([ordered]@{
                    id      = $pmId
                    name    = "$pmName (v$pmVer)"
                    kind    = 'custom'
                    version = $pmVer
                    reason  = 'Unverified custom build — get this from your friend'
                })
                $warningsList.Add("$pmName (v$pmVer) is an unverified custom build with no download URL — get this from your friend.")
                continue
            }
            $pmExtendsId = [string](Get-ObjectProperty -Object $pm -Name 'extendsId' -Default '')
            $pmIsAddon = ($pmType -eq 'addon') -or ($pmExtendsId -ieq $script:BlueprinterId)
            $targetRootCheck = if ($pmIsAddon) { $addonsDir } else { $pluginsDir }
            $existingFolderPath = Join-Path $targetRootCheck $pmId
            if (Test-Path -LiteralPath $existingFolderPath -PathType Container) {
                $existingLocal = @($installed.LocalMods | Where-Object { $_.Id -ieq $pmId }) | Select-Object -First 1
                $existingVer = if ($null -ne $existingLocal -and -not [string]::IsNullOrWhiteSpace($existingLocal.Version)) { [string]$existingLocal.Version } else { 'local' }
                $existingDllVer = if ($null -ne $existingLocal) { [string](Get-ObjectProperty -Object $existingLocal -Name 'DllPluginVersion' -Default '') } else { '' }
                $customBuildsList.Add([ordered]@{
                    id                   = $pmId
                    displayName          = $pmName
                    source               = $pmSource
                    type                 = $pmType
                    currentVersion       = $existingVer
                    installedDllVersion  = $existingDllVer
                    installedMetaVersion = ''
                    targetVersion        = $pmVer
                    currentlyDisabled    = $false
                    downloadUrl          = $pmUrl
                    action               = 'replaceLocal'
                    defaultAction        = 'keep'
                    customBuildReason    = "Existing folder '$pmId' without meta.json already exists"
                })
                continue
            }
            if ([string]::IsNullOrWhiteSpace($pmUrl) -and [string]::IsNullOrWhiteSpace($pmRepo) -and $pmSource -ne 'NOMM') {
                $warningsList.Add("$pmName ($pmId) has no download URL or repository; installation may fail.")
            }
            $installList.Add([ordered]@{
                id            = $pmId
                displayName   = $pmName
                source        = $pmSource
                type          = $pmType
                targetVersion = $pmVer
                downloadUrl   = $pmUrl
            })
        } else {
            $lm = $localById[$localKey]
            $cmp = Compare-ModVersion -VersionA $lm.Version -VersionB $pmVer
            $isDisabled = ($lm.Location -eq 'disabled')
            if ($cmp -eq 0) {
                if ($isDisabled) {
                    $enableList.Add([ordered]@{
                        id            = $pmId
                        displayName   = $pmName
                        source        = $pmSource
                        type          = $pmType
                        targetVersion = $pmVer
                    })
                } else {
                    $alreadyExactList.Add([ordered]@{
                        id             = $pmId
                        displayName    = $pmName
                        source         = $pmSource
                        type           = $pmType
                        currentVersion = [string]$lm.Version
                    })
                }
            } else {
                if ($isUnverifiedCustom) {
                    $manualList.Add([ordered]@{
                        id      = $pmId
                        name    = "$pmName (v$pmVer)"
                        kind    = 'custom'
                        version = $pmVer
                        reason  = 'Unverified custom build — get this from your friend'
                    })
                    $warningsList.Add("$pmName (v$pmVer) is an unverified custom build with no download URL — get this from your friend.")
                    continue
                }
                $vcObj = [ordered]@{
                    id                   = $pmId
                    displayName          = $pmName
                    source               = $pmSource
                    type                 = $pmType
                    currentVersion       = [string]$lm.Version
                    installedDllVersion  = [string](Get-ObjectProperty -Object $lm -Name 'DllPluginVersion' -Default '')
                    installedMetaVersion = [string](Get-ObjectProperty -Object $lm -Name 'MetaVersion' -Default '')
                    hasVersionMismatch   = [bool](Get-ObjectProperty -Object $lm -Name 'HasVersionMismatch' -Default $false)
                    targetVersion        = $pmVer
                    currentlyDisabled    = $isDisabled
                    downloadUrl          = $pmUrl
                }
                if ([bool](Get-ObjectProperty -Object $lm -Name 'IsCustomBuild' -Default $false)) {
                    $vcObj['action'] = 'versionChange'
                    $vcObj['defaultAction'] = 'keep'
                    $vcObj['customBuildReason'] = [string](Get-ObjectProperty -Object $lm -Name 'CustomBuildReason' -Default '')
                    $customBuildsList.Add($vcObj)
                } else {
                    $versionChangeList.Add($vcObj)
                }
            }
        }
    }

    if ($DisableOthers) {
        $extras = @($allLocal | Where-Object { $_.Location -ne 'disabled' -and -not $packIdSet.Contains($_.Id) })
        # Safe disable order: addons first (0), non-Blueprinter plugins (1), Blueprinter last (2)
        $sortedExtras = @($extras | Sort-Object `
            @{ Expression = { if ($_.Location -eq 'enabled-addon' -or $_.Type -eq 'addon') { 0 } elseif ($_.Id -ieq $script:BlueprinterId) { 2 } else { 1 } } }, `
            @{ Expression = { $_.Id } })
        foreach ($ex in $sortedExtras) {
            $exObj = [ordered]@{
                id                   = [string]$ex.Id
                displayName          = [string]$ex.Id
                source               = [string]$ex.Source
                type                 = [string]$ex.Type
                currentVersion       = [string]$ex.Version
                installedDllVersion  = [string](Get-ObjectProperty -Object $ex -Name 'DllPluginVersion' -Default '')
                installedMetaVersion = [string](Get-ObjectProperty -Object $ex -Name 'MetaVersion' -Default '')
            }
            if ([bool](Get-ObjectProperty -Object $ex -Name 'IsCustomBuild' -Default $false)) {
                $exObj['action'] = 'disable'
                $exObj['defaultAction'] = 'keep'
                $exObj['targetVersion'] = ''
                $exObj['customBuildReason'] = [string](Get-ObjectProperty -Object $ex -Name 'CustomBuildReason' -Default '')
                $customBuildsList.Add($exObj)
            } else {
                $disableList.Add($exObj)
            }
        }
    }

    foreach ($um in @(Get-ObjectProperty -Object $Pack -Name 'unmanagedMods' -Default @() | Where-Object { $_ })) {
        $umName = [string](Get-ObjectProperty -Object $um -Name 'name' -Default '')
        if ([string]::IsNullOrWhiteSpace($umName)) { continue }
        $manualList.Add([ordered]@{
            name = $umName
            kind = [string](Get-ObjectProperty -Object $um -Name 'kind' -Default 'folder')
        })
    }

    foreach ($bm in @(Get-ObjectProperty -Object $Pack -Name 'bundledMods' -Default @() | Where-Object { $_ })) {
        $bId = [string](Get-ObjectProperty -Object $bm -Name 'id' -Default '')
        if ([string]::IsNullOrWhiteSpace($bId)) { continue }
        [void]$packIdSet.Add($bId)
        $bFiles = @(Get-ObjectProperty -Object $bm -Name 'files' -Default @() | Where-Object { $_ })
        $existingMod = $null
        if ($localById.ContainsKey($bId.ToLowerInvariant())) {
            $existingMod = $localById[$bId.ToLowerInvariant()]
        } else {
            $existingMod = @($installed.LocalMods | Where-Object { $_.Id -ieq $bId }) | Select-Object -First 1
        }
        $isInstalled = ($null -ne $existingMod)
        $instVer = if ($isInstalled) { [string](Get-ObjectProperty -Object $existingMod -Name 'Version' -Default '') } else { '' }
        $instDllVer = if ($isInstalled) { [string](Get-ObjectProperty -Object $existingMod -Name 'DllPluginVersion' -Default '') } else { '' }
        $instMetaVer = if ($isInstalled) { [string](Get-ObjectProperty -Object $existingMod -Name 'MetaVersion' -Default '') } else { '' }
        $replacesCustom = $isInstalled -and [bool](Get-ObjectProperty -Object $existingMod -Name 'IsCustomBuild' -Default $false)
        $customReason = if ($replacesCustom) { [string](Get-ObjectProperty -Object $existingMod -Name 'CustomBuildReason' -Default '') } else { '' }
        $bundledModsPlanList.Add([ordered]@{
            id                   = $bId
            displayName          = [string](Get-ObjectProperty -Object $bm -Name 'displayName' -Default $bId)
            source               = [string](Get-ObjectProperty -Object $bm -Name 'source' -Default 'Local')
            type                 = [string](Get-ObjectProperty -Object $bm -Name 'type' -Default 'plugin')
            kind                 = [string](Get-ObjectProperty -Object $bm -Name 'kind' -Default 'folder')
            version              = [string](Get-ObjectProperty -Object $bm -Name 'version' -Default '')
            isCustomBuild        = [bool](Get-ObjectProperty -Object $bm -Name 'isCustomBuild' -Default $false)
            isInstalled          = $isInstalled
            installedVersion     = $instVer
            installedDllVersion  = $instDllVer
            installedMetaVersion = $instMetaVer
            replacesCustomBuild  = $replacesCustom
            customBuildReason    = $customReason
            totalBytes           = [long](Get-ObjectProperty -Object $bm -Name 'totalBytes' -Default 0)
            fileCount            = $bFiles.Count
            fileNames            = [object[]]@($bFiles | ForEach-Object { [string](Get-ObjectProperty -Object $_ -Name 'path' -Default '') })
            defaultAction        = 'skip'
        })
    }

    foreach ($mf in @(Get-ObjectProperty -Object $Pack -Name 'mapFiles' -Default @() | Where-Object { $_ })) {
        $mapFilesPlanList.Add([ordered]@{
            modId        = [string](Get-ObjectProperty -Object $mf -Name 'modId' -Default '')
            relativePath = [string](Get-ObjectProperty -Object $mf -Name 'relativePath' -Default '')
            name         = [string](Get-ObjectProperty -Object $mf -Name 'name' -Default '')
            size         = [long](Get-ObjectProperty -Object $mf -Name 'size' -Default 0)
            sha256       = [string](Get-ObjectProperty -Object $mf -Name 'sha256' -Default '')
        })
    }

    return [ordered]@{
        install       = [object[]]$installList.ToArray()
        versionChange = [object[]]$versionChangeList.ToArray()
        enable        = [object[]]$enableList.ToArray()
        alreadyExact  = [object[]]$alreadyExactList.ToArray()
        disable       = [object[]]$disableList.ToArray()
        customBuilds  = [object[]]$customBuildsList.ToArray()
        bundledMods   = [object[]]$bundledModsPlanList.ToArray()
        mapFiles      = [object[]]$mapFilesPlanList.ToArray()
        manualMods    = [object[]]$manualList.ToArray()
        warnings      = [object[]]$warningsList.ToArray()
    }
}

function Invoke-ModPackApply {
    param(
        [Parameter(Mandatory = $true)]$Pack,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $State = $null,
        [bool]$DisableOthers = $true,
        [scriptblock]$ProgressCallback = $null,
        [switch]$SkipProcessCheck,
        [scriptblock]$LocalAssetResolver = $null,
        [string[]]$ConfirmCustomBuildIds = @(),
        [string]$PackZipPath = '',
        [string[]]$ApprovedBundledIds = @(),
        [string]$PackName = ''
    )
    Assert-ValidModPack -Pack $Pack

    Assert-GameNotRunning -Action 'applying a mod pack' -SkipProcessCheck:$SkipProcessCheck

    $plan = Get-ModPackPlan -Pack $Pack -GameDir $GameDir -Config $Config -DisableOthers $DisableOthers

    $packById = @{}
    foreach ($pm in @(Get-ObjectProperty -Object $Pack -Name 'mods' -Default @() | Where-Object { $_ })) {
        $k = ([string](Get-ObjectProperty -Object $pm -Name 'id' -Default '')).ToLowerInvariant()
        if ($k -and -not $packById.ContainsKey($k)) { $packById[$k] = $pm }
    }

    $scanCfg = [pscustomobject]@{
        nomnomManifestUrl      = Get-ObjectProperty -Object $Config -Name 'nomnomManifestUrl' -Default ''
        includeDisabledPlugins = $true
        pinnedMods             = @(Get-ObjectProperty -Object $Config -Name 'pinnedMods' -Default @())
        modOverrides           = Get-ObjectProperty -Object $Config -Name 'modOverrides' -Default ([pscustomobject]@{})
        githubMods             = @(Get-ObjectProperty -Object $Config -Name 'githubMods' -Default @())
    }
    $localScan = Get-InstalledMods -GameDir $GameDir -Config $scanCfg
    $localById = @{}
    foreach ($lm in (@($localScan.NommMods) + @($localScan.GitHubMods))) {
        $k = $lm.Id.ToLowerInvariant()
        if (-not $localById.ContainsKey($k)) { $localById[$k] = $lm }
    }

    $confirmCustomSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($cid in @($ConfirmCustomBuildIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        [void]$confirmCustomSet.Add([string]$cid)
    }

    # Build ordered work steps:
    # 1. Blueprinter (install/versionChange/enable)
    # 2. Other plugins (install/versionChange/enable)
    # 3. Addons (install/versionChange/enable)
    # 4. Disables (already ordered addons -> plugins -> Blueprinter)
    $workItems = New-Object System.Collections.Generic.List[object]
    $disableWork = New-Object System.Collections.Generic.List[object]
    $unconfirmedCustom = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($plan.install))       { $workItems.Add([pscustomobject]@{ Action = 'install';       Item = $it }) }
    foreach ($it in @($plan.versionChange)) { $workItems.Add([pscustomobject]@{ Action = 'versionChange'; Item = $it }) }
    foreach ($it in @($plan.enable))        { $workItems.Add([pscustomobject]@{ Action = 'enable';        Item = $it }) }
    foreach ($d in @($plan.disable))        { $disableWork.Add($d) }
    foreach ($cb in @($plan.customBuilds)) {
        if ($confirmCustomSet.Contains([string]$cb.id)) {
            if ($cb.action -eq 'disable') {
                $disableWork.Add($cb)
            } elseif ($cb.action -eq 'replaceLocal') {
                $workItems.Add([pscustomobject]@{ Action = 'install'; Item = $cb })
            } else {
                $workItems.Add([pscustomobject]@{ Action = 'versionChange'; Item = $cb })
            }
        } else {
            $unconfirmedCustom.Add($cb)
        }
    }

    $orderedApply = @($workItems | Sort-Object `
        @{ Expression = { if ($_.Item.id -ieq $script:BlueprinterId) { 0 } elseif ($_.Item.type -eq 'addon') { 2 } else { 1 } } }, `
        @{ Expression = { $_.Item.id } })

    $orderedDisables = @($disableWork | Sort-Object `
        @{ Expression = { if ($_.type -eq 'addon') { 0 } elseif ($_.id -ieq $script:BlueprinterId) { 2 } else { 1 } } }, `
        @{ Expression = { $_.id } })

    $allSteps = New-Object System.Collections.Generic.List[object]
    foreach ($w in $orderedApply) { $allSteps.Add($w) }
    foreach ($d in $orderedDisables) { $allSteps.Add([pscustomobject]@{ Action = 'disable'; Item = $d }) }

    $installedOut = New-Object System.Collections.Generic.List[object]
    $versionChangedOut = New-Object System.Collections.Generic.List[object]
    $enabledOut = New-Object System.Collections.Generic.List[object]
    $disabledOut = New-Object System.Collections.Generic.List[object]
    $skippedOut = New-Object System.Collections.Generic.List[object]
    $warningsOut = New-Object System.Collections.Generic.List[string]
    $errorsOut = New-Object System.Collections.Generic.List[object]

    foreach ($ae in @($plan.alreadyExact)) { $skippedOut.Add($ae) }
    foreach ($uc in $unconfirmedCustom) {
        $skippedOut.Add($uc)
        $warningsOut.Add("Kept custom build '$($uc.displayName)' ($($uc.currentVersion)) — confirmation required before changing or disabling it.")
    }
    foreach ($w in @($plan.warnings)) { $warningsOut.Add([string]$w) }

    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $nomnomCache = $null
    $configDirty = $false

    $totalSteps = $allSteps.Count
    $stepIdx = 0

    foreach ($step in $allSteps) {
        $stepIdx++
        $act = $step.Action
        $it = $step.Item
        $modId = [string]$it.id
        $modName = [string]$it.displayName

        if ($null -ne $ProgressCallback) {
            $verb = switch ($act) {
                'install'       { 'Installing' }
                'versionChange' { 'Matching version for' }
                'enable'        { 'Enabling' }
                'disable'       { 'Disabling' }
                default         { 'Processing' }
            }
            & $ProgressCallback ("{0} {1} ({2}/{3})..." -f $verb, $modName, $stepIdx, $totalSteps) $stepIdx $totalSteps $modId
        }

        try {
            if ($act -eq 'enable') {
                $lm = $localById[$modId.ToLowerInvariant()]
                Set-ModEnabledState -Mod $lm -Enable $true -GameDir $GameDir -SkipProcessCheck | Out-Null
                $enabledOut.Add([ordered]@{ id = $modId; displayName = $modName; version = [string]$it.targetVersion })
                continue
            }

            if ($act -eq 'disable') {
                $lm = $localById[$modId.ToLowerInvariant()]
                if ([bool](Get-ObjectProperty -Object $lm -Name 'IsCustomBuild' -Default $false) -and -not $confirmCustomSet.Contains($modId)) {
                    $skippedOut.Add($it)
                    $warningsOut.Add("Kept custom build '$modName' — confirmation required before disabling it.")
                    continue
                }
                if ([bool](Get-ObjectProperty -Object $lm -Name 'IsCustomBuild' -Default $false) -and (Test-Path -LiteralPath $lm.FolderPath)) {
                    $lmGhMeta = if ($lm.Source -eq 'GitHub') { Get-ObjectProperty -Object $lm -Name 'ConfigEntry' -Default $null } else { $null }
                    Backup-ModFolder -ModId $lm.Id -FolderPath $lm.FolderPath -MaxBackups $Config.maxBackupsPerMod -GitHubMetadata $lmGhMeta | Out-Null
                }
                Set-ModEnabledState -Mod $lm -Enable $false -GameDir $GameDir -SkipProcessCheck | Out-Null
                $disabledOut.Add([ordered]@{ id = $modId; displayName = $modName })
                continue
            }

            # Action is 'install' or 'versionChange'
            $pm = $packById[$modId.ToLowerInvariant()]
            $pmSource = [string](Get-ObjectProperty -Object $pm -Name 'source' -Default 'NOMM')
            $pmType = [string](Get-ObjectProperty -Object $pm -Name 'type' -Default 'plugin')
            $pmVer = [string](Get-ObjectProperty -Object $pm -Name 'version' -Default '0.0.0')
            $pmFileName = [string](Get-ObjectProperty -Object $pm -Name 'fileName' -Default '')
            $pmUrl = [string](Get-ObjectProperty -Object $pm -Name 'downloadUrl' -Default '')
            $pmRepo = [string](Get-ObjectProperty -Object $pm -Name 'repo' -Default '')
            $pmCat = [string](Get-ObjectProperty -Object $pm -Name 'category' -Default 'release')
            $pmPre = [bool](Get-ObjectProperty -Object $pm -Name 'includePrereleases' -Default $false)
            $pmPattern = [string](Get-ObjectProperty -Object $pm -Name 'assetPattern' -Default '')
            $pmExtendsId = [string](Get-ObjectProperty -Object $pm -Name 'extendsId' -Default '')
            $isAddon = ($pmType -eq 'addon') -or ($pmExtendsId -ieq $script:BlueprinterId)

            $assetPath = $null
            $cleanupAsset = $false
            $actualFileName = $pmFileName
            $actualVersion = $pmVer
            $actualUrl = $pmUrl

            if ($null -ne $LocalAssetResolver) {
                $resolved = & $LocalAssetResolver $pm
                $assetPath = [string]$resolved.Path
                if (Get-ObjectProperty -Object $resolved -Name 'FileName') { $actualFileName = [string]$resolved.FileName }
                if (Get-ObjectProperty -Object $resolved -Name 'Version') { $actualVersion = [string]$resolved.Version }
                if (Get-ObjectProperty -Object $resolved -Name 'DownloadUrl') { $actualUrl = [string]$resolved.DownloadUrl }
                if ([bool](Get-ObjectProperty -Object $resolved -Name 'UsedFallback' -Default $false)) {
                    $warningsOut.Add("${modName}: exact version $pmVer unavailable; installed fallback $actualVersion.")
                }
            } else {
                $downloadedExact = $false
                if ($pmUrl -match '^https?://') {
                    if ([string]::IsNullOrWhiteSpace($actualFileName)) {
                        try { $actualFileName = [System.IO.Path]::GetFileName(([System.Uri]$pmUrl).AbsolutePath) } catch { }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($actualFileName)) {
                        $tmpExact = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-mp-{0}-{1}" -f [guid]::NewGuid().ToString('N'), (Get-SafeFileName -Name $actualFileName))
                        try {
                            Invoke-DownloadFile -Url $pmUrl -DestinationPath $tmpExact
                            $assetPath = $tmpExact
                            $cleanupAsset = $true
                            $downloadedExact = $true
                        } catch {
                            if (Test-Path -LiteralPath $tmpExact) { Remove-Item -LiteralPath $tmpExact -Force -ErrorAction SilentlyContinue }
                        }
                    }
                }

                if (-not $downloadedExact) {
                    $pmIsCustom = [bool](Get-ObjectProperty -Object $pm -Name 'isCustomBuild' -Default $false)
                    if ($pmIsCustom) {
                        throw "Custom build '$modName' ($pmVer) could not be downloaded from its verified link — get this from your friend."
                    }
                    # Fallback 1: NOMNOM catalog latest
                    $fbUrl = ''
                    $fbFile = ''
                    $fbVer = ''
                    if ($pmSource -eq 'NOMM' -and $null -ne $State) {
                        if ($null -eq $nomnomCache) {
                            $nomnomCache = Get-NomnomIndex -Config $Config -State $State -Quiet
                        }
                        if ($null -ne $nomnomCache -and $nomnomCache.ById.ContainsKey($modId.ToLowerInvariant())) {
                            $nRec = $nomnomCache.ById[$modId.ToLowerInvariant()]
                            $art = if ($pmPre -and $null -ne $nRec.LatestAny) { $nRec.LatestAny } elseif ($null -ne $nRec.LatestStable) { $nRec.LatestStable } else { $nRec.LatestAny }
                            if ($null -ne $art) {
                                $fbUrl = [string](Get-ObjectProperty -Object $art -Name 'downloadUrl' -Default '')
                                $fbFile = [string](Get-ObjectProperty -Object $art -Name 'fileName' -Default '')
                                $fbVer = [string](Get-ObjectProperty -Object $art -Name 'version' -Default $pmVer)
                            }
                        }
                    }
                    # Fallback 2: GitHub latest release
                    $ghFallbackErr = ''
                    if ([string]::IsNullOrWhiteSpace($fbUrl) -and -not [string]::IsNullOrWhiteSpace($pmRepo) -and $null -ne $State) {
                        $gh = ConvertFrom-GitHubUrl -InputUrl $pmRepo
                        if ($null -ne $gh) {
                            $rel = Get-LatestGitHubRelease -Owner $gh.Owner -Repo $gh.Repo -IncludePrereleases $pmPre -State $State
                            if ($null -ne $rel) {
                                $relErr = [string](Get-ObjectProperty -Object $rel -Name 'Error' -Default '')
                                if (-not [string]::IsNullOrWhiteSpace($relErr)) {
                                    $ghFallbackErr = $relErr
                                } else {
                                    $relAssets = @(Get-ObjectProperty -Object $rel -Name 'Assets' -Default @())
                                    $sel = Select-ReleaseAsset -Assets $relAssets -ModType $(if ($isAddon) { 'addon' } else { 'plugin' }) -ExistingFileName $pmFileName -AssetPattern $pmPattern
                                    if ($null -ne $sel -and $null -ne $sel.Selected) {
                                        $fbUrl = [string]$sel.Selected.Url
                                        $fbFile = [string]$sel.Selected.Name
                                        $fbVer = [string](Get-ObjectProperty -Object $rel -Name 'Version' -Default $pmVer)
                                    }
                                }
                            }
                        }
                    }
                    if ($fbUrl -notmatch '^https?://') {
                        if (-not [string]::IsNullOrWhiteSpace($ghFallbackErr)) {
                            throw "Could not download exact version ($pmVer) for '$modName', and GitHub fallback failed: $ghFallbackErr"
                        }
                        throw "Could not download exact version ($pmVer) or find a fallback release for '$modName'."
                    }
                    if ([string]::IsNullOrWhiteSpace($fbFile)) {
                        try { $fbFile = [System.IO.Path]::GetFileName(([System.Uri]$fbUrl).AbsolutePath) } catch { }
                    }
                    $tmpFb = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-mp-{0}-{1}" -f [guid]::NewGuid().ToString('N'), (Get-SafeFileName -Name $fbFile))
                    Invoke-DownloadFile -Url $fbUrl -DestinationPath $tmpFb
                    $assetPath = $tmpFb
                    $cleanupAsset = $true
                    $actualFileName = $fbFile
                    $actualVersion = $fbVer
                    $actualUrl = $fbUrl
                    if ((Compare-ModVersion -VersionA $actualVersion -VersionB $pmVer) -ne 0) {
                        $warningsOut.Add("${modName}: exact version $pmVer unavailable; installed fallback $actualVersion.")
                    }
                }
            }

            try {
                # Check downloaded asset DLL version against pack version before touching installed mod
                $verCheck = Test-AssetVersionMismatch `
                    -ExpectedVersion $actualVersion `
                    -AssetPath $assetPath `
                    -AssetFileName $actualFileName `
                    -DownloadUrl $actualUrl `
                    -ModId $modId `
                    -IsAddon $isAddon `
                    -GameDir $GameDir
                if ($verCheck.Blocked) {
                    throw $verCheck.Reason
                }

                $targetRoot = if ($isAddon) { $addonsDir } else { $pluginsDir }
                $targetFolder = Join-Path $targetRoot $modId
                $backupPath = ''
                if ($act -eq 'versionChange' -and $localById.ContainsKey($modId.ToLowerInvariant())) {
                    $lm = $localById[$modId.ToLowerInvariant()]
                    if (Test-Path -LiteralPath $lm.FolderPath -PathType Container) {
                        $lmGhMeta = if ($lm.Source -eq 'GitHub') { Get-ObjectProperty -Object $lm -Name 'ConfigEntry' -Default $null } else { $null }
                        $backupPath = [string](Backup-ModFolder -ModId $lm.Id -FolderPath $lm.FolderPath -MaxBackups $Config.maxBackupsPerMod -GitHubMetadata $lmGhMeta)
                        if ([string]::IsNullOrWhiteSpace($backupPath)) {
                            throw "Failed to create backup before updating '$($lm.Id)'."
                        }
                    }
                    if ($lm.Location -eq 'disabled') {
                        Set-ModEnabledState -Mod $lm -Enable $true -GameDir $GameDir -SkipProcessCheck | Out-Null
                    }
                } elseif (Test-Path -LiteralPath $targetFolder -PathType Container) {
                    if (-not $confirmCustomSet.Contains($modId)) {
                        $skippedOut.Add($it)
                        $warningsOut.Add("Kept existing folder '$modName' (no meta.json) — confirmation required before replacing it.")
                        continue
                    }
                    $backupPath = [string](Backup-ModFolder -ModId $modId -FolderPath $targetFolder -MaxBackups $Config.maxBackupsPerMod)
                    if ([string]::IsNullOrWhiteSpace($backupPath)) {
                        throw "Failed to create backup before replacing '$modId'."
                    }
                }

                Assert-GameNotRunning -Action 'applying a mod pack' -SkipProcessCheck:$SkipProcessCheck
                $installNotices = New-Object System.Collections.Generic.List[string]
                $hash = Install-ModAsset -AssetPath $assetPath -AssetFileName $actualFileName -TargetFolder $targetFolder -ModId $modId -BackupPath $backupPath -Notices $installNotices
                foreach ($n in $installNotices) { $warningsOut.Add("${modName}: $n") }

                if ($pmSource -eq 'GitHub') {
                    $existingGh = @($Config.githubMods | Where-Object { $_ -and $_.name -ine $modId })
                    $newGhEntry = [pscustomobject]@{
                        name               = $modId
                        repo               = $pmRepo
                        type               = if ($isAddon) { 'addon' } else { 'plugin' }
                        includePrereleases = $pmPre
                        assetPattern       = $pmPattern
                        installedVersion   = $actualVersion
                        installedAsset     = $actualFileName
                        downloadUrl        = $actualUrl
                    }
                    $Config.githubMods = @($existingGh) + @($newGhEntry)
                    $configDirty = $true
                } else {
                    $extObj = if ($isAddon) { [ordered]@{ id = $script:BlueprinterId; version = $null } } else { $null }
                    $metaJson = ConvertTo-NommMetaJson `
                        -Id $modId `
                        -FileName $actualFileName `
                        -Version $actualVersion `
                        -Category $(if ($pmPre -or (Test-IsPreReleaseCategory -Category $pmCat)) { 'preRelease' } else { 'release' }) `
                        -Type $(if ($isAddon) { 'addon' } else { 'plugin' }) `
                        -GameVersion $null `
                        -DownloadUrl $actualUrl `
                        -Hash $hash `
                        -Extends $extObj `
                        -Dependencies @() `
                        -Incompatibilities @()
                    Write-Utf8NoBom -Path (Join-Path $targetFolder 'meta.json') -Content $metaJson

                    if (-not [string]::IsNullOrWhiteSpace($pmPattern) -or $pmPre) {
                        Set-ModOverride -Config $Config -ModId $modId -Updates @{
                            includePrereleases = $pmPre
                            assetPattern       = $(if ([string]::IsNullOrWhiteSpace($pmPattern)) { $null } else { $pmPattern })
                        }
                        $configDirty = $true
                    }
                }

                if ($act -eq 'install') {
                    $installedOut.Add([ordered]@{ id = $modId; displayName = $modName; version = $actualVersion })
                } else {
                    $versionChangedOut.Add([ordered]@{ id = $modId; displayName = $modName; fromVersion = [string]$it.currentVersion; toVersion = $actualVersion })
                }
                $keptRes = Restore-KeptMaps -ModId $modId -TargetFolder $targetFolder
                if (-not [string]::IsNullOrWhiteSpace($keptRes.Message)) { $warningsOut.Add("${modName}: $($keptRes.Message)") }
                if (-not [string]::IsNullOrWhiteSpace($keptRes.Warning)) { $warningsOut.Add("${modName}: $($keptRes.Warning)") }
            } finally {
                if ($cleanupAsset -and $assetPath -and (Test-Path -LiteralPath $assetPath)) {
                    Remove-Item -LiteralPath $assetPath -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {
            $errorsOut.Add([ordered]@{ id = $modId; displayName = $modName; action = $act; error = $_.Exception.Message })
        }
    }

    if ($configDirty) {
        Save-Config -Config $Config
    }

    # Handle bundled local/custom mods from schemaVersion 2 zip (explicit approval required per mod)
    $approvedBundledSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($bid in @($ApprovedBundledIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        [void]$approvedBundledSet.Add([string]$bid)
    }
    $bundledManifestItems = @(Get-ObjectProperty -Object $Pack -Name 'bundledMods' -Default @() | Where-Object { $_ })
    if ($bundledManifestItems.Count -gt 0) {
        $toInstallBundled = New-Object System.Collections.Generic.List[object]
        foreach ($bm in $bundledManifestItems) {
            $bId = [string](Get-ObjectProperty -Object $bm -Name 'id' -Default '')
            $bName = [string](Get-ObjectProperty -Object $bm -Name 'displayName' -Default $bId)
            if ($approvedBundledSet.Contains($bId)) {
                $existingLocal = if ($localById.ContainsKey($bId.ToLowerInvariant())) { $localById[$bId.ToLowerInvariant()] } else { $null }
                if ($null -ne $existingLocal -and [bool](Get-ObjectProperty -Object $existingLocal -Name 'IsCustomBuild' -Default $false) -and -not $confirmCustomSet.Contains($bId)) {
                    $skippedOut.Add([ordered]@{ id = $bId; displayName = $bName; reason = 'Replaces custom build without confirmation' })
                    $warningsOut.Add("Kept custom build '$bName' ($($existingLocal.Version)) — replacing it with a bundled mod requires confirmCustomBuild confirmation.")
                    continue
                }
                $toInstallBundled.Add($bm)
            } else {
                $skippedOut.Add([ordered]@{ id = $bId; displayName = $bName; reason = 'Bundled mod not approved' })
                $warningsOut.Add("Skipped bundled mod '$bName' — explicit approval is required before installing bundled files.")
            }
        }
        if ($toInstallBundled.Count -gt 0) {
            if ([string]::IsNullOrWhiteSpace($PackZipPath) -or -not (Test-Path -LiteralPath $PackZipPath -PathType Leaf)) {
                throw 'Bundled mods were approved, but the mod pack .zip file is not available.'
            }
            # Validate all hashes & paths in the zip before extracting anything
            Read-ModPackZip -ZipPath $PackZipPath | Out-Null

            $zip = [System.IO.Compression.ZipFile]::OpenRead($PackZipPath)
            try {
                $entryMap = @{}
                foreach ($e in $zip.Entries) {
                    $norm = ($e.FullName -replace '\\', '/')
                    if (-not $norm.EndsWith('/')) { $entryMap[$norm.ToLowerInvariant()] = $e }
                }

                foreach ($bm in $toInstallBundled) {
                    $bId = [string](Get-ObjectProperty -Object $bm -Name 'id' -Default '')
                    $bName = [string](Get-ObjectProperty -Object $bm -Name 'displayName' -Default $bId)
                    $bType = [string](Get-ObjectProperty -Object $bm -Name 'type' -Default 'plugin')
                    $bKind = [string](Get-ObjectProperty -Object $bm -Name 'kind' -Default 'folder')
                    $bVer = [string](Get-ObjectProperty -Object $bm -Name 'version' -Default 'local')
                    $bFiles = @(Get-ObjectProperty -Object $bm -Name 'files' -Default @() | Where-Object { $_ })

                    try {
                        $targetRoot = if ($bType -eq 'addon') { $addonsDir } else { $pluginsDir }
                        if (-not (Test-Path -LiteralPath $targetRoot)) {
                            New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
                        }
                        if ($bKind -eq 'file') {
                            $f = $bFiles[0]
                            $relPath = [string]$f.path
                            if (-not (Test-IsSafeRelativePath -RelPath $relPath) -or $relPath -match '[/\\]') {
                                throw "Unsafe loose file path '$relPath'."
                            }
                            $destFile = Join-Path $targetRoot $relPath
                            $fullDest = [System.IO.Path]::GetFullPath($destFile)
                            $fullRoot = [System.IO.Path]::GetFullPath($targetRoot)
                            if (-not $fullDest.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                                throw "Blocked path outside target folder: '$relPath'."
                            }
                            if (Test-Path -LiteralPath $destFile -PathType Leaf) {
                                $bFileBackup = [string](Backup-ModFolder -ModId $bId -FolderPath $destFile -MaxBackups $Config.maxBackupsPerMod)
                                if ([string]::IsNullOrWhiteSpace($bFileBackup)) {
                                    throw "Failed to create backup before replacing '$bId'."
                                }
                            }
                            $zipKey = ("local-mods/$bId/$relPath").ToLowerInvariant()
                            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entryMap[$zipKey], $destFile, $true)
                            $installedOut.Add([ordered]@{ id = $bId; displayName = $bName; version = $bVer; bundled = $true })
                        } else {
                            $targetFolder = Join-Path $targetRoot $bId
                            $fullFolder = [System.IO.Path]::GetFullPath($targetFolder)
                            $fullRoot = [System.IO.Path]::GetFullPath($targetRoot)
                            if (-not $fullFolder.StartsWith($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                                throw "Blocked mod folder outside target root: '$bId'."
                            }
                            $existed = Test-Path -LiteralPath $targetFolder -PathType Container
                            $bBackup = ''
                            if ($existed) {
                                $bBackup = [string](Backup-ModFolder -ModId $bId -FolderPath $targetFolder -MaxBackups $Config.maxBackupsPerMod)
                                if ([string]::IsNullOrWhiteSpace($bBackup)) {
                                    throw "Failed to create backup before replacing '$bId'."
                                }
                            } else {
                                New-Item -ItemType Directory -Path $targetFolder -Force | Out-Null
                            }
                            $bCleared = $false
                            try {
                                if ($existed) {
                                    $bCleared = $true
                                    Clear-ModPayload -TargetFolder $targetFolder -ModId $bId
                                }
                                foreach ($f in $bFiles) {
                                    $relPath = ([string]$f.path) -replace '\\', '/'
                                    if (-not (Test-IsSafeRelativePath -RelPath $relPath)) {
                                        throw "Unsafe bundled file path '$relPath'."
                                    }
                                    $destPath = Join-Path $targetFolder ($relPath -replace '/', '\')
                                    $fullDest = [System.IO.Path]::GetFullPath($destPath)
                                    if (-not $fullDest.StartsWith($fullFolder, [System.StringComparison]::OrdinalIgnoreCase)) {
                                        throw "Blocked path outside target folder: '$relPath'."
                                    }
                                    $zipKey = ("local-mods/$bId/$relPath").ToLowerInvariant()
                                    if ([System.IO.Path]::GetExtension($destPath) -ieq '.cfg' -and (Test-Path -LiteralPath $destPath -PathType Leaf)) {
                                        $tmpCfg = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-bcfg-" + [guid]::NewGuid().ToString('N') + '.cfg')
                                        try {
                                            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entryMap[$zipKey], $tmpCfg, $true)
                                            if ((Get-Sha256HashString -FilePath $destPath) -ne (Get-Sha256HashString -FilePath $tmpCfg)) {
                                                Copy-Item -LiteralPath $tmpCfg -Destination "$destPath.new" -Force
                                                $warningsOut.Add("${bName}: Preserved existing '$relPath'; saved new package config as '$relPath.new'.")
                                            }
                                        } finally {
                                            if (Test-Path -LiteralPath $tmpCfg) { Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue }
                                        }
                                        continue
                                    }
                                    $destParent = Split-Path -Parent $destPath
                                    if (-not (Test-Path -LiteralPath $destParent)) {
                                        New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                                    }
                                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entryMap[$zipKey], $destPath, $true)
                                }
                            } catch {
                                $bOrigErr = $_.Exception.Message
                                if ($bCleared -and $existed -and -not [string]::IsNullOrWhiteSpace($bBackup)) {
                                    $bRestoreFailed = New-Object System.Collections.Generic.List[string]
                                    try { Restore-ModBackup -ModId $bId -BackupPath $bBackup -TargetFolder $targetFolder -ContinueOnLocked -FailedItems $bRestoreFailed } catch { }
                                    if ($bRestoreFailed.Count -gt 0) {
                                        throw "$bOrigErr (Previous version restored except locked item(s): $($bRestoreFailed -join ', '))"
                                    }
                                }
                                throw
                            }
                            if ($existed) {
                                $versionChangedOut.Add([ordered]@{ id = $bId; displayName = $bName; fromVersion = 'existing'; toVersion = $bVer; bundled = $true })
                            } else {
                                $installedOut.Add([ordered]@{ id = $bId; displayName = $bName; version = $bVer; bundled = $true })
                            }
                            $bKeptRes = Restore-KeptMaps -ModId $bId -TargetFolder $targetFolder
                            if (-not [string]::IsNullOrWhiteSpace($bKeptRes.Message)) { $warningsOut.Add("${bName}: $($bKeptRes.Message)") }
                            if (-not [string]::IsNullOrWhiteSpace($bKeptRes.Warning)) { $warningsOut.Add("${bName}: $($bKeptRes.Warning)") }
                        }
                    } catch {
                        $errorsOut.Add([ordered]@{ id = $bId; displayName = $bName; action = 'bundled'; error = $_.Exception.Message })
                    }
                }
            } finally {
                $zip.Dispose()
            }
        }
    }

    $impLogEntries = New-Object System.Collections.Generic.List[object]
    foreach ($x in $installedOut)      { $impLogEntries.Add([ordered]@{ id = [string]$x['id']; oldVersion = 'none'; newVersion = [string]$x['version']; result = 'installed' }) }
    foreach ($x in $versionChangedOut) { $impLogEntries.Add([ordered]@{ id = [string]$x['id']; oldVersion = [string]$x['fromVersion']; newVersion = [string]$x['toVersion']; result = 'versionChanged' }) }
    foreach ($x in $enabledOut)        { $impLogEntries.Add([ordered]@{ id = [string]$x['id']; oldVersion = [string]$x['version']; newVersion = [string]$x['version']; result = 'enabled' }) }
    foreach ($x in $disabledOut)       { $impLogEntries.Add([ordered]@{ id = [string]$x['id']; oldVersion = 'enabled'; newVersion = 'disabled'; result = 'disabled' }) }
    foreach ($x in $errorsOut)         { $impLogEntries.Add([ordered]@{ id = [string]$x['id']; oldVersion = '-'; newVersion = '-'; result = "error: $($x['error'])" }) }
    $logPackName = if (-not [string]::IsNullOrWhiteSpace($PackName)) { $PackName } elseif (-not [string]::IsNullOrWhiteSpace($PackZipPath)) { [System.IO.Path]::GetFileName($PackZipPath) } else { 'modpack.json' }
    Write-ModPackLog -Action 'import' -PackName $logPackName -Entries @($impLogEntries.ToArray())

    return [ordered]@{
        installed      = [object[]]$installedOut.ToArray()
        versionChanged = [object[]]$versionChangedOut.ToArray()
        enabled        = [object[]]$enabledOut.ToArray()
        disabled       = [object[]]$disabledOut.ToArray()
        skipped        = [object[]]$skippedOut.ToArray()
        warnings       = [object[]]$warningsOut.ToArray()
        errors         = [object[]]$errorsOut.ToArray()
    }
}

# ============================================================================
# Core Workflows
# ============================================================================
function Invoke-ModScan {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [switch]$Quiet,
        [scriptblock]$ProgressCallback = $null
    )
    if (-not $Quiet) {
        Write-Host 'Fetching NOMNOM registry...' -ForegroundColor DarkCyan
    }
    if ($null -ne $ProgressCallback) {
        & $ProgressCallback 'Fetching NOMNOM catalog...' 0 0 ''
    }
    $nomnom = Get-NomnomIndex -Config $Config -State $State -Quiet:$Quiet
    $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $Config -NomnomIndex $nomnom

    $results = @()
    $allManaged = @($installed.GitHubMods) + @($installed.NommMods)
    $idx = 0
    foreach ($mod in $allManaged) {
        $idx++
        if (-not $Quiet) {
            Write-Progress -Activity 'Checking GitHub Releases' -Status "$($mod.Id) ($idx/$($allManaged.Count))" -PercentComplete ([Math]::Round(($idx / [Math]::Max(1, $allManaged.Count)) * 100))
        }
        if ($null -ne $ProgressCallback) {
            & $ProgressCallback ("Checking {0} ({1}/{2})..." -f $mod.Id, $idx, $allManaged.Count) $idx $allManaged.Count $mod.Id
        }

        $nomnomVer = ''
        $nomnomRec = $null
        if ($mod.Source -eq 'NOMM' -and $nomnom.ById.ContainsKey($mod.Id.ToLowerInvariant())) {
            $nomnomRec = $nomnom.ById[$mod.Id.ToLowerInvariant()]
        } elseif ($mod.RepoKey -and $nomnom.ByRepo.ContainsKey($mod.RepoKey)) {
            $nomnomRec = @($nomnom.ByRepo[$mod.RepoKey])[0]
        }
        if ($null -ne $nomnomRec) {
            $nArt = if ($mod.IncludePrereleases -and $null -ne $nomnomRec.LatestAny) { $nomnomRec.LatestAny } elseif ($null -ne $nomnomRec.LatestStable) { $nomnomRec.LatestStable } else { $nomnomRec.LatestAny }
            if ($null -ne $nArt) { $nomnomVer = [string]$nArt.version }
        }

        # Check if GitHub-only mod is now in NOMNOM
        if ($mod.Source -eq 'GitHub' -and $null -ne $nomnomRec -and $Config.autoHandoffToNomm) {
            $results += [pscustomobject]@{
                Mod           = $mod
                NomnomRecord  = $nomnomRec
                NomnomVersion = $nomnomVer
                GitHubVersion = ''
                GitHubRelease = $null
                Status        = 'NOMM-HANDOFF'
                Error         = $null
            }
            continue
        }

        if ($mod.IsPinned) {
            $results += [pscustomobject]@{
                Mod           = $mod
                NomnomRecord  = $nomnomRec
                NomnomVersion = $nomnomVer
                GitHubVersion = '-'
                GitHubRelease = $null
                Status        = 'PINNED'
                Error         = $null
            }
            continue
        }

        if (-not $mod.GitHubOwner -or -not $mod.GitHubRepoName) {
            $results += [pscustomobject]@{
                Mod           = $mod
                NomnomRecord  = $nomnomRec
                NomnomVersion = $nomnomVer
                GitHubVersion = '-'
                GitHubRelease = $null
                Status        = 'NO-REPO'
                Error         = 'No GitHub repo URL found'
            }
            continue
        }

        $ghRel = Get-LatestGitHubRelease -Owner $mod.GitHubOwner -Repo $mod.GitHubRepoName -State $State -IncludePrereleases $mod.IncludePrereleases
        if ($null -ne $ghRel.Error) {
            $results += [pscustomobject]@{
                Mod           = $mod
                NomnomRecord  = $nomnomRec
                NomnomVersion = $nomnomVer
                GitHubVersion = 'err'
                GitHubRelease = $null
                Status        = 'ERROR'
                Error         = $ghRel.Error
            }
            continue
        }

        $cmp = Compare-ModVersion -VersionA $ghRel.Version -VersionB $mod.Version
        $status = if ($cmp -gt 0) { 'UPDATE' } else { 'UP-TO-DATE' }
        $results += [pscustomobject]@{
            Mod           = $mod
            NomnomRecord  = $nomnomRec
            NomnomVersion = $nomnomVer
            GitHubVersion = $ghRel.Version
            GitHubRelease = $ghRel
            Status        = $status
            Error         = $null
        }
    }
    foreach ($localMod in @($installed.LocalMods)) {
        $results += [pscustomobject]@{
            Mod           = $localMod
            NomnomRecord  = $null
            NomnomVersion = ''
            GitHubVersion = '-'
            GitHubRelease = $null
            Status        = 'LOCAL'
            Error         = $null
        }
    }
    if (-not $Quiet) {
        Write-Progress -Activity 'Checking GitHub Releases' -Completed
    }
    Save-State -State $State

    return [pscustomobject]@{
        Items         = $results
        UnmanagedMods = $installed.UnmanagedMods
        NomnomCount   = $nomnom.Count
        NomnomIndex   = $nomnom
    }
}

function Show-StatusView {
    param($ScanResult)
    Write-Host ''
    Write-Host ("=== Mod Status (NOMNOM catalog: {0} mods) ===" -f $ScanResult.NomnomCount) -ForegroundColor Cyan
    if ($null -ne $script:LastRateLimit.Remaining) {
        Write-Host ("GitHub API rate limit remaining: {0}/{1}" -f $script:LastRateLimit.Remaining, $script:LastRateLimit.Limit) -ForegroundColor DarkGray
    }
    Write-Host ''

    $fmt = '{0,-30} {1,-14} {2,-10} {3,-10} {4,-10} {5}'
    Write-Host ($fmt -f 'Mod', 'Location', 'Installed', 'NOMNOM', 'GitHub', 'Status') -ForegroundColor White
    Write-Host ('-' * 96) -ForegroundColor DarkGray

    foreach ($r in $ScanResult.Items) {
        $m = $r.Mod
        $locShort = switch ($m.Location) {
            'enabled-plugin' { if ($m.Source -eq 'GitHub') { 'plugin (GH)' } elseif ($m.Source -eq 'Local') { 'plugin (Local)' } else { 'plugin' } }
            'enabled-addon'  { if ($m.Source -eq 'GitHub') { 'addon (GH)' } elseif ($m.Source -eq 'Local') { 'addon (Local)' } else { 'addon' } }
            'disabled'       { if ($m.Source -eq 'Local') { 'disabled (Local)' } else { 'disabled' } }
            default          { $m.Location }
        }
        $nVer = if ($r.NomnomVersion) { $r.NomnomVersion } else { '-' }
        $gVer = if ($r.GitHubVersion) { $r.GitHubVersion } else { '-' }
        $color = switch ($r.Status) {
            'UPDATE'       { 'Green' }
            'NOMM-HANDOFF' { 'Magenta' }
            'UP-TO-DATE'   { 'Gray' }
            'PINNED'       { 'Yellow' }
            'LOCAL'        { 'Cyan' }
            'ERROR'        { 'Red' }
            default        { 'DarkYellow' }
        }
        $statusText = if ($r.Status -eq 'ERROR' -and $r.Error) { "ERROR: $($r.Error)" } else { $r.Status }
        if ([bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false)) {
            $statusText = "$statusText [CUSTOM BUILD]"
        }
        $nameDisp = if ($m.Id.Length -gt 29) { $m.Id.Substring(0, 26) + '...' } else { $m.Id }
        $instVer = if ($m.Version) { $m.Version } else { '-' }
        Write-Host ($fmt -f $nameDisp, $locShort, $instVer, $nVer, $gVer, $statusText) -ForegroundColor $color
    }
    Write-Host ''
}

function Invoke-UpdateWorkflow {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [switch]$AutoYes,
        [switch]$IsDryRun
    )
    $scan = Invoke-ModScan -Config $Config -State $State
    $handoffs = @($scan.Items | Where-Object { $_.Status -eq 'NOMM-HANDOFF' })
    $updates = @($scan.Items | Where-Object { $_.Status -eq 'UPDATE' })
    $errors = @($scan.Items | Where-Object { $_.Status -eq 'ERROR' })

    Write-Host ''
    if ($null -ne $script:LastRateLimit.Remaining) {
        Write-Host ("GitHub API rate limit remaining: {0}/{1}" -f $script:LastRateLimit.Remaining, $script:LastRateLimit.Limit) -ForegroundColor DarkGray
    }

    if ($handoffs.Count -eq 0 -and $updates.Count -eq 0) {
        Write-Host 'All checked mods are up to date!' -ForegroundColor Green
        if ($errors.Count -gt 0) {
            Write-Host ("({0} mod(s) had errors — run Status for details.)" -f $errors.Count) -ForegroundColor Yellow
        }
        return
    }

    $actionable = @()
    foreach ($h in $handoffs) { $actionable += $h }
    foreach ($u in $updates) { $actionable += $u }

    Write-Host ''
    Write-Host '=== Available Actions ===' -ForegroundColor Cyan
    for ($i = 0; $i -lt $actionable.Count; $i++) {
        $item = $actionable[$i]
        $m = $item.Mod
        $customTag = if ([bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false)) { ' [CUSTOM BUILD]' } else { '' }
        if ($item.Status -eq 'NOMM-HANDOFF') {
            $nVer = if ($item.NomnomVersion) { $item.NomnomVersion } else { $m.Version }
            Write-Host ("  [{0}] HANDOFF  {1} -> NOMM id '{2}' (local {3}, NOMNOM {4}){5}" -f ($i + 1), $m.Id, $item.NomnomRecord.Id, $m.Version, $nVer, $customTag) -ForegroundColor Magenta
        } else {
            $preTag = if ($item.GitHubRelease.IsPre) { ' [pre]' } else { '' }
            Write-Host ("  [{0}] UPDATE   {1} ({2}): {3} -> {4}{5}{6}" -f ($i + 1), $m.Id, $m.Location, $m.Version, $item.GitHubVersion, $preTag, $customTag) -ForegroundColor Green
        }
    }
    if ($errors.Count -gt 0) {
        Write-Host ''
        Write-Host ("Note: {0} mod(s) could not be checked due to errors." -f $errors.Count) -ForegroundColor Yellow
    }

    if ($IsDryRun) {
        Write-Host ''
        Write-Host '[DryRun] No files were modified.' -ForegroundColor Yellow
        return
    }

    $selected = @()
    if ($AutoYes) {
        foreach ($a in $actionable) {
            if ([bool](Get-ObjectProperty -Object $a.Mod -Name 'IsCustomBuild' -Default $false)) {
                Write-Host ("  Skipping custom build '{0}' ({1}) — explicit confirmation required." -f $a.Mod.Id, $a.Mod.Version) -ForegroundColor Yellow
            } else {
                $selected += $a
            }
        }
    } else {
        Write-Host ''
        $ans = Read-Host 'Apply actions? [Y] Update all (skips custom builds) / [S] Select specific / [N] Cancel'
        switch ($ans.Trim().ToUpperInvariant()) {
            'Y' {
                foreach ($a in $actionable) {
                    if ([bool](Get-ObjectProperty -Object $a.Mod -Name 'IsCustomBuild' -Default $false)) {
                        Write-Host ("  Skipping custom build '{0}' ({1}) — use [S] to confirm overwriting it." -f $a.Mod.Id, $a.Mod.Version) -ForegroundColor Yellow
                    } else {
                        $selected += $a
                    }
                }
            }
            'S' {
                $picks = Read-Host 'Enter numbers separated by commas (e.g. 1,3)'
                foreach ($tok in ($picks -split ',')) {
                    $n = 0
                    if ([int]::TryParse($tok.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $actionable.Count) {
                        $picked = $actionable[$n - 1]
                        if ([bool](Get-ObjectProperty -Object $picked.Mod -Name 'IsCustomBuild' -Default $false)) {
                            $confirmCustom = Read-Host ("'{0}' is a custom build ({1}). Overwrite with official {2}? [y/N]" -f $picked.Mod.Id, $picked.Mod.CustomBuildReason, $picked.GitHubVersion)
                            if ($confirmCustom.Trim().ToUpperInvariant() -ne 'Y') {
                                Write-Host ("  Skipped custom build '{0}'." -f $picked.Mod.Id) -ForegroundColor Yellow
                                continue
                            }
                        }
                        $selected += $picked
                    }
                }
            }
            default {
                Write-Host 'Cancelled.' -ForegroundColor DarkGray
                return
            }
        }
    }

    foreach ($item in $selected) {
        $m = $item.Mod
        try {
            if ($item.Status -eq 'NOMM-HANDOFF') {
                Write-Host ("Migrating '{0}' to NOMM '{1}'..." -f $m.Id, $item.NomnomRecord.Id) -ForegroundColor Magenta
                $res = Invoke-NommHandoff -GitHubMod $m -NomnomRecord $item.NomnomRecord -GameDir $script:ResolvedGameDir -Config $Config -MaxBackups $Config.maxBackupsPerMod
                $note = if ($res.Upgraded) { "upgraded to $($res.Version)" } else { "kept newer local version $($res.Version)" }
                if ([bool](Get-ObjectProperty -Object $res -Name 'KeptDisabled' -Default $false)) { $note = "$note, kept disabled" }
                Write-Host ("  Done! Handed off to NOMM ({0})." -f $note) -ForegroundColor Green
                Write-AppLog -Message "Handoff $($m.Id) -> $($res.NommId) ($note)"
            } else {
                $rel = $item.GitHubRelease
                $sel = Select-ReleaseAsset -Assets $rel.Assets -ModType $m.Type -ExistingFileName $m.FileName -AssetPattern $m.AssetPattern -Interactive:(-not $AutoYes)
                if ($null -eq $sel.Selected) {
                    Write-Host ("  Skipped {0}: {1}" -f $m.Id, $sel.Error) -ForegroundColor Yellow
                    continue
                }
                $asset = $sel.Selected
                if ($sel.DerivedPattern -and [string]::IsNullOrWhiteSpace($m.AssetPattern) -and $sel.Candidates.Count -gt 1 -and -not $AutoYes) {
                    if ($m.Source -eq 'NOMM') {
                        Set-ModOverride -Config $Config -ModId $m.Id -Updates @{ assetPattern = $sel.DerivedPattern }
                    } elseif ($null -ne $m.ConfigEntry) {
                        $m.ConfigEntry | Add-Member -MemberType NoteProperty -Name 'assetPattern' -Value $sel.DerivedPattern -Force
                        Save-Config -Config $Config
                    }
                }

                Write-Host ("Updating {0}: {1} -> {2} ({3})..." -f $m.Id, $m.Version, $rel.Version, $asset.Name) -ForegroundColor Cyan
                Assert-GameNotRunning -Action 'updating mods'
                $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $asset.Name)
                try {
                    Invoke-DownloadFile -Url $asset.Url -DestinationPath $tmpFile -ExpectedSize ([long](Get-ObjectProperty -Object $asset -Name 'Size' -Default 0))
                    Assert-GameNotRunning -Action 'updating mods'
                    $cliGhMeta = if ($m.Source -eq 'GitHub') { Get-ObjectProperty -Object $m -Name 'ConfigEntry' -Default $null } else { $null }
                    $backupPath = ''
                    if (Test-Path -LiteralPath $m.FolderPath) {
                        $backupPath = [string](Backup-ModFolder -ModId $m.Id -FolderPath $m.FolderPath -MaxBackups $Config.maxBackupsPerMod -GitHubMetadata $cliGhMeta)
                        if ([string]::IsNullOrWhiteSpace($backupPath)) {
                            throw "Failed to create backup before updating '$($m.Id)'."
                        }
                    }
                    $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $asset.Name -TargetFolder $m.FolderPath -ModId $m.Id -BackupPath $backupPath

                    if ($m.Source -eq 'NOMM') {
                        Update-ModMetaJson -MetaPath $m.MetaPath -ExistingMeta $m.Meta -Version $rel.Version -FileName $asset.Name -DownloadUrl $asset.Url -Hash $hash -IsPreRelease $rel.IsPre
                    } else {
                        $entry = $m.ConfigEntry
                        $entry | Add-Member -MemberType NoteProperty -Name 'installedVersion' -Value $rel.Version -Force
                        $entry | Add-Member -MemberType NoteProperty -Name 'installedTag' -Value $rel.TagName -Force
                        $entry | Add-Member -MemberType NoteProperty -Name 'installedAsset' -Value $asset.Name -Force
                        $entry | Add-Member -MemberType NoteProperty -Name 'downloadUrl' -Value $asset.Url -Force
                        Save-Config -Config $Config
                    }
                    Write-Host ("  Updated! Backup saved to {0}" -f $backupPath) -ForegroundColor Green
                    Write-AppLog -Message "Updated $($m.Id) $($m.Version) -> $($rel.Version) [$($asset.Name)]"
                } finally {
                    if (Test-Path -LiteralPath $tmpFile) {
                        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        } catch {
            Write-Host ("  ERROR updating {0}: {1}" -f $m.Id, $_.Exception.Message) -ForegroundColor Red
            Write-AppLog -Level 'ERROR' -Message "Failed updating $($m.Id): $($_.Exception.Message)"
        }
    }
}

function Invoke-AddGitHubModWorkflow {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [string]$InputUrl = '',
        [string]$ForcedType = '',
        [string]$ForcedPattern = '',
        [switch]$ForcePre
    )
    $rawUrl = $InputUrl
    if ([string]::IsNullOrWhiteSpace($rawUrl)) {
        Write-Host ''
        $rawUrl = Read-Host 'Paste GitHub repo URL or owner/repo (press Enter to read from clipboard)'
        if ([string]::IsNullOrWhiteSpace($rawUrl)) {
            try { $rawUrl = (Get-Clipboard -Raw).Trim() } catch { $rawUrl = '' }
            if ($rawUrl) {
                Write-Host ("Using clipboard: {0}" -f $rawUrl) -ForegroundColor DarkCyan
            }
        }
    }
    $gh = ConvertFrom-GitHubUrl -InputUrl $rawUrl
    if ($null -eq $gh) {
        Write-Host 'Invalid GitHub URL. Example: https://github.com/owner/repo' -ForegroundColor Red
        return
    }

    $nomnom = Get-NomnomIndex -Config $Config -State $State -Quiet
    $existingNomnom = if ($nomnom.ByRepo.ContainsKey($gh.Key)) { @($nomnom.ByRepo[$gh.Key])[0] } else { $null }
    if ($null -ne $existingNomnom) {
        Write-Host ''
        Write-Host ("Good news! '{0}' is already available in NOMNOM as id '{1}'!" -f $gh.Key, $existingNomnom.Id) -ForegroundColor Magenta
        $ans = if ($Yes) { 'Y' } else { Read-Host 'Install it directly in NOMM-compatible format (with meta.json)? [Y/n]' }
        if ($ans -match '^(n|no)$') { return }
    }

    $usePre = [bool]$ForcePre
    if (-not $ForcePre -and -not $Yes) {
        $pAns = Read-Host 'Include pre-releases (betas/RCs)? [y/N]'
        $usePre = ($pAns -match '^(y|yes)$')
    }

    Write-Host ("Checking releases for {0}..." -f $gh.Key) -ForegroundColor DarkCyan
    $ghRel = Get-LatestGitHubRelease -Owner $gh.Owner -Repo $gh.Repo -State $State -IncludePrereleases $usePre
    Save-State -State $State
    if ($null -ne $ghRel.Error) {
        Write-Host ("ERROR: {0}" -f $ghRel.Error) -ForegroundColor Red
        return
    }

    $candidates = @(Get-CandidateModAssets -Assets $ghRel.Assets)
    $hasDirectNobp = (@($candidates | Where-Object { $_.Name -like '*.nobp' }).Count -gt 0)
    $repoMeta = if ($null -eq $existingNomnom -and -not $hasDirectNobp) {
        $m = Get-GitHubRepoMetadata -Owner $gh.Owner -Repo $gh.Repo -State $State
        Save-State -State $State
        $m
    } else { $null }
    $previewDet = Resolve-GitHubModTypePreview -RepoKey $gh.Key -ExistingNomnom $existingNomnom -Candidates $candidates -Release $ghRel -RepoMetadata $repoMeta
    $defaultType = [string]$previewDet.Type
    Write-Host ("Auto-detected type: {0} ({1})" -f $defaultType, $previewDet.Reason) -ForegroundColor DarkCyan

    $modType = $ForcedType
    $manualOverride = -not [string]::IsNullOrWhiteSpace($ForcedType)
    if ([string]::IsNullOrWhiteSpace($modType)) {
        if ($Yes -or $null -ne $existingNomnom) {
            $modType = $defaultType
        } else {
            $tAns = Read-Host "Install as [1] Plugin or [2] Blueprinter Addon (Enter for auto: $defaultType)"
            if ($tAns -eq '1') { $modType = 'plugin'; $manualOverride = $true }
            elseif ($tAns -eq '2') { $modType = 'addon'; $manualOverride = $true }
            else { $modType = $defaultType }
        }
    }

    $sel = Select-ReleaseAsset -Assets $ghRel.Assets -ModType $modType -AssetPattern $ForcedPattern -Interactive:(-not $Yes)
    if ($null -eq $sel.Selected) {
        Write-Host ("Cancelled: {0}" -f $sel.Error) -ForegroundColor Yellow
        return
    }
    $asset = $sel.Selected
    $modName = if ($null -ne $existingNomnom) { $existingNomnom.Id } else { $gh.Repo }
    $disabledHit = Find-DisabledModCopy -GameDir $script:ResolvedGameDir -ModIds @($modName, $gh.Repo) -RepoKey $gh.Key -Config $Config -NomnomIndex $nomnom
    if ($null -ne $disabledHit) {
        Write-Host ("{0} is already installed but disabled. Enable it, then update it." -f $disabledHit.Id) -ForegroundColor Yellow
        return
    }
    $pluginsDir = Join-Path $script:ResolvedGameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $preTargetFolder = if ($modType -eq 'addon') { Join-Path $addonsDir $modName } else { Join-Path $pluginsDir $modName }
    if (Test-Path -LiteralPath $preTargetFolder) {
        Assert-GameNotRunning -Action 'overwriting an installed mod'
    }

    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $asset.Name)
    try {
        Write-Host ("Downloading {0} ({1})..." -f $asset.Name, $ghRel.Version) -ForegroundColor Cyan
        Invoke-DownloadFile -Url $asset.Url -DestinationPath $tmpFile -ExpectedSize ([long](Get-ObjectProperty -Object $asset -Name 'Size' -Default 0))
        if (-not $manualOverride -and $null -eq $existingNomnom) {
            $verified = Test-ModAssetIsBlueprinterAddon -AssetPath $tmpFile -AssetFileName $asset.Name -GameDir $script:ResolvedGameDir
            if ($verified.Confidence -eq 'high' -and $verified.Type -ne $modType) {
                $modType = [string]$verified.Type
                Write-Host ("Verified package as {0} ({1})." -f $modType, $verified.Reason) -ForegroundColor Cyan
            }
        }
        $targetFolder = if ($modType -eq 'addon') { Join-Path $addonsDir $modName } else { Join-Path $pluginsDir $modName }
        $addBackupPath = ''
        if (Test-Path -LiteralPath $targetFolder) {
            Assert-GameNotRunning -Action 'overwriting an installed mod'
            $existingGhEntry = @($Config.githubMods | Where-Object { $_ -and ($_.name -ieq $modName -or $_.repo -ieq $gh.Key) }) | Select-Object -First 1
            $addBackupPath = [string](Backup-ModFolder -ModId $modName -FolderPath $targetFolder -MaxBackups $Config.maxBackupsPerMod -GitHubMetadata $existingGhEntry)
            if ([string]::IsNullOrWhiteSpace($addBackupPath)) {
                throw "Failed to create backup before overwriting '$modName'."
            }
            Write-Host ("Backup saved to {0}" -f $addBackupPath) -ForegroundColor DarkCyan
        }
        $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $asset.Name -TargetFolder $targetFolder -ModId $modName -BackupPath $addBackupPath

        if ($null -ne $existingNomnom) {
            $nArt = if ($usePre -and $null -ne $existingNomnom.LatestAny) { $existingNomnom.LatestAny } else { $existingNomnom.LatestStable }
            $deps = if ($null -ne $nArt) { @(Get-ObjectProperty -Object $nArt -Name 'dependencies' -Default @() | Where-Object { $_ }) } else { @() }
            $incomp = if ($null -ne $nArt) { @(Get-ObjectProperty -Object $nArt -Name 'incompatibilities' -Default @() | Where-Object { $_ }) } else { @() }
            $metaJson = ConvertTo-NommMetaJson `
                -Id $existingNomnom.Id `
                -FileName $asset.Name `
                -Version $ghRel.Version `
                -Category $(if ($ghRel.IsPre) { 'preRelease' } else { 'release' }) `
                -Type $modType `
                -GameVersion $(if ($null -ne $nArt) { Get-ObjectProperty -Object $nArt -Name 'gameVersion' } else { $null }) `
                -DownloadUrl $asset.Url `
                -Hash $hash `
                -Extends $existingNomnom.Extends `
                -Dependencies $deps `
                -Incompatibilities $incomp
            Write-Utf8NoBom -Path (Join-Path $targetFolder 'meta.json') -Content $metaJson
            Write-Host ("Installed '{0}' ({1}) in NOMM-compatible format!" -f $existingNomnom.Id, $ghRel.Version) -ForegroundColor Green
        } else {
            $existing = @($Config.githubMods | Where-Object { $_.repo -ieq $gh.Key })
            if ($existing.Count -gt 0) {
                $Config.githubMods = @($Config.githubMods | Where-Object { $_.repo -ine $gh.Key })
            }
            $Config.githubMods = @($Config.githubMods) + ([pscustomobject]@{
                name               = $modName
                repo               = $gh.Key
                type               = $modType
                includePrereleases = $usePre
                assetPattern       = if ($ForcedPattern) { $ForcedPattern } elseif ($sel.DerivedPattern) { $sel.DerivedPattern } else { $null }
                installedVersion   = $ghRel.Version
                installedTag       = $ghRel.TagName
                installedAsset     = $asset.Name
                downloadUrl        = $asset.Url
            })
            Save-Config -Config $Config
            Write-Host ("Installed & tracking GitHub-only mod '{0}' ({1})!" -f $modName, $ghRel.Version) -ForegroundColor Green
        }
        $cliKeptRes = Restore-KeptMaps -ModId $modName -TargetFolder $targetFolder
        if (-not [string]::IsNullOrWhiteSpace($cliKeptRes.Message)) {
            Write-Host ("  {0}" -f $cliKeptRes.Message) -ForegroundColor Green
        }
        if (-not [string]::IsNullOrWhiteSpace($cliKeptRes.Warning)) {
            Write-Host ("  Warning: {0}" -f $cliKeptRes.Warning) -ForegroundColor Yellow
        }
    } finally {
        if (Test-Path -LiteralPath $tmpFile) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-ManageModsMenu {
    param([Parameter(Mandatory = $true)]$Config)
    while ($true) {
        $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $Config
        $all = @($installed.GitHubMods) + @($installed.NommMods)
        Write-Host ''
        Write-Host '=== Manage Mods ===' -ForegroundColor Cyan
        Write-Host '  1. Pin / Unpin a mod'
        Write-Host '  2. Toggle pre-releases for a mod'
        Write-Host '  3. Clear saved asset pattern for a mod'
        Write-Host '  4. Remove a GitHub-only mod'
        Write-Host '  0. Back'
        $c = Read-Host 'Select option'
        if ($c -eq '0' -or [string]::IsNullOrWhiteSpace($c)) { return }

        if ($c -eq '4') {
            $ghList = @($installed.GitHubMods)
            if ($ghList.Count -eq 0) {
                Write-Host 'No GitHub-only mods tracked.' -ForegroundColor Yellow
                continue
            }
            for ($i = 0; $i -lt $ghList.Count; $i++) {
                Write-Host ("  [{0}] {1} ({2})" -f ($i + 1), $ghList[$i].Id, $ghList[$i].RepoKey)
            }
            $pick = Read-Host 'Select mod to remove (0 to cancel)'
            $n = 0
            if ([int]::TryParse($pick, [ref]$n) -and $n -ge 1 -and $n -le $ghList.Count) {
                $target = $ghList[$n - 1]
                $del = Read-Host "Also delete mod files at '$($target.FolderPath)'? [y/N]"
                $Config.githubMods = @($Config.githubMods | Where-Object { $_.repo -ine $target.RepoKey -and $_.name -ine $target.Id })
                Save-Config -Config $Config
                if ($del -match '^(y|yes)$' -and (Test-Path -LiteralPath $target.FolderPath)) {
                    Remove-Item -LiteralPath $target.FolderPath -Recurse -Force
                }
                Write-Host ("Removed '{0}'." -f $target.Id) -ForegroundColor Green
            }
            continue
        }

        if ($all.Count -eq 0) {
            Write-Host 'No managed mods found.' -ForegroundColor Yellow
            continue
        }
        for ($i = 0; $i -lt $all.Count; $i++) {
            $m = $all[$i]
            $flags = @()
            if ($m.IsPinned) { $flags += 'PINNED' }
            if ($m.IncludePrereleases) { $flags += 'PRE' }
            if ($m.AssetPattern) { $flags += "pat=$($m.AssetPattern)" }
            $flagStr = if ($flags.Count -gt 0) { ' [' + ($flags -join ', ') + ']' } else { '' }
            Write-Host ("  [{0}] {1} ({2}){3}" -f ($i + 1), $m.Id, $m.Source, $flagStr)
        }
        $pick = Read-Host 'Select mod number (0 to cancel)'
        $n = 0
        if (-not [int]::TryParse($pick, [ref]$n) -or $n -lt 1 -or $n -gt $all.Count) { continue }
        $m = $all[$n - 1]

        switch ($c) {
            '1' {
                if ($m.IsPinned) {
                    $Config.pinnedMods = @($Config.pinnedMods | Where-Object { $_ -ine $m.Id })
                    Write-Host ("Unpinned '{0}'." -f $m.Id) -ForegroundColor Green
                } else {
                    $Config.pinnedMods = @($Config.pinnedMods) + $m.Id
                    Write-Host ("Pinned '{0}' (will be skipped by updates)." -f $m.Id) -ForegroundColor Yellow
                }
                Save-Config -Config $Config
            }
            '2' {
                $newVal = -not $m.IncludePrereleases
                if ($m.Source -eq 'NOMM') {
                    Set-ModOverride -Config $Config -ModId $m.Id -Updates @{ includePrereleases = $newVal }
                } else {
                    $m.ConfigEntry | Add-Member -MemberType NoteProperty -Name 'includePrereleases' -Value $newVal -Force
                    Save-Config -Config $Config
                }
                Write-Host ("Set includePrereleases = {0} for '{1}'." -f $newVal, $m.Id) -ForegroundColor Green
            }
            '3' {
                if ($m.Source -eq 'NOMM') {
                    Set-ModOverride -Config $Config -ModId $m.Id -Updates @{ assetPattern = $null }
                } else {
                    $m.ConfigEntry | Add-Member -MemberType NoteProperty -Name 'assetPattern' -Value $null -Force
                    Save-Config -Config $Config
                }
                Write-Host ("Cleared saved asset pattern for '{0}'." -f $m.Id) -ForegroundColor Green
            }
        }
    }
}

function Invoke-RollbackMenu {
    param([Parameter(Mandatory = $true)]$Config)
    Ensure-LocalDirs
    $modDirs = @(Get-ChildItem -LiteralPath $script:BackupsDir -Directory -ErrorAction SilentlyContinue)
    if ($modDirs.Count -eq 0) {
        Write-Host 'No backups available yet.' -ForegroundColor Yellow
        return
    }
    Write-Host ''
    Write-Host '=== Rollback a Mod ===' -ForegroundColor Cyan
    for ($i = 0; $i -lt $modDirs.Count; $i++) {
        $count = @(Get-ChildItem -LiteralPath $modDirs[$i].FullName -Directory).Count
        Write-Host ("  [{0}] {1} ({2} backup(s))" -f ($i + 1), $modDirs[$i].Name, $count)
    }
    $pick = Read-Host 'Select mod (0 to cancel)'
    $n = 0
    if (-not [int]::TryParse($pick, [ref]$n) -or $n -lt 1 -or $n -gt $modDirs.Count) { return }
    $chosenDir = $modDirs[$n - 1]
    $snaps = @(Get-ChildItem -LiteralPath $chosenDir.FullName -Directory | Sort-Object Name -Descending)
    for ($i = 0; $i -lt $snaps.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $snaps[$i].Name)
    }
    $sp = Read-Host 'Select backup to restore (0 to cancel)'
    $sn = 0
    if (-not [int]::TryParse($sp, [ref]$sn) -or $sn -lt 1 -or $sn -gt $snaps.Count) { return }

    $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $Config
    $match = (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods)) | Where-Object { (Get-SafeFileName -Name $_.Id) -ieq $chosenDir.Name } | Select-Object -First 1
    if ($null -eq $match) {
        Write-Host ("Could not find installed folder for '{0}'." -f $chosenDir.Name) -ForegroundColor Red
        return
    }
    $rbRes = Invoke-ModRollback -Mod $match -BackupPath $snaps[$sn - 1].FullName -Config $Config -GameDir $script:ResolvedGameDir
    $rbSavedNote = if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty -Object $rbRes -Name 'SavedBackupName' -Default ''))) { " Your previous version was saved as $($rbRes.SavedBackupName)." } else { '' }
    Write-Host ("Restored '{0}' from backup {1}!{2}" -f $match.Id, $snaps[$sn - 1].Name, $rbSavedNote) -ForegroundColor Green
    if ($null -ne $rbRes.KeptMaps -and -not [string]::IsNullOrWhiteSpace($rbRes.KeptMaps.Message)) {
        Write-Host ("  {0}" -f $rbRes.KeptMaps.Message) -ForegroundColor Green
    }
    if (-not [string]::IsNullOrWhiteSpace($rbRes.Warning)) {
        Write-Host ("  Warning: {0}" -f $rbRes.Warning) -ForegroundColor Yellow
    }
}

function Invoke-SettingsMenu {
    param([Parameter(Mandatory = $true)]$Config)
    while ($true) {
        $hasTok = [bool](Get-GitHubToken)
        Write-Host ''
        Write-Host '=== Settings & GitHub Token ===' -ForegroundColor Cyan
        Write-Host ("  1. Include disabled plugins : {0}" -f $Config.includeDisabledPlugins)
        Write-Host ("  2. Auto-handoff to NOMM     : {0}" -f $Config.autoHandoffToNomm)
        Write-Host ("  3. Max backups per mod      : {0}" -f $Config.maxBackupsPerMod)
        Write-Host ("  4. GitHub token configured  : {0}" -f $(if ($hasTok) { 'Yes (stored in local\secrets.json or env)' } else { 'No' }))
        if ($null -ne $script:LastRateLimit.Remaining) {
            Write-Host ("     Last rate limit remaining: {0}/{1}" -f $script:LastRateLimit.Remaining, $script:LastRateLimit.Limit) -ForegroundColor DarkGray
        }
        Write-Host '  5. Clear HTTP ETag cache'
        Write-Host '  0. Back'
        $c = Read-Host 'Select option'
        switch ($c) {
            '1' { $Config.includeDisabledPlugins = -not $Config.includeDisabledPlugins; Save-Config -Config $Config }
            '2' { $Config.autoHandoffToNomm = -not $Config.autoHandoffToNomm; Save-Config -Config $Config }
            '3' {
                $val = Read-Host 'Enter max backups per mod (1-10)'
                $num = 0
                if ([int]::TryParse($val, [ref]$num) -and $num -ge 1 -and $num -le 10) {
                    $Config.maxBackupsPerMod = $num
                    Save-Config -Config $Config
                }
            }
            '4' {
                $tok = Read-Host 'Paste GitHub PAT (leave blank to clear)'
                Save-GitHubToken -Token $tok
                Write-Host 'Saved.' -ForegroundColor Green
            }
            '5' {
                if (Test-Path -LiteralPath $script:StatePath) {
                    Remove-Item -LiteralPath $script:StatePath -Force
                }
                Write-Host 'HTTP cache cleared.' -ForegroundColor Green
            }
            default { return }
        }
    }
}

# ============================================================================
# Main Entrypoint
# ============================================================================
function Invoke-Main {
    if (-not (Assert-GameDirectory)) {
        if (-not $NoPause) { Read-Host 'Press Enter to exit' | Out-Null }
        exit 1
    }
    Ensure-LocalDirs
    $config = Load-Config
    $state = Load-State
    foreach ($n in @(Pop-RecoveryNotices)) {
        Write-Host ("WARNING: {0}" -f $n) -ForegroundColor Yellow
    }

    switch ($Action) {
        'status' {
            $scan = Invoke-ModScan -Config $config -State $state
            Show-StatusView -ScanResult $scan
        }
        'update' {
            Invoke-UpdateWorkflow -Config $config -State $state -AutoYes:$Yes -IsDryRun:$DryRun
        }
        'add' {
            Invoke-AddGitHubModWorkflow -Config $config -State $state -InputUrl $Url -ForcedType $Type -ForcedPattern $AssetPattern -ForcePre:$Prerelease
        }
        'pin' {
            if ($ModId) {
                $config.pinnedMods = @($config.pinnedMods | Where-Object { $_ -ine $ModId }) + $ModId
                Save-Config -Config $config
                Write-Host "Pinned '$ModId'." -ForegroundColor Green
            }
        }
        'unpin' {
            if ($ModId) {
                $config.pinnedMods = @($config.pinnedMods | Where-Object { $_ -ine $ModId })
                Save-Config -Config $config
                Write-Host "Unpinned '$ModId'." -ForegroundColor Green
            }
        }
        'remove' {
            if ($ModId) {
                $config.githubMods = @($config.githubMods | Where-Object { $_.name -ine $ModId -and $_.repo -ine $ModId })
                Save-Config -Config $config
                Write-Host "Removed '$ModId' from githubMods." -ForegroundColor Green
            }
        }
        'export' {
            $zipPath = Join-Path $script:ToolDir 'Erans-Nuclear-Manager-Portable.zip'
            Export-PortableZip -Config $config -DestinationZip $zipPath -IncludeGitHubModList:([bool]$IncludeGithubMods) -IncludeGitHubToken:([bool]$IncludeToken) | Out-Null
            Write-Host "Exported clean portable zip to: $zipPath" -ForegroundColor Green
        }
        'menu' {
            while ($true) {
                Write-Host ''
                Write-Host '============================================' -ForegroundColor Cyan
                Write-Host "  Eran's Nuclear Manager v$script:ToolVersion" -ForegroundColor Cyan
                Write-Host '============================================' -ForegroundColor Cyan
                Write-Host ("  Game folder: {0}" -f $script:ResolvedGameDir) -ForegroundColor DarkGray
                Write-Host ''
                Write-Host '  1. Check & Update Mods'
                Write-Host '  2. View Mod Status'
                Write-Host '  3. Add GitHub Mod (paste URL or clipboard)'
                Write-Host '  4. Manage Mods (Pin / Pre-release / Remove)'
                Write-Host '  5. Rollback a Mod'
                Write-Host '  6. Settings & GitHub Token'
                Write-Host '  7. Export Clean Zip for Friend'
                Write-Host '  0. Exit'
                Write-Host ''
                $choice = Read-Host 'Select option'
                switch ($choice.Trim()) {
                    '1' { Invoke-UpdateWorkflow -Config $config -State $state }
                    '2' {
                        $scan = Invoke-ModScan -Config $config -State $state
                        Show-StatusView -ScanResult $scan
                    }
                    '3' { Invoke-AddGitHubModWorkflow -Config $config -State $state }
                    '4' { Invoke-ManageModsMenu -Config $config }
                    '5' { Invoke-RollbackMenu -Config $config }
                    '6' { Invoke-SettingsMenu -Config $config }
                    '7' {
                        $inc = $false
                        if (@($config.githubMods).Count -gt 0) {
                            $ans = Read-Host 'Include your GitHub-only mod list (without local versions/cache)? [y/N]'
                            $inc = ($ans -match '^(y|yes)$')
                        }
                        $incTok = $false
                        if (Get-GitHubToken) {
                            $tAns = Read-Host 'Include your GitHub token (only share with trusted friends)? [y/N]'
                            $incTok = ($tAns -match '^(y|yes)$')
                        }
                        $zipPath = Join-Path $script:ToolDir 'Erans-Nuclear-Manager-Portable.zip'
                        Export-PortableZip -Config $config -DestinationZip $zipPath -IncludeGitHubModList $inc -IncludeGitHubToken $incTok | Out-Null
                        Write-Host ("Exported clean zip to: {0}" -f $zipPath) -ForegroundColor Green
                        $tokNote = if ($incTok) { 'Token included in local\secrets.json; cache/backups/logs excluded.' } else { 'local\, backups, logs, and tokens are excluded.' }
                        Write-Host "Share that zip with your friend — $tokNote" -ForegroundColor DarkGray
                    }
                    '0' { return }
                    default { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
                }
            }
        }
    }

    if ($Action -ne 'menu' -and -not $NoPause) {
        Read-Host 'Press Enter to exit' | Out-Null
    }
}

if ($MyInvocation.InvocationName -ne '.' -and -not $LibraryOnly) {
    Invoke-Main
}
