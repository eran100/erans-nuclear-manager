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
$script:ToolVersion = '1.0.0'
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
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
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

function Load-Config {
    $cfg = Read-JsonFile -Path $script:ConfigPath
    if ($null -eq $cfg) {
        $cfg = Get-DefaultConfig
        Save-Config -Config $cfg
        return $cfg
    }
    # Ensure required properties exist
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
        if ($null -eq $cfg.PSObject.Properties[$k]) {
            $cfg | Add-Member -MemberType NoteProperty -Name $k -Value $defaults[$k]
        }
    }
    if ($null -eq $cfg.PSObject.Properties['pinnedMods'] -or $null -eq $cfg.pinnedMods) {
        $cfg | Add-Member -MemberType NoteProperty -Name 'pinnedMods' -Value @() -Force
    }
    if ($null -eq $cfg.PSObject.Properties['modOverrides'] -or $null -eq $cfg.modOverrides) {
        $cfg | Add-Member -MemberType NoteProperty -Name 'modOverrides' -Value ([pscustomobject]@{}) -Force
    }
    if ($null -eq $cfg.PSObject.Properties['githubMods'] -or $null -eq $cfg.githubMods) {
        $cfg | Add-Member -MemberType NoteProperty -Name 'githubMods' -Value @() -Force
    }
    return $cfg
}

function Save-Config {
    param([Parameter(Mandatory = $true)]$Config)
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
    $state = Read-JsonFile -Path $script:StatePath
    if ($null -eq $state) {
        return [ordered]@{
            httpCache = [ordered]@{}
        }
    }
    $dict = [ordered]@{ httpCache = [ordered]@{} }
    $cache = Get-ObjectProperty -Object $state -Name 'httpCache'
    if ($null -ne $cache) {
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

function Get-GitHubToken {
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        return $env:GITHUB_TOKEN.Trim()
    }
    $secrets = Read-JsonFile -Path $script:SecretsPath
    $tok = Get-ObjectProperty -Object $secrets -Name 'githubToken'
    if (-not [string]::IsNullOrWhiteSpace($tok)) {
        return $tok.Trim()
    }
    return $null
}

function Save-GitHubToken {
    param([string]$Token)
    Ensure-LocalDirs
    $existing = Read-JsonFile -Path $script:SecretsPath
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
    $secrets = Read-JsonFile -Path $script:SecretsPath
    $key = Get-ObjectProperty -Object $secrets -Name 'aiApiKey'
    if (-not [string]::IsNullOrWhiteSpace($key)) {
        return $key.Trim()
    }
    return $null
}

function Save-AiApiKey {
    param([string]$ApiKey)
    Ensure-LocalDirs
    $existing = Read-JsonFile -Path $script:SecretsPath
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
        [int]$TimeoutSeconds = 120
    )
    $parent = Split-Path -Parent $DestinationPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = "Erans-Nuclear-Manager/$script:ToolVersion"
    $req.AllowAutoRedirect = $true
    $req.Timeout = $TimeoutSeconds * 1000
    $req.ReadWriteTimeout = $TimeoutSeconds * 1000
    $response = $null
    $inStream = $null
    $outStream = $null
    try {
        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        $inStream = $response.GetResponseStream()
        $outStream = [System.IO.File]::Create($DestinationPath)
        $inStream.CopyTo($outStream)
    } finally {
        if ($null -ne $outStream) { $outStream.Dispose() }
        if ($null -ne $inStream) { $inStream.Dispose() }
        if ($null -ne $response) { $response.Dispose() }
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
        $DllMeta = $null
    )
    if ($null -eq $DllMeta) {
        return [pscustomobject]@{
            IsCustomBuild    = $false
            EffectiveVersion = $MetaVersion
            Reason           = ''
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

    return [pscustomobject]@{
        IsCustomBuild    = $isCustom
        EffectiveVersion = $effectiveVer
        Reason           = $reasonText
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
                    $customCheck = Test-CustomBuildMismatch -MetaVersion $version -DllMeta $dllMeta

                    $nommMods += [pscustomobject]@{
                        Source             = 'NOMM'
                        Id                 = $id
                        FolderName         = $dir.Name
                        FolderPath         = $dir.FullName
                        MetaPath           = $metaPath
                        Meta               = $meta
                        Location           = $target.Location
                        Type               = $modType
                        Version            = $customCheck.EffectiveVersion
                        MetaVersion        = $version
                        IsCustomBuild      = [bool]$customCheck.IsCustomBuild
                        CustomBuildReason  = [string]$customCheck.Reason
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
        $ghCustomCheck = Test-CustomBuildMismatch -MetaVersion $ghMetaVersion -DllMeta $ghDllMeta
        $ghMods += [pscustomobject]@{
            Source             = 'GitHub'
            Id                 = $mName
            FolderName         = $mName
            FolderPath         = $folderPath
            MetaPath           = $null
            Meta               = $null
            Location           = $location
            Type               = $mType
            Version            = $ghCustomCheck.EffectiveVersion
            MetaVersion        = $ghMetaVersion
            IsCustomBuild      = [bool]$ghCustomCheck.IsCustomBuild
            CustomBuildReason  = [string]$ghCustomCheck.Reason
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
function Backup-ModFolder {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [int]$MaxBackups = 3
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
    New-Item -ItemType Directory -Path $dest -Force | Out-Null

    if (Test-Path -LiteralPath $FolderPath -PathType Leaf) {
        $leafName = [System.IO.Path]::GetFileName($FolderPath)
        Copy-Item -LiteralPath $FolderPath -Destination (Join-Path $dest $leafName) -Force
    } else {
        # Copy everything except Blueprinter's huge addons folder (which contains separate mods!)
        $children = @(Get-ChildItem -LiteralPath $FolderPath -Force -ErrorAction SilentlyContinue)
        foreach ($item in $children) {
            if ($item.PSIsContainer -and $item.Name -ieq 'addons' -and $ModId -ieq $script:BlueprinterId) {
                continue
            }
            Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $dest $item.Name) -Recurse -Force
        }
    }

    # Prune old backups
    $existing = @(Get-ChildItem -LiteralPath $modBackupRoot -Directory | Sort-Object Name -Descending)
    if ($existing.Count -gt $MaxBackups) {
        for ($i = $MaxBackups; $i -lt $existing.Count; $i++) {
            Remove-Item -LiteralPath $existing[$i].FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $dest
}

function Restore-ModBackup {
    param(
        [Parameter(Mandatory = $true)][string]$ModId,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [Parameter(Mandatory = $true)][string]$TargetFolder
    )
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Container)) {
        throw "Backup folder not found: $BackupPath"
    }
    if (-not (Test-Path -LiteralPath $TargetFolder)) {
        New-Item -ItemType Directory -Path $TargetFolder -Force | Out-Null
    }

    # Clean current mod files except Blueprinter addons\
    $current = @(Get-ChildItem -LiteralPath $TargetFolder -Force -ErrorAction SilentlyContinue)
    foreach ($item in $current) {
        if ($item.PSIsContainer -and $item.Name -ieq 'addons' -and $ModId -ieq $script:BlueprinterId) {
            continue
        }
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }

    $backupItems = @(Get-ChildItem -LiteralPath $BackupPath -Force -ErrorAction SilentlyContinue)
    foreach ($item in $backupItems) {
        Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $TargetFolder $item.Name) -Recurse -Force
    }
}

function Clear-ModPayload {
    param(
        [Parameter(Mandatory = $true)][string]$TargetFolder,
        [string]$ModId = '',
        [switch]$SingleFileMode
    )
    if (-not (Test-Path -LiteralPath $TargetFolder)) { return }
    $items = @(Get-ChildItem -LiteralPath $TargetFolder -Force -ErrorAction SilentlyContinue)
    foreach ($item in $items) {
        if (-not $item.PSIsContainer -and $item.Name -ieq 'meta.json') { continue }
        if ($item.PSIsContainer -and $item.Name -ieq 'addons' -and $ModId -ieq $script:BlueprinterId) { continue }
        if (-not $item.PSIsContainer -and $item.Name -like '*.bak*') { continue }

        if ($SingleFileMode) {
            if (-not $item.PSIsContainer -and $item.Extension -in @('.dll', '.nobp')) {
                Remove-Item -LiteralPath $item.FullName -Force
            }
        } else {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force
        }
    }
}

function Install-ModAsset {
    param(
        [Parameter(Mandatory = $true)][string]$AssetPath,
        [Parameter(Mandatory = $true)][string]$AssetFileName,
        [Parameter(Mandatory = $true)][string]$TargetFolder,
        [string]$ModId = ''
    )
    if (-not (Test-Path -LiteralPath $TargetFolder)) {
        New-Item -ItemType Directory -Path $TargetFolder -Force | Out-Null
    }
    $hash = Get-Sha256HashString -FilePath $AssetPath
    $ext = [System.IO.Path]::GetExtension($AssetFileName).ToLowerInvariant()

    if ($ext -in @('.dll', '.nobp')) {
        Clear-ModPayload -TargetFolder $TargetFolder -ModId $ModId -SingleFileMode
        Copy-Item -LiteralPath $AssetPath -Destination (Join-Path $TargetFolder $AssetFileName) -Force
        return $hash
    }

    if ($ext -eq '.zip') {
        $existingUsesNestedBepInEx = Test-Path -LiteralPath (Join-Path $TargetFolder 'BepInEx') -PathType Container
        $zip = [System.IO.Compression.ZipFile]::OpenRead($AssetPath)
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
                $destParent = Split-Path -Parent $destPath
                if (-not (Test-Path -LiteralPath $destParent)) {
                    New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                }
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $destPath, $true)
            }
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
        [string]$DownloadOverridePath = ''
    )
    $pluginsDir = Join-Path $GameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
    $isAddon = ($NomnomRecord.Type -eq 'addon') -or ($null -ne $NomnomRecord.Extends -and $NomnomRecord.Extends.id -ieq $script:BlueprinterId)
    $targetRoot = if ($isAddon) { $addonsDir } else { $pluginsDir }
    $targetFolder = Join-Path $targetRoot $NomnomRecord.Id

    $nomnomArt = if ($GitHubMod.IncludePrereleases -and $null -ne $NomnomRecord.LatestAny) {
        $NomnomRecord.LatestAny
    } elseif ($null -ne $NomnomRecord.LatestStable) {
        $NomnomRecord.LatestStable
    } else {
        $NomnomRecord.LatestAny
    }

    # Backup existing GitHub-only folder
    if (Test-Path -LiteralPath $GitHubMod.FolderPath) {
        Backup-ModFolder -ModId $GitHubMod.Id -FolderPath $GitHubMod.FolderPath -MaxBackups $MaxBackups | Out-Null
    }

    # Move/rename folder to official NOMM path if different
    if ($GitHubMod.FolderPath -ine $targetFolder) {
        if (-not (Test-Path -LiteralPath $targetRoot)) {
            New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
        }
        if (Test-Path -LiteralPath $targetFolder) {
            # Merge into existing official folder if it already exists
            Get-ChildItem -LiteralPath $GitHubMod.FolderPath -Force | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $targetFolder $_.Name) -Recurse -Force
            }
            Remove-Item -LiteralPath $GitHubMod.FolderPath -Recurse -Force
        } elseif (Test-Path -LiteralPath $GitHubMod.FolderPath) {
            Move-Item -LiteralPath $GitHubMod.FolderPath -Destination $targetFolder -Force
        } else {
            New-Item -ItemType Directory -Path $targetFolder -Force | Out-Null
        }
    }

    $nomnomVer = if ($null -ne $nomnomArt) { [string]$nomnomArt.version } else { '0.0.0' }
    $installedVer = [string]$GitHubMod.Version
    $cmp = Compare-ModVersion -VersionA $nomnomVer -VersionB $installedVer

    $finalVersion = $installedVer
    $finalFileName = [string]$GitHubMod.FileName
    $finalUrl = [string]$GitHubMod.DownloadUrl
    $finalHash = $null
    $finalCategory = $GitHubMod.Category
    $upgraded = $false

    if ($cmp -gt 0 -and $null -ne $nomnomArt) {
        # NOMNOM is newer -> download & install NOMNOM artifact
        $tmpFile = $DownloadOverridePath
        $cleanupTmp = $false
        $artFileName = [string](Get-ObjectProperty -Object $nomnomArt -Name 'fileName' -Default '')
        $artUrl = [string](Get-ObjectProperty -Object $nomnomArt -Name 'downloadUrl' -Default '')
        if ([string]::IsNullOrWhiteSpace($artFileName) -and $artUrl) {
            $artFileName = [System.IO.Path]::GetFileName(([System.Uri]$artUrl).AbsolutePath)
        }
        if ([string]::IsNullOrWhiteSpace($tmpFile)) {
            $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $artFileName)
            $cleanupTmp = $true
            Invoke-DownloadFile -Url $artUrl -DestinationPath $tmpFile
        }
        try {
            $finalHash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $artFileName -TargetFolder $targetFolder -ModId $NomnomRecord.Id
        } finally {
            if ($cleanupTmp -and (Test-Path -LiteralPath $tmpFile)) {
                Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
            }
        }
        $finalVersion = $nomnomVer
        $finalFileName = $artFileName
        $finalUrl = $artUrl
        $finalCategory = [string](Get-ObjectProperty -Object $nomnomArt -Name 'category' -Default 'release')
        $upgraded = $true
    } else {
        # Installed GitHub version >= NOMNOM version -> keep newer local files, compute hash if possible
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

    # Remove from githubMods list in config
    $Config.githubMods = @($Config.githubMods | Where-Object { $_.repo -ine $GitHubMod.RepoKey -and $_.name -ine $GitHubMod.Id })
    Save-Config -Config $Config

    return [pscustomobject]@{
        NommId       = $NomnomRecord.Id
        TargetFolder = $targetFolder
        Version      = $finalVersion
        Upgraded     = $upgraded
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
function Install-NomnomMod {
    param(
        [Parameter(Mandatory = $true)]$NomnomRecord,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [bool]$IncludePrereleases = $false,
        [scriptblock]$ProgressCallback = $null,
        [string]$DownloadOverridePath = ''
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

    $tmpFile = $DownloadOverridePath
    $cleanupTmp = $false
    if ([string]::IsNullOrWhiteSpace($tmpFile)) {
        $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $artFileName)
        $cleanupTmp = $true
        if ($null -ne $ProgressCallback) {
            & $ProgressCallback ("Downloading {0}..." -f $artFileName) 1 3 $NomnomRecord.Id
        }
        Invoke-DownloadFile -Url $artUrl -DestinationPath $tmpFile
    }

    try {
        if ($null -ne $ProgressCallback) {
            & $ProgressCallback ("Installing {0}..." -f $NomnomRecord.DisplayName) 2 3 $NomnomRecord.Id
        }
        $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $artFileName -TargetFolder $targetFolder -ModId $NomnomRecord.Id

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

        return [pscustomobject]@{
            Id           = $NomnomRecord.Id
            DisplayName  = $NomnomRecord.DisplayName
            Version      = [string]$art.version
            Location     = if ($isAddon) { 'enabled-addon' } else { 'enabled-plugin' }
            TargetFolder = $targetFolder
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
    if (Test-Path -LiteralPath $Mod.FolderPath) {
        $backupPath = Backup-ModFolder -ModId $Mod.Id -FolderPath $Mod.FolderPath -MaxBackups $Config.maxBackupsPerMod
        Remove-Item -LiteralPath $Mod.FolderPath -Recurse -Force
    }

    $Config.pinnedMods = @($Config.pinnedMods | Where-Object { $_ -and $_ -ine $Mod.Id })
    if ($Mod.Source -eq 'GitHub') {
        $Config.githubMods = @($Config.githubMods | Where-Object { $_.name -ine $Mod.Id -and $_.repo -ine $Mod.RepoKey })
    }
    Save-Config -Config $Config

    return [pscustomobject]@{
        Id         = $Mod.Id
        BackupPath = $backupPath
    }
}

# ============================================================================
# Mod Pack Export, Preview Planning, and Apply
# ============================================================================
function Export-ModPack {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)]$Config,
        $NomnomIndex = $null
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
        $modsList.Add([ordered]@{
            id                 = [string]$m.Id
            displayName        = $displayName
            source             = [string]$m.Source
            type               = if ($m.Type -eq 'addon' -or $m.Location -eq 'enabled-addon') { 'addon' } else { 'plugin' }
            version            = [string]$m.Version
            fileName           = [string]$m.FileName
            downloadUrl        = [string]$m.DownloadUrl
            repo               = $repoStr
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

    return [ordered]@{
        schemaVersion = 1
        exportedAt    = (Get-Date).ToUniversalTime().ToString('o')
        toolVersion   = $script:ToolVersion
        mods          = [object[]]$modsList.ToArray()
        unmanagedMods = [object[]]$unmanagedList.ToArray()
    }
}

function Assert-ValidModPack {
    param([Parameter(Mandatory = $true)]$Pack)
    if ($null -eq $Pack) {
        throw 'Mod pack is empty or invalid JSON.'
    }
    $sv = Get-ObjectProperty -Object $Pack -Name 'schemaVersion'
    if ($null -eq $sv -or [int]$sv -ne 1) {
        throw "Unsupported mod pack schemaVersion: '$sv'. Expected 1."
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

    $installList = New-Object System.Collections.Generic.List[object]
    $versionChangeList = New-Object System.Collections.Generic.List[object]
    $enableList = New-Object System.Collections.Generic.List[object]
    $alreadyExactList = New-Object System.Collections.Generic.List[object]
    $disableList = New-Object System.Collections.Generic.List[object]
    $manualList = New-Object System.Collections.Generic.List[object]
    $warningsList = New-Object System.Collections.Generic.List[string]

    $packIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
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

        $localKey = $pmId.ToLowerInvariant()
        if (-not $localById.ContainsKey($localKey)) {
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
                $versionChangeList.Add([ordered]@{
                    id                = $pmId
                    displayName       = $pmName
                    source            = $pmSource
                    type              = $pmType
                    currentVersion    = [string]$lm.Version
                    targetVersion     = $pmVer
                    currentlyDisabled = $isDisabled
                    downloadUrl       = $pmUrl
                })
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
            $disableList.Add([ordered]@{
                id             = [string]$ex.Id
                displayName    = [string]$ex.Id
                source         = [string]$ex.Source
                type           = [string]$ex.Type
                currentVersion = [string]$ex.Version
            })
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

    return [ordered]@{
        install       = [object[]]$installList.ToArray()
        versionChange = [object[]]$versionChangeList.ToArray()
        enable        = [object[]]$enableList.ToArray()
        alreadyExact  = [object[]]$alreadyExactList.ToArray()
        disable       = [object[]]$disableList.ToArray()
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
        [scriptblock]$LocalAssetResolver = $null
    )
    Assert-ValidModPack -Pack $Pack

    if (-not $SkipProcessCheck) {
        $proc = Get-Process -Name 'NuclearOption' -ErrorAction SilentlyContinue
        if ($null -ne $proc) {
            throw 'Close Nuclear Option before applying a mod pack.'
        }
    }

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

    # Build ordered work steps:
    # 1. Blueprinter (install/versionChange/enable)
    # 2. Other plugins (install/versionChange/enable)
    # 3. Addons (install/versionChange/enable)
    # 4. Disables (already ordered addons -> plugins -> Blueprinter)
    $workItems = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($plan.install))       { $workItems.Add([pscustomobject]@{ Action = 'install';       Item = $it }) }
    foreach ($it in @($plan.versionChange)) { $workItems.Add([pscustomobject]@{ Action = 'versionChange'; Item = $it }) }
    foreach ($it in @($plan.enable))        { $workItems.Add([pscustomobject]@{ Action = 'enable';        Item = $it }) }

    $orderedApply = @($workItems | Sort-Object `
        @{ Expression = { if ($_.Item.id -ieq $script:BlueprinterId) { 0 } elseif ($_.Item.type -eq 'addon') { 2 } else { 1 } } }, `
        @{ Expression = { $_.Item.id } })

    $allSteps = New-Object System.Collections.Generic.List[object]
    foreach ($w in $orderedApply) { $allSteps.Add($w) }
    foreach ($d in @($plan.disable)) { $allSteps.Add([pscustomobject]@{ Action = 'disable'; Item = $d }) }

    $installedOut = New-Object System.Collections.Generic.List[object]
    $versionChangedOut = New-Object System.Collections.Generic.List[object]
    $enabledOut = New-Object System.Collections.Generic.List[object]
    $disabledOut = New-Object System.Collections.Generic.List[object]
    $skippedOut = New-Object System.Collections.Generic.List[object]
    $warningsOut = New-Object System.Collections.Generic.List[string]
    $errorsOut = New-Object System.Collections.Generic.List[object]

    foreach ($ae in @($plan.alreadyExact)) { $skippedOut.Add($ae) }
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
                    if ([string]::IsNullOrWhiteSpace($fbUrl) -and -not [string]::IsNullOrWhiteSpace($pmRepo) -and $null -ne $State) {
                        $gh = ConvertFrom-GitHubUrl -InputUrl $pmRepo
                        if ($null -ne $gh) {
                            $rel = Get-LatestGitHubRelease -Owner $gh.Owner -Repo $gh.Repo -IncludePrereleases $pmPre -State $State
                            if ($null -ne $rel) {
                                $sel = Select-ReleaseAsset -Release $rel -ModType $(if ($isAddon) { 'addon' } else { 'plugin' }) -ExistingFileName $pmFileName -AssetPattern $pmPattern
                                if ($null -ne $sel -and $null -ne $sel.Selected) {
                                    $fbUrl = [string]$sel.Selected.Url
                                    $fbFile = [string]$sel.Selected.Name
                                    $fbVer = [string]$rel.Tag
                                }
                            }
                        }
                    }
                    if ($fbUrl -notmatch '^https?://') {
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
                if ($act -eq 'versionChange' -and $localById.ContainsKey($modId.ToLowerInvariant())) {
                    $lm = $localById[$modId.ToLowerInvariant()]
                    if (Test-Path -LiteralPath $lm.FolderPath -PathType Container) {
                        Backup-ModFolder -ModId $lm.Id -FolderPath $lm.FolderPath -MaxBackups $Config.maxBackupsPerMod | Out-Null
                    }
                    if ($lm.Location -eq 'disabled') {
                        Set-ModEnabledState -Mod $lm -Enable $true -GameDir $GameDir -SkipProcessCheck | Out-Null
                    }
                }

                $targetRoot = if ($isAddon) { $addonsDir } else { $pluginsDir }
                $targetFolder = Join-Path $targetRoot $modId
                $hash = Install-ModAsset -AssetPath $assetPath -AssetFileName $actualFileName -TargetFolder $targetFolder -ModId $modId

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
                        Set-ModOverride -Config $Config -ModId $modId -IncludePrereleases $pmPre -AssetPattern $pmPattern
                        $configDirty = $true
                    }
                }

                if ($act -eq 'install') {
                    $installedOut.Add([ordered]@{ id = $modId; displayName = $modName; version = $actualVersion })
                } else {
                    $versionChangedOut.Add([ordered]@{ id = $modId; displayName = $modName; fromVersion = [string]$it.currentVersion; toVersion = $actualVersion })
                }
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
                $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $asset.Name)
                try {
                    Invoke-DownloadFile -Url $asset.Url -DestinationPath $tmpFile
                    $backupPath = Backup-ModFolder -ModId $m.Id -FolderPath $m.FolderPath -MaxBackups $Config.maxBackupsPerMod
                    $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $asset.Name -TargetFolder $m.FolderPath -ModId $m.Id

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
    $pluginsDir = Join-Path $script:ResolvedGameDir 'BepInEx\plugins'
    $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"

    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $asset.Name)
    try {
        Write-Host ("Downloading {0} ({1})..." -f $asset.Name, $ghRel.Version) -ForegroundColor Cyan
        Invoke-DownloadFile -Url $asset.Url -DestinationPath $tmpFile
        if (-not $manualOverride -and $null -eq $existingNomnom) {
            $verified = Test-ModAssetIsBlueprinterAddon -AssetPath $tmpFile -AssetFileName $asset.Name -GameDir $script:ResolvedGameDir
            if ($verified.Confidence -eq 'high' -and $verified.Type -ne $modType) {
                $modType = [string]$verified.Type
                Write-Host ("Verified package as {0} ({1})." -f $modType, $verified.Reason) -ForegroundColor Cyan
            }
        }
        $targetFolder = if ($modType -eq 'addon') { Join-Path $addonsDir $modName } else { Join-Path $pluginsDir $modName }
        $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $asset.Name -TargetFolder $targetFolder -ModId $modName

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
    $match = (@($installed.NommMods) + @($installed.GitHubMods)) | Where-Object { (Get-SafeFileName -Name $_.Id) -ieq $chosenDir.Name } | Select-Object -First 1
    if ($null -eq $match) {
        Write-Host ("Could not find installed folder for '{0}'." -f $chosenDir.Name) -ForegroundColor Red
        return
    }
    Restore-ModBackup -ModId $match.Id -BackupPath $snaps[$sn - 1].FullName -TargetFolder $match.FolderPath
    Write-Host ("Restored '{0}' from backup {1}!" -f $match.Id, $snaps[$sn - 1].Name) -ForegroundColor Green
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
