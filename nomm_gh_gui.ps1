<#
.SYNOPSIS
    Portable local web GUI host for Eran's Nuclear Manager.
    Serves ui.html on 127.0.0.1:<free-port> with a per-session token and opens
    Microsoft Edge (or Chrome) in standalone --app window mode.
#>
[CmdletBinding()]
param(
    [string]$GameDir = '',
    [string]$ToolDataDir = '',
    [int]$Port = 0,
    [switch]$NoBrowser
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:GuiToolDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$mainScript = Join-Path $script:GuiToolDir 'nomm_gh_updater.ps1'
$compatScript = Join-Path $script:GuiToolDir 'nomm_compat_scanner.ps1'
$uiPath = Join-Path $script:GuiToolDir 'ui.html'

$savedGameDir = $GameDir
$savedToolDataDir = $ToolDataDir

. $mainScript -LibraryOnly
if (Test-Path -LiteralPath $compatScript) {
    . $compatScript
}

if ($savedGameDir) {
    $script:ResolvedGameDir = $savedGameDir
} else {
    $script:ResolvedGameDir = Split-Path -Parent $script:GuiToolDir
}

if ($savedToolDataDir) {
    $script:ConfigPath = Join-Path $savedToolDataDir 'config.json'
    $script:LocalDir = Join-Path $savedToolDataDir 'local'
    $script:BackupsDir = Join-Path $script:LocalDir 'backups'
    $script:LogsDir = Join-Path $script:LocalDir 'logs'
    $script:StatePath = Join-Path $script:LocalDir 'state.json'
    $script:SecretsPath = Join-Path $script:LocalDir 'secrets.json'
}

if (-not (Test-GameDirectory -Dir $script:ResolvedGameDir)) {
    Add-Type -AssemblyName System.Windows.Forms
    $msg = "Could not find the 'BepInEx' folder in:`n$($script:ResolvedGameDir)`n`nPlease place the 'Eran's Nuclear Manager' folder directly inside your Nuclear Option game directory (right next to NuclearOption.exe and BepInEx)."
    if (-not $NoBrowser) {
        [System.Windows.Forms.MessageBox]::Show($msg, "Eran's Nuclear Manager", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } else {
        Write-Error $msg
    }
    exit 1
}

Ensure-LocalDirs
$script:GuiConfig = Load-Config
$script:GuiState = Load-State
$script:LastScan = $null
$script:LastAddPreview = $null
$script:UploadedModPacks = @{}
$script:ReadmeCache = @{}

function Get-GitHubRawReadmeCandidates {
    param(
        [string]$Repo = '',
        [string]$InfoUrl = ''
    )
    $list = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($InfoUrl)) {
        $u = $InfoUrl.Trim()
        if ($u -match '^https://raw\.githubusercontent\.com/') {
            $list.Add($u)
        } elseif ($u -match '^https://github\.com/([^/]+)/([^/]+)/blob/([^?#]+)') {
            $raw = "https://raw.githubusercontent.com/$($Matches[1])/$($Matches[2])/$($Matches[3])"
            $list.Add($raw)
        }
    }
    $gh = ConvertFrom-GitHubUrl -InputUrl $Repo
    if ($null -ne $gh) {
        $list.Add("https://raw.githubusercontent.com/$($gh.Owner)/$($gh.Repo)/main/README.md")
        $list.Add("https://raw.githubusercontent.com/$($gh.Owner)/$($gh.Repo)/master/README.md")
        $list.Add("https://raw.githubusercontent.com/$($gh.Owner)/$($gh.Repo)/main/readme.md")
        $list.Add("https://raw.githubusercontent.com/$($gh.Owner)/$($gh.Repo)/master/readme.md")
    }
    return @($list | Select-Object -Unique)
}

function Get-RawTextFromUrl {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$TimeoutSeconds = 8,
        [int]$MaxBytes = 262144
    )
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = "Erans-Nuclear-Manager/$script:ToolVersion"
    $req.Timeout = $TimeoutSeconds * 1000
    $req.ReadWriteTimeout = $TimeoutSeconds * 1000
    $response = $null
    $stream = $null
    $ms = $null
    try {
        $response = [System.Net.HttpWebResponse]$req.GetResponse()
        $stream = $response.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 4096
        $total = 0
        while ($total -lt $MaxBytes) {
            $read = $stream.Read($buf, 0, [Math]::Min($buf.Length, $MaxBytes - $total))
            if ($read -le 0) { break }
            $ms.Write($buf, 0, $read)
            $total += $read
        }
        return [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally {
        if ($null -ne $ms) { $ms.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $response) { $response.Dispose() }
    }
}

function Get-FreeTcpPort {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $p = $listener.LocalEndpoint.Port
    $listener.Stop()
    return $p
}

function New-SessionToken {
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ([System.BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
}

function Find-AppBrowserExe {
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LocalAppData 'Google\Chrome\Application\chrome.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
            return $c
        }
    }
    foreach ($cmd in @('msedge.exe', 'chrome.exe')) {
        $found = Get-Command $cmd -ErrorAction SilentlyContinue
        if ($null -ne $found) { return $found.Source }
    }
    return $null
}

$script:HttpStatusReasons = @{
    200 = 'OK'
    204 = 'No Content'
    400 = 'Bad Request'
    403 = 'Forbidden'
    404 = 'Not Found'
    500 = 'Internal Server Error'
}

function Read-HttpRequest {
    param([Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream)
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    $headerEnd = -1
    $sepLen = 4

    while ($headerEnd -lt 0) {
        $read = $Stream.Read($buf, 0, $buf.Length)
        if ($read -le 0) { break }
        $ms.Write($buf, 0, $read)
        $bytes = $ms.ToArray()
        for ($i = 0; $i -le $bytes.Length - 4; $i++) {
            if ($bytes[$i] -eq 13 -and $bytes[$i + 1] -eq 10 -and $bytes[$i + 2] -eq 13 -and $bytes[$i + 3] -eq 10) {
                $headerEnd = $i
                $sepLen = 4
                break
            }
        }
        if ($headerEnd -lt 0 -and $ms.Length -gt 65536) { break }
    }

    if ($headerEnd -lt 0) {
        $ms.Dispose()
        return $null
    }

    $allBytes = $ms.ToArray()
    $ms.Dispose()
    $headerText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEnd)
    $lines = $headerText -split "\r\n"
    if ($lines.Count -eq 0) { return $null }

    $reqParts = $lines[0] -split ' '
    if ($reqParts.Count -lt 2) { return $null }
    $method = $reqParts[0].Trim().ToUpperInvariant()
    $rawTarget = $reqParts[1].Trim()

    $path = $rawTarget
    $queryStr = ''
    $qIdx = $rawTarget.IndexOf('?')
    if ($qIdx -ge 0) {
        $path = $rawTarget.Substring(0, $qIdx)
        $queryStr = $rawTarget.Substring($qIdx + 1)
    }

    $query = @{}
    if ($queryStr) {
        foreach ($pair in ($queryStr -split '&')) {
            if ([string]::IsNullOrEmpty($pair)) { continue }
            $kv = $pair -split '=', 2
            $k = [System.Uri]::UnescapeDataString(($kv[0] -replace '\+', ' '))
            $v = if ($kv.Count -ge 2) { [System.Uri]::UnescapeDataString(($kv[1] -replace '\+', ' ')) } else { '' }
            $query[$k] = $v
        }
    }

    $headers = @{} # PowerShell hashtables are case-insensitive by default
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $colon = $line.IndexOf(':')
        if ($colon -gt 0) {
            $hName = $line.Substring(0, $colon).Trim()
            $hVal = $line.Substring($colon + 1).Trim()
            $headers[$hName] = $hVal
        }
    }

    $contentLength = [long]0
    if ($headers.ContainsKey('Content-Length')) {
        [void][long]::TryParse($headers['Content-Length'], [ref]$contentLength)
    }

    $bodyText = ''
    $bodyFilePath = ''
    $streamToFile = ($method -eq 'POST' -and $path -eq '/api/modpack/upload')
    if ($contentLength -gt 0) {
        $bodyStart = $headerEnd + $sepLen
        $alreadyHave = [Math]::Max(0, $allBytes.Length - $bodyStart)
        if ($streamToFile) {
            $bodyFilePath = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-mp-upload-" + [guid]::NewGuid().ToString('N') + '.bin')
            $fsOut = [System.IO.File]::Open($bodyFilePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $written = [long]0
                if ($alreadyHave -gt 0) {
                    $initLen = [int][Math]::Min([long]$alreadyHave, $contentLength)
                    $fsOut.Write($allBytes, $bodyStart, $initLen)
                    $written += $initLen
                }
                $chunk = New-Object byte[] 65536
                while ($written -lt $contentLength) {
                    $toRead = [int][Math]::Min([long]$chunk.Length, ($contentLength - $written))
                    $r = $Stream.Read($chunk, 0, $toRead)
                    if ($r -le 0) { break }
                    $fsOut.Write($chunk, 0, $r)
                    $written += $r
                }
            } finally {
                $fsOut.Dispose()
            }
        } else {
            $bodyBytes = New-Object byte[] ([int]$contentLength)
            if ($alreadyHave -gt 0) {
                $copyLen = [Math]::Min($alreadyHave, [int]$contentLength)
                [System.Buffer]::BlockCopy($allBytes, $bodyStart, $bodyBytes, 0, $copyLen)
                $offset = $copyLen
            } else {
                $offset = 0
            }
            while ($offset -lt $contentLength) {
                $r = $Stream.Read($bodyBytes, $offset, ([int]$contentLength - $offset))
                if ($r -le 0) { break }
                $offset += $r
            }
            $bodyText = [System.Text.Encoding]::UTF8.GetString($bodyBytes, 0, $offset)
        }
    }

    return [pscustomobject]@{
        Method       = $method
        Path         = $path
        QueryString  = $query
        Headers      = $headers
        Body         = $bodyText
        BodyFilePath = $bodyFilePath
    }
}

function Write-FileStreamResponse {
    param(
        [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$ContentType = 'application/zip',
        [string]$DownloadFileName = 'modpack.zip'
    )
    $fi = Get-Item -LiteralPath $FilePath
    $safeName = ($DownloadFileName -replace '["\r\n\\]', '_')
    $headerStr = "HTTP/1.1 200 OK`r`nContent-Type: $ContentType`r`nContent-Disposition: attachment; filename=`"$safeName`"`r`nContent-Length: $($fi.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerStr)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    $fsIn = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $buf = New-Object byte[] 65536
        while ($true) {
            $r = $fsIn.Read($buf, 0, $buf.Length)
            if ($r -le 0) { break }
            $Stream.Write($buf, 0, $r)
        }
    } finally {
        $fsIn.Dispose()
    }
    $Stream.Flush()
}

function Write-TcpHttpResponse {
    param(
        [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
        [int]$StatusCode = 200,
        [string]$ContentType = 'application/json; charset=utf-8',
        [string]$Body = ''
    )
    $reason = if ($script:HttpStatusReasons.ContainsKey($StatusCode)) { $script:HttpStatusReasons[$StatusCode] } else { 'OK' }
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $headerStr = "HTTP/1.1 $StatusCode $reason`r`nContent-Type: $ContentType`r`nContent-Length: $($bodyBytes.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerStr)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($bodyBytes.Length -gt 0) {
        $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
    }
    $Stream.Flush()
}

function Write-HttpResponse {
    param(
        [Parameter(Mandatory = $true)]$Response,
        [int]$StatusCode = 200,
        [string]$ContentType = 'application/json; charset=utf-8',
        [string]$Body = ''
    )
    Write-TcpHttpResponse -Stream $Response -StatusCode $StatusCode -ContentType $ContentType -Body $Body
}

function Write-JsonResponse {
    param(
        [Parameter(Mandatory = $true)]$Response,
        [Parameter(Mandatory = $true)]$Data,
        [int]$StatusCode = 200
    )
    $json = $Data | ConvertTo-Json -Depth 12
    Write-TcpHttpResponse -Stream $Response -StatusCode $StatusCode -ContentType 'application/json; charset=utf-8' -Body $json
}

function Write-NdjsonStreamStart {
    param([Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream)
    $headerStr = "HTTP/1.1 200 OK`r`nContent-Type: application/x-ndjson; charset=utf-8`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headerStr)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    $Stream.Flush()
}

function Write-NdjsonEvent {
    param(
        [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
        [Parameter(Mandatory = $true)]$Object
    )
    $line = ($Object | ConvertTo-Json -Depth 12 -Compress) + "`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($line)
    try {
        $Stream.Write($bytes, 0, $bytes.Length)
        $Stream.Flush()
    } catch [System.IO.IOException], [System.Net.Sockets.SocketException], [System.ObjectDisposedException] {
        # Client refreshed or closed mid-stream; ignore disconnect so long jobs finish cleanly
        return
    }
}

function Read-RequestJson {
    param([Parameter(Mandatory = $true)]$Request)
    $raw = [string]$Request.Body
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Get-ModBackupCount {
    param([Parameter(Mandatory = $true)][string]$ModId)
    $safeId = Get-SafeFileName -Name $ModId
    $dir = Join-Path $script:BackupsDir $safeId
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return 0 }
    return @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue).Count
}

function Build-SafeConfigPayload {
    return [ordered]@{
        includeDisabledPlugins = [bool]$script:GuiConfig.includeDisabledPlugins
        autoHandoffToNomm      = [bool]$script:GuiConfig.autoHandoffToNomm
        maxBackupsPerMod       = [int]$script:GuiConfig.maxBackupsPerMod
        hasToken               = [bool](Get-GitHubToken)
        aiProvider             = [string](Get-ObjectProperty -Object $script:GuiConfig -Name 'aiProvider' -Default 'commandcode')
        aiBaseUrl              = [string](Get-ObjectProperty -Object $script:GuiConfig -Name 'aiBaseUrl' -Default 'https://api.commandcode.ai/provider/v1')
        aiModel                = [string](Get-ObjectProperty -Object $script:GuiConfig -Name 'aiModel' -Default '')
        hasAiKey               = [bool](Get-AiApiKey)
        githubModCount         = @($script:GuiConfig.githubMods | Where-Object { $_ }).Count
        gameDir                = [string]$script:ResolvedGameDir
    }
}

function Build-StatusPayload {
    param($ScanResult)
    $mods = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($ScanResult.Items)) {
        $m = $item.Mod
        $repoDisplay = ''
        if ($m.GitHubOwner -and $m.GitHubRepoName) {
            $repoDisplay = "$($m.GitHubOwner)/$($m.GitHubRepoName)"
        }
        $isPreRelease = $false
        if ($null -ne $item.GitHubRelease) {
            $isPreRelease = [bool]$item.GitHubRelease.IsPre
        }
        $nommTargetId = if ($null -ne $item.NomnomRecord) { [string]$item.NomnomRecord.Id } else { '' }
        $displayName = if ($null -ne $item.NomnomRecord -and -not [string]::IsNullOrWhiteSpace($item.NomnomRecord.DisplayName)) {
            [string]$item.NomnomRecord.DisplayName
        } elseif ($m.Id -notmatch '\.') {
            ([string]$m.Id -replace '[-_]+', ' ').Trim()
        } else {
            [string]$m.Id
        }
        $authorsText = if ($null -ne $item.NomnomRecord -and @($item.NomnomRecord.Authors).Count -gt 0) {
            (@($item.NomnomRecord.Authors) -join ', ')
        } elseif ($m.GitHubOwner) {
            [string]$m.GitHubOwner
        } else {
            ''
        }
        $descText = if ($null -ne $item.NomnomRecord) { [string]$item.NomnomRecord.Description } else { '' }
        $contribText = if ($null -ne $item.NomnomRecord -and @($item.NomnomRecord.Contributors).Count -gt 0) { (@($item.NomnomRecord.Contributors) -join ', ') } else { '' }
        $imgUrl = if ($null -ne $item.NomnomRecord) { [string]$item.NomnomRecord.ImageUrl } else { '' }
        $urlsArr = if ($null -ne $item.NomnomRecord) { [object[]]@($item.NomnomRecord.Urls | Where-Object { $_ }) } else { [object[]]@() }
        $tagsArr = if ($null -ne $item.NomnomRecord) { [object[]]@($item.NomnomRecord.Tags | Where-Object { $_ }) } else { [object[]]@() }
        $dlCount = if ($null -ne $item.NomnomRecord) { [int]$item.NomnomRecord.DownloadCount } else { 0 }
        $clientSrv = if ($null -ne $item.NomnomRecord) { [string]$item.NomnomRecord.IsClientOrServer } else { '' }
        $aiFlag = if ($null -ne $item.NomnomRecord) { [string]$item.NomnomRecord.IsAiAssisted } else { '' }
        $cfgList = New-Object System.Collections.Generic.List[string]
        $modKindVal = [string](Get-ObjectProperty -Object $m -Name 'Kind' -Default 'folder')
        $modFolderVal = [string](Get-ObjectProperty -Object $m -Name 'FolderPath' -Default '')
        if ($modKindVal -ne 'file' -and -not [string]::IsNullOrWhiteSpace($modFolderVal)) {
            try {
                if (Test-Path -LiteralPath $modFolderVal -PathType Container) {
                    $rootFull = [System.IO.Path]::GetFullPath($modFolderVal).TrimEnd('\', '/')
                    $prefixLen = $rootFull.Length + 1
                    $cfgItems = @(Get-ChildItem -LiteralPath $modFolderVal -Recurse -File -Filter '*.cfg' -ErrorAction SilentlyContinue)
                    foreach ($cf in ($cfgItems | Sort-Object FullName)) {
                        $rel = [System.IO.Path]::GetFullPath($cf.FullName).Substring($prefixLen)
                        $parts = @($rel -split '[\\/]')
                        if ($m.Id -ieq $script:BlueprinterId -and $parts.Count -gt 1 -and $parts[0] -ieq 'addons') { continue }
                        $cfgList.Add($rel)
                    }
                }
            } catch { }
        }
        $settingsFilesArr = [object[]]$cfgList.ToArray()
        $mods.Add([ordered]@{
            id                 = [string]$m.Id
            displayName        = $displayName
            authors            = $authorsText
            contributors       = $contribText
            description        = $descText
            imageUrl           = $imgUrl
            urls               = $urlsArr
            tags               = $tagsArr
            downloadCount      = $dlCount
            isClientOrServer   = $clientSrv
            isAiAssisted       = $aiFlag
            source             = [string]$m.Source
            kind               = $modKindVal
            location           = [string]$m.Location
            type               = [string]$m.Type
            repo               = $repoDisplay
            installedVersion   = [string]$m.Version
            metaVersion        = [string](Get-ObjectProperty -Object $m -Name 'MetaVersion' -Default $m.Version)
            isCustomBuild         = [bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false)
            customBuildReason     = [string](Get-ObjectProperty -Object $m -Name 'CustomBuildReason' -Default '')
            hasVersionMismatch    = [bool](Get-ObjectProperty -Object $m -Name 'HasVersionMismatch' -Default $false)
            versionMismatchReason = [string](Get-ObjectProperty -Object $m -Name 'VersionMismatchReason' -Default '')
            dllFileName        = [string](Get-ObjectProperty -Object $m -Name 'DllFileName' -Default '')
            dllPluginName      = [string](Get-ObjectProperty -Object $m -Name 'DllPluginName' -Default '')
            dllPluginVersion   = [string](Get-ObjectProperty -Object $m -Name 'DllPluginVersion' -Default '')
            dllProductVersion  = [string](Get-ObjectProperty -Object $m -Name 'DllProductVersion' -Default '')
            nomnomVersion      = [string]$item.NomnomVersion
            githubVersion      = [string]$item.GitHubVersion
            status             = [string]$item.Status
            error              = [string]$item.Error
            isPinned           = [bool]$m.IsPinned
            includePrereleases = [bool]$m.IncludePrereleases
            isPreRelease       = $isPreRelease
            assetPattern       = [string]$m.AssetPattern
            nomnomId           = $nommTargetId
            backupCount        = (Get-ModBackupCount -ModId $m.Id)
            settingsFiles      = $settingsFilesArr
        })
    }

    $unmanaged = New-Object System.Collections.Generic.List[object]
    foreach ($u in @($ScanResult.UnmanagedMods)) {
        $unmanaged.Add([ordered]@{
            name = [string]$u.Name
            kind = [string]$u.Kind
        })
    }

    $resetLocal = $null
    if ($null -ne $script:LastRateLimit.ResetUtc) {
        $resetLocal = $script:LastRateLimit.ResetUtc.ToLocalTime().ToString('HH:mm:ss')
    }

    $uninstalled = Get-UninstalledModBackups -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -NomnomIndex (Get-ObjectProperty -Object $ScanResult -Name 'NomnomIndex')

    return [ordered]@{
        ok          = $true
        toolVersion = $script:ToolVersion
        gameDir     = $script:ResolvedGameDir
        nomnomCount = [int]$ScanResult.NomnomCount
        rateLimit   = [ordered]@{
            remaining = $script:LastRateLimit.Remaining
            limit     = $script:LastRateLimit.Limit
            resetAt   = $resetLocal
        }
        config      = (Build-SafeConfigPayload)
        mods        = @($mods.ToArray())
        unmanaged   = @($unmanaged.ToArray())
        uninstalled = $uninstalled
        notices     = [object[]]@(Pop-RecoveryNotices)
    }
}

function Format-AssetCandidates {
    param($Candidates)
    $list = New-Object System.Collections.Generic.List[object]
    $arr = @($Candidates | Where-Object { $_ })
    for ($i = 0; $i -lt $arr.Count; $i++) {
        $c = $arr[$i]
        $list.Add([ordered]@{
            name        = [string]$c.Name
            size        = [long]$c.Size
            url         = [string]$c.Url
            recommended = ($i -eq 0)
        })
    }
    # Unary comma prevents PowerShell 5.1 from unwrapping a 1-element array into a single object
    $result = [object[]]$list.ToArray()
    return , $result
}

if ($Port -le 0) { $Port = Get-FreeTcpPort }
$sessionToken = New-SessionToken
$prefix = "http://127.0.0.1:$Port/"

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()

Write-AppLog -Message "GUI server listening at $prefix (NoBrowser=$NoBrowser)"

if (-not $NoBrowser) {
    $browserExe = Find-AppBrowserExe
    if ($browserExe) {
        Start-Process -FilePath $browserExe -ArgumentList "--app=$prefix", "--window-size=1180,780" | Out-Null
    } else {
        Start-Process -FilePath $prefix | Out-Null
    }
}

$running = $true
$currentPageId = ''
$shutdownDeadlineUtc = $null
$shutdownDelaySeconds = 5
try {
    while ($running) {
        if ($null -ne $shutdownDeadlineUtc) {
            while (-not $listener.Pending()) {
                if ([DateTime]::UtcNow -ge $shutdownDeadlineUtc) {
                    $running = $false
                    break
                }
                Start-Sleep -Milliseconds 100
            }
            if (-not $running) { break }
        }
        $client = $null
        $stream = $null
        try {
            $client = $listener.AcceptTcpClient()
            $client.ReceiveTimeout = 10000
            $client.SendTimeout = 30000
            $stream = $client.GetStream()
            $req = Read-HttpRequest -Stream $stream
            if ($null -eq $req) { continue }
        } catch {
            if (-not $running) { break }
            Write-AppLog -Level 'ERROR' -Message "Listener accept/read failed: $($_.Exception.Message)"
            if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
            if ($null -ne $client) { try { $client.Close() } catch { } }
            continue
        }

        $res = $stream
        $path = $req.Path
        $method = $req.Method

        try {
            # Serve main HTML without requiring token (injects per-session token and per-load page id)
            if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
                if (-not (Test-Path -LiteralPath $uiPath -PathType Leaf)) {
                    Write-HttpResponse -Response $res -StatusCode 500 -ContentType 'text/plain; charset=utf-8' -Body 'ui.html not found.'
                    continue
                }
                $shutdownDeadlineUtc = $null
                $currentPageId = [guid]::NewGuid().ToString('N')
                $script:GuiConfig = Load-Config
                $initCfgJson = (Build-SafeConfigPayload | ConvertTo-Json -Depth 5 -Compress)
                $html = [System.IO.File]::ReadAllText($uiPath, [System.Text.Encoding]::UTF8)
                $html = $html.Replace('__SESSION_TOKEN__', $sessionToken)
                $html = $html.Replace('__PAGE_ID__', $currentPageId)
                $html = $html.Replace('__INITIAL_CONFIG__', $initCfgJson)
                Write-HttpResponse -Response $res -StatusCode 200 -ContentType 'text/html; charset=utf-8' -Body $html
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/favicon.ico') {
                Write-HttpResponse -Response $res -StatusCode 204 -ContentType 'image/x-icon' -Body ''
                continue
            }

            # Token authentication for all /api/* routes
            if ($path.StartsWith('/api/')) {
                $hdrToken = $req.Headers['X-Session-Token']
                $qryToken = $req.QueryString['token']
                $provided = if ($hdrToken) { $hdrToken } else { $qryToken }
                if ($provided -cne $sessionToken) {
                    Write-JsonResponse -Response $res -StatusCode 403 -Data ([ordered]@{ ok = $false; error = 'Invalid or missing session token.' })
                    continue
                }
            }

            if ($method -eq 'GET' -and $path -eq '/api/ping') {
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; version = $script:ToolVersion })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/shutdown') {
                $reqPageId = [string]$req.QueryString['pageId']
                if ([string]::IsNullOrWhiteSpace($reqPageId) -and -not [string]::IsNullOrWhiteSpace([string]$req.Body)) {
                    try {
                        $sb = Read-RequestJson -Request $req
                        $reqPageId = [string](Get-ObjectProperty -Object $sb -Name 'pageId' -Default '')
                    } catch { }
                }
                if (-not [string]::IsNullOrWhiteSpace($currentPageId) -and -not [string]::IsNullOrWhiteSpace($reqPageId) -and $reqPageId -cne $currentPageId) {
                    Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; ignored = $true })
                    continue
                }
                $shutdownDeadlineUtc = [DateTime]::UtcNow.AddSeconds($shutdownDelaySeconds)
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; pending = $true })
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/status') {
                $script:GuiConfig = Load-Config
                $script:GuiState = Load-State
                $scan = Invoke-ModScan -Config $script:GuiConfig -State $script:GuiState -Quiet
                $script:LastScan = $scan
                Write-JsonResponse -Response $res -Data (Build-StatusPayload -ScanResult $scan)
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/status/stream') {
                Write-NdjsonStreamStart -Stream $res
                try {
                    $script:GuiConfig = Load-Config
                    $script:GuiState = Load-State
                    $cb = {
                        param($msg, $cur, $tot, $modId)
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                            type    = 'progress'
                            message = [string]$msg
                            current = [int]$cur
                            total   = [int]$tot
                            modId   = [string]$modId
                        })
                    }
                    $scan = Invoke-ModScan -Config $script:GuiConfig -State $script:GuiState -Quiet -ProgressCallback $cb
                    $script:LastScan = $scan
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type = 'done'
                        data = (Build-StatusPayload -ScanResult $scan)
                    })
                } catch {
                    Write-AppLog -Level 'ERROR' -Message "Status stream failed: $($_.Exception.Message)"
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type = 'done'
                        data = ([ordered]@{ ok = $false; error = $_.Exception.Message })
                    })
                }
                continue
            }

            if ($method -eq 'POST' -and ($path -eq '/api/update' -or $path -eq '/api/update/stream')) {
                $isStream = ($path -eq '/api/update/stream')
                $body = Read-RequestJson -Request $req
                $requestedItems = @(Get-ObjectProperty -Object $body -Name 'items' -Default @() | Where-Object { $_ })
                if ($isStream) { Write-NdjsonStreamStart -Stream $res }
                $emit = {
                    param($msg, $cur, $tot, $modId)
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                            type    = 'progress'
                            message = [string]$msg
                            current = [int]$cur
                            total   = [int]$tot
                            modId   = [string]$modId
                        })
                    }
                }
                if ($null -eq $script:LastScan) {
                    & $emit 'Scanning installed mods...' 0 $requestedItems.Count ''
                    $script:LastScan = Invoke-ModScan -Config $script:GuiConfig -State $script:GuiState -Quiet
                }

                try {
                    Assert-GameNotRunning -Action 'updating mods'
                } catch {
                    $blockedPayload = [ordered]@{ ok = $false; error = $_.Exception.Message; results = @() }
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{ type = 'done'; data = $blockedPayload })
                    } else {
                        Write-JsonResponse -Response $res -StatusCode 409 -Data $blockedPayload
                    }
                    continue
                }

                $outcomes = New-Object System.Collections.Generic.List[object]
                $totalItems = $requestedItems.Count
                $idxItem = 0
                foreach ($reqItem in $requestedItems) {
                    $idxItem++
                    $reqId = [string](Get-ObjectProperty -Object $reqItem -Name 'id' -Default '')
                    $reqAsset = [string](Get-ObjectProperty -Object $reqItem -Name 'assetName' -Default '')
                    $confirmCustom = [bool](Get-ObjectProperty -Object $reqItem -Name 'confirmCustomBuild' -Default $false)
                    $scanItem = @($script:LastScan.Items | Where-Object { $_.Mod.Id -ieq $reqId }) | Select-Object -First 1
                    if ($null -eq $scanItem) {
                        $outcomes.Add([ordered]@{ id = $reqId; ok = $false; error = 'Mod not found in latest scan.' })
                        continue
                    }
                    $m = $scanItem.Mod
                    if ([bool](Get-ObjectProperty -Object $m -Name 'IsCustomBuild' -Default $false) -and -not $confirmCustom) {
                        $cReason = [string](Get-ObjectProperty -Object $m -Name 'CustomBuildReason' -Default '')
                        $cLabel = if ($cReason) { $cReason } else { "DLL version $($m.Version) differs from meta.json" }
                        $outcomes.Add([ordered]@{
                            id                      = $m.Id
                            ok                      = $false
                            needsCustomBuildConfirm = $true
                            customBuildReason       = $cReason
                            error                   = "Skipped custom build ($cLabel) — explicit confirmation required."
                        })
                        continue
                    }
                    try {
                        if ($scanItem.Status -eq 'NOMM-HANDOFF') {
                            & $emit "Migrating $($m.Id) to NOMM ($idxItem/$totalItems)..." $idxItem $totalItems $m.Id
                            $hRes = Invoke-NommHandoff -GitHubMod $m -NomnomRecord $scanItem.NomnomRecord -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -MaxBackups $script:GuiConfig.maxBackupsPerMod
                            $msg = if ($hRes.Upgraded) { "Handed off to NOMM '$($hRes.NommId)' and upgraded to $($hRes.Version)" } else { "Handed off to NOMM '$($hRes.NommId)' (kept newer local $($hRes.Version))" }
                            if ([bool](Get-ObjectProperty -Object $hRes -Name 'KeptDisabled' -Default $false)) { $msg = "$msg (kept disabled)" }
                            Write-AppLog -Message $msg
                            $outcomes.Add([ordered]@{ id = $m.Id; ok = $true; action = 'handoff'; message = $msg; version = $hRes.Version })
                        } elseif ($scanItem.Status -eq 'UPDATE' -and $null -ne $scanItem.GitHubRelease) {
                            $rel = $scanItem.GitHubRelease
                            $selectedAsset = $null
                            $derivedPattern = ''
                            if (-not [string]::IsNullOrWhiteSpace($reqAsset)) {
                                $candidates = @(Get-CandidateModAssets -Assets $rel.Assets -ModType $m.Type -ExistingFileName $m.FileName)
                                $selectedAsset = @($candidates | Where-Object { $_.Name -ceq $reqAsset }) | Select-Object -First 1
                                if ($null -eq $selectedAsset) {
                                    $outcomes.Add([ordered]@{ id = $m.Id; ok = $false; error = "Selected asset '$reqAsset' not found." })
                                    continue
                                }
                                $derivedPattern = ConvertTo-AssetWildcard -FileName $selectedAsset.Name
                            } else {
                                $sel = Select-ReleaseAsset -Assets $rel.Assets -ModType $m.Type -ExistingFileName $m.FileName -AssetPattern $m.AssetPattern
                                if ($null -eq $sel.Selected) {
                                    $outcomes.Add([ordered]@{ id = $m.Id; ok = $false; error = $sel.Error })
                                    continue
                                }
                                if ($sel.Ambiguous -and @($sel.Candidates).Count -gt 1) {
                                    $outcomes.Add([ordered]@{
                                        id                  = $m.Id
                                        ok                  = $false
                                        needsAssetSelection = $true
                                        version             = $rel.Version
                                        candidates          = (Format-AssetCandidates -Candidates $sel.Candidates)
                                    })
                                    continue
                                }
                                $selectedAsset = $sel.Selected
                                $derivedPattern = $sel.DerivedPattern
                            }

                            if ($derivedPattern -and [string]::IsNullOrWhiteSpace($m.AssetPattern) -and -not [string]::IsNullOrWhiteSpace($reqAsset)) {
                                if ($m.Source -eq 'NOMM') {
                                    Set-ModOverride -Config $script:GuiConfig -ModId $m.Id -Updates @{ assetPattern = $derivedPattern }
                                } elseif ($null -ne $m.ConfigEntry) {
                                    $m.ConfigEntry | Add-Member -MemberType NoteProperty -Name 'assetPattern' -Value $derivedPattern -Force
                                    Save-Config -Config $script:GuiConfig
                                }
                            }

                            $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $selectedAsset.Name)
                            try {
                                & $emit "Downloading $($selectedAsset.Name) ($idxItem/$totalItems)..." $idxItem $totalItems $m.Id
                                Invoke-DownloadFile -Url $selectedAsset.Url -DestinationPath $tmpFile -ExpectedSize ([long](Get-ObjectProperty -Object $selectedAsset -Name 'Size' -Default 0))
                                Assert-GameNotRunning -Action 'updating mods'
                                & $emit "Backing up $($m.Id) ($idxItem/$totalItems)..." $idxItem $totalItems $m.Id
                                $updGhMeta = if ($m.Source -eq 'GitHub') { Get-ObjectProperty -Object $m -Name 'ConfigEntry' -Default $null } else { $null }
                                $updBackupPath = ''
                                if (Test-Path -LiteralPath $m.FolderPath) {
                                    $updBackupPath = [string](Backup-ModFolder -ModId $m.Id -FolderPath $m.FolderPath -MaxBackups $script:GuiConfig.maxBackupsPerMod -GitHubMetadata $updGhMeta)
                                    if ([string]::IsNullOrWhiteSpace($updBackupPath)) {
                                        throw "Failed to create backup before updating '$($m.Id)'."
                                    }
                                }
                                & $emit "Installing $($m.Id) $($rel.Version) ($idxItem/$totalItems)..." $idxItem $totalItems $m.Id
                                $updNotices = New-Object System.Collections.Generic.List[string]
                                $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $selectedAsset.Name -TargetFolder $m.FolderPath -ModId $m.Id -BackupPath $updBackupPath -Notices $updNotices

                                if ($m.Source -eq 'NOMM') {
                                    Update-ModMetaJson -MetaPath $m.MetaPath -ExistingMeta $m.Meta -Version $rel.Version -FileName $selectedAsset.Name -DownloadUrl $selectedAsset.Url -Hash $hash -IsPreRelease $rel.IsPre
                                } else {
                                    $entry = $m.ConfigEntry
                                    $entry | Add-Member -MemberType NoteProperty -Name 'installedVersion' -Value $rel.Version -Force
                                    $entry | Add-Member -MemberType NoteProperty -Name 'installedTag' -Value $rel.TagName -Force
                                    $entry | Add-Member -MemberType NoteProperty -Name 'installedAsset' -Value $selectedAsset.Name -Force
                                    $entry | Add-Member -MemberType NoteProperty -Name 'downloadUrl' -Value $selectedAsset.Url -Force
                                    Save-Config -Config $script:GuiConfig
                                }
                                $msg = "Updated $($m.Id): $($m.Version) -> $($rel.Version) ($($selectedAsset.Name))"
                                Write-AppLog -Message $msg
                                $outcomes.Add([ordered]@{ id = $m.Id; ok = $true; action = 'update'; message = $msg; version = $rel.Version })
                            } finally {
                                if (Test-Path -LiteralPath $tmpFile) {
                                    Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                                }
                            }
                        } else {
                            $outcomes.Add([ordered]@{ id = $m.Id; ok = $false; error = "No update pending (status: $($scanItem.Status))." })
                        }
                    } catch {
                        Write-AppLog -Level 'ERROR' -Message "GUI update failed for $($m.Id): $($_.Exception.Message)"
                        $outcomes.Add([ordered]@{ id = $m.Id; ok = $false; error = $_.Exception.Message })
                    }
                }
                $donePayload = [ordered]@{ ok = $true; results = @($outcomes.ToArray()) }
                if ($isStream) {
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{ type = 'done'; data = $donePayload })
                } else {
                    Write-JsonResponse -Response $res -Data $donePayload
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/add/preview') {
                $body = Read-RequestJson -Request $req
                $url = [string](Get-ObjectProperty -Object $body -Name 'url' -Default '')
                $usePre = [bool](Get-ObjectProperty -Object $body -Name 'includePrereleases' -Default $false)
                $gh = ConvertFrom-GitHubUrl -InputUrl $url
                if ($null -eq $gh) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Invalid GitHub URL. Use https://github.com/owner/repo or owner/repo.' })
                    continue
                }
                $nomnom = Get-NomnomIndex -Config $script:GuiConfig -State $script:GuiState -Quiet
                $existingNomnom = if ($nomnom.ByRepo.ContainsKey($gh.Key)) { @($nomnom.ByRepo[$gh.Key])[0] } else { $null }
                $ghRel = Get-LatestGitHubRelease -Owner $gh.Owner -Repo $gh.Repo -State $script:GuiState -IncludePrereleases $usePre
                Save-State -State $script:GuiState
                if ($null -ne $ghRel.Error) {
                    Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = $ghRel.Error })
                    continue
                }
                $candidates = @(Get-CandidateModAssets -Assets $ghRel.Assets)
                if ($candidates.Count -eq 0) {
                    Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = 'No compatible Windows mod assets (.zip, .dll, .nobp) found in latest release.' })
                    continue
                }
                $hasDirectNobp = (@($candidates | Where-Object { $_.Name -like '*.nobp' }).Count -gt 0)
                $repoMeta = if ($null -eq $existingNomnom -and -not $hasDirectNobp) {
                    $m = Get-GitHubRepoMetadata -Owner $gh.Owner -Repo $gh.Repo -State $script:GuiState
                    Save-State -State $script:GuiState
                    $m
                } else { $null }
                $previewDet = Resolve-GitHubModTypePreview -RepoKey $gh.Key -ExistingNomnom $existingNomnom -Candidates $candidates -Release $ghRel -RepoMetadata $repoMeta
                $suggestedType = [string]$previewDet.Type
                $script:LastAddPreview = @{
                    Gh             = $gh
                    ExistingNomnom = $existingNomnom
                    NomnomIndex    = $nomnom
                    Release        = $ghRel
                    UsePre         = $usePre
                    Candidates     = $candidates
                }
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok                  = $true
                    repoKey             = $gh.Key
                    existingNomnomId    = if ($null -ne $existingNomnom) { [string]$existingNomnom.Id } else { '' }
                    version             = [string]$ghRel.Version
                    tagName             = [string]$ghRel.TagName
                    isPre               = [bool]$ghRel.IsPre
                    suggestedType       = $suggestedType
                    detectionConfidence = [string]$previewDet.Confidence
                    detectionReason     = [string]$previewDet.Reason
                    candidates          = (Format-AssetCandidates -Candidates $candidates)
                })
                continue
            }

            if ($method -eq 'POST' -and ($path -eq '/api/add/install' -or $path -eq '/api/add/install/stream')) {
                $isStream = ($path -eq '/api/add/install/stream')
                $body = Read-RequestJson -Request $req
                $url = [string](Get-ObjectProperty -Object $body -Name 'url' -Default '')
                $modType = [string](Get-ObjectProperty -Object $body -Name 'type' -Default 'plugin')
                if ($modType -notin @('plugin', 'addon')) { $modType = 'plugin' }
                $autoDetectType = if ($null -ne $body -and $null -ne $body.PSObject.Properties['autoDetectType']) { [bool]$body.autoDetectType } else { $true }
                $usePre = [bool](Get-ObjectProperty -Object $body -Name 'includePrereleases' -Default $false)
                $assetName = [string](Get-ObjectProperty -Object $body -Name 'assetName' -Default '')

                if ($isStream) { Write-NdjsonStreamStart -Stream $res }
                $emit = {
                    param($msg, $cur, $tot)
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                            type    = 'progress'
                            message = [string]$msg
                            current = [int]$cur
                            total   = [int]$tot
                        })
                    }
                }
                $replyDone = {
                    param($data, $statusCode = 200)
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{ type = 'done'; data = $data })
                    } else {
                        Write-JsonResponse -Response $res -StatusCode $statusCode -Data $data
                    }
                }

                $gh = ConvertFrom-GitHubUrl -InputUrl $url
                if ($null -eq $gh) {
                    & $replyDone ([ordered]@{ ok = $false; error = 'Invalid GitHub URL.' }) 400
                    continue
                }
                $preview = $script:LastAddPreview
                if ($null -eq $preview -or $preview.Gh.Key -ine $gh.Key -or $preview.UsePre -ne $usePre) {
                    & $emit 'Fetching latest release info...' 1 4
                    $nomnom = Get-NomnomIndex -Config $script:GuiConfig -State $script:GuiState -Quiet
                    $existingNomnom = if ($nomnom.ByRepo.ContainsKey($gh.Key)) { @($nomnom.ByRepo[$gh.Key])[0] } else { $null }
                    $ghRel = Get-LatestGitHubRelease -Owner $gh.Owner -Repo $gh.Repo -State $script:GuiState -IncludePrereleases $usePre
                    Save-State -State $script:GuiState
                    if ($null -ne $ghRel.Error) {
                        & $replyDone ([ordered]@{ ok = $false; error = $ghRel.Error }) 404
                        continue
                    }
                    $preview = @{
                        Gh             = $gh
                        ExistingNomnom = $existingNomnom
                        NomnomIndex    = $nomnom
                        Release        = $ghRel
                        UsePre         = $usePre
                        Candidates     = @(Get-CandidateModAssets -Assets $ghRel.Assets -ModType $modType)
                    }
                }

                $picked = if ($assetName) {
                    @($preview.Candidates | Where-Object { $_.Name -ceq $assetName }) | Select-Object -First 1
                } else {
                    @($preview.Candidates) | Select-Object -First 1
                }
                if ($null -eq $picked) {
                    & $replyDone ([ordered]@{ ok = $false; error = 'Selected asset not found.' }) 400
                    continue
                }

                $existingNomnom = $preview.ExistingNomnom
                $ghRel = $preview.Release
                $modName = if ($null -ne $existingNomnom) { [string]$existingNomnom.Id } else { [string]$gh.Repo }
                $previewNomnom = Get-ObjectProperty -Object $preview -Name 'NomnomIndex' -Default $null
                $disabledHit = Find-DisabledModCopy -GameDir $script:ResolvedGameDir -ModIds @($modName, [string]$gh.Repo) -RepoKey $gh.Key -Config $script:GuiConfig -NomnomIndex $previewNomnom
                if ($null -ne $disabledHit) {
                    & $replyDone ([ordered]@{ ok = $false; error = "$($disabledHit.Id) is already installed but disabled. Enable it, then update it." }) 409
                    continue
                }
                $pluginsDir = Join-Path $script:ResolvedGameDir 'BepInEx\plugins'
                $addonsDir = Join-Path $pluginsDir "$script:BlueprinterId\addons"
                $preTargetFolder = if ($modType -eq 'addon') { Join-Path $addonsDir $modName } else { Join-Path $pluginsDir $modName }
                if (Test-Path -LiteralPath $preTargetFolder) {
                    try {
                        Assert-GameNotRunning -Action 'overwriting an installed mod'
                    } catch {
                        & $replyDone ([ordered]@{ ok = $false; error = $_.Exception.Message }) 409
                        continue
                    }
                }

                $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-gh-{0}-{1}" -f [guid]::NewGuid().ToString('N'), $picked.Name)
                try {
                    & $emit "Downloading $($picked.Name)..." 2 4
                    Invoke-DownloadFile -Url $picked.Url -DestinationPath $tmpFile -ExpectedSize ([long](Get-ObjectProperty -Object $picked -Name 'Size' -Default 0))
                    if ($autoDetectType -and $null -eq $existingNomnom) {
                        $verified = Test-ModAssetIsBlueprinterAddon -AssetPath $tmpFile -AssetFileName $picked.Name -GameDir $script:ResolvedGameDir
                        if ($verified.Confidence -eq 'high' -and $verified.Type -ne $modType) {
                            $modType = [string]$verified.Type
                            $label = if ($modType -eq 'addon') { 'Blueprinter Addon' } else { 'BepInEx Plugin' }
                            & $emit "Detected $label ($($verified.Reason)) — installing..." 3 4
                        } else {
                            & $emit "Installing files to $modType folder..." 3 4
                        }
                    } else {
                        & $emit "Installing files to $modType folder..." 3 4
                    }
                    $targetFolder = if ($modType -eq 'addon') { Join-Path $addonsDir $modName } else { Join-Path $pluginsDir $modName }
                    $addBackupPath = ''
                    if (Test-Path -LiteralPath $targetFolder) {
                        Assert-GameNotRunning -Action 'overwriting an installed mod'
                        & $emit "Backing up existing $modName..." 3 4
                        $existingGhEntry = @($script:GuiConfig.githubMods | Where-Object { $_ -and ($_.name -ieq $modName -or $_.repo -ieq $gh.Key) }) | Select-Object -First 1
                        $addBackupPath = [string](Backup-ModFolder -ModId $modName -FolderPath $targetFolder -MaxBackups $script:GuiConfig.maxBackupsPerMod -GitHubMetadata $existingGhEntry)
                        if ([string]::IsNullOrWhiteSpace($addBackupPath)) {
                            throw "Failed to create backup before overwriting '$modName'."
                        }
                    }
                    $hash = Install-ModAsset -AssetPath $tmpFile -AssetFileName $picked.Name -TargetFolder $targetFolder -ModId $modName -BackupPath $addBackupPath
                    & $emit 'Saving metadata...' 4 4
                    if ($null -ne $existingNomnom) {
                        $nArt = if ($usePre -and $null -ne $existingNomnom.LatestAny) { $existingNomnom.LatestAny } else { $existingNomnom.LatestStable }
                        $deps = if ($null -ne $nArt) { @(Get-ObjectProperty -Object $nArt -Name 'dependencies' -Default @() | Where-Object { $_ }) } else { @() }
                        $incomp = if ($null -ne $nArt) { @(Get-ObjectProperty -Object $nArt -Name 'incompatibilities' -Default @() | Where-Object { $_ }) } else { @() }
                        $metaJson = ConvertTo-NommMetaJson `
                            -Id $existingNomnom.Id `
                            -FileName $picked.Name `
                            -Version $ghRel.Version `
                            -Category $(if ($ghRel.IsPre) { 'preRelease' } else { 'release' }) `
                            -Type $modType `
                            -GameVersion $(if ($null -ne $nArt) { Get-ObjectProperty -Object $nArt -Name 'gameVersion' } else { $null }) `
                            -DownloadUrl $picked.Url `
                            -Hash $hash `
                            -Extends $existingNomnom.Extends `
                            -Dependencies $deps `
                            -Incompatibilities $incomp
                        Write-Utf8NoBom -Path (Join-Path $targetFolder 'meta.json') -Content $metaJson
                        $bakNote = if (-not [string]::IsNullOrWhiteSpace($addBackupPath)) { ' (backup saved)' } else { '' }
                        $msg = "Installed '$($existingNomnom.Id)' ($($ghRel.Version)) in NOMM-compatible format$bakNote."
                    } else {
                        $script:GuiConfig.githubMods = @($script:GuiConfig.githubMods | Where-Object { $_.repo -ine $gh.Key })
                        $script:GuiConfig.githubMods = @($script:GuiConfig.githubMods) + ([pscustomobject]@{
                            name               = $modName
                            repo               = $gh.Key
                            type               = $modType
                            includePrereleases = $usePre
                            assetPattern       = (ConvertTo-AssetWildcard -FileName $picked.Name)
                            installedVersion   = $ghRel.Version
                            installedTag       = $ghRel.TagName
                            installedAsset     = $picked.Name
                            downloadUrl        = $picked.Url
                        })
                        Save-Config -Config $script:GuiConfig
                        $typeLabel = if ($modType -eq 'addon') { 'Blueprinter Addon' } else { 'BepInEx Plugin' }
                        $bakNote = if (-not [string]::IsNullOrWhiteSpace($addBackupPath)) { ' (backup saved)' } else { '' }
                        $msg = "Installed '$modName' ($($ghRel.Version)) as $typeLabel$bakNote."
                    }
                    $keptRes = Restore-KeptMaps -ModId $modName -TargetFolder $targetFolder
                    if (-not [string]::IsNullOrWhiteSpace($keptRes.Message)) { $msg = "$msg $($keptRes.Message)" }
                    if (-not [string]::IsNullOrWhiteSpace($keptRes.Warning)) { $msg = "$msg Warning: $($keptRes.Warning)" }
                    Write-AppLog -Message $msg
                    & $replyDone ([ordered]@{ ok = $true; id = $modName; version = $ghRel.Version; installedType = $modType; message = $msg; warning = $keptRes.Warning }) 200
                } catch {
                    Write-AppLog -Level 'ERROR' -Message "GUI add/install failed: $($_.Exception.Message)"
                    & $replyDone ([ordered]@{ ok = $false; error = $_.Exception.Message }) 500
                } finally {
                    if (Test-Path -LiteralPath $tmpFile) {
                        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                    }
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/mod/toggle') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $enabled = [bool](Get-ObjectProperty -Object $body -Name 'enabled' -Default $false)
                if ([string]::IsNullOrWhiteSpace($id)) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Missing mod id.' })
                    continue
                }
                # Ensure we can locate disabled mods even if includeDisabledPlugins is toggled off
                $scanCfg = [pscustomobject]@{
                    includeDisabledPlugins = $true
                    pinnedMods             = $script:GuiConfig.pinnedMods
                    modOverrides           = $script:GuiConfig.modOverrides
                    githubMods             = $script:GuiConfig.githubMods
                }
                $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $scanCfg
                $target = (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods)) | Where-Object { $_.Id -ieq $id } | Select-Object -First 1
                if ($null -eq $target) {
                    Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "Mod '$id' not found." })
                    continue
                }
                try {
                    $toggleRes = Set-ModEnabledState -Mod $target -Enable $enabled -GameDir $script:ResolvedGameDir
                    if ($null -ne $script:LastScan) {
                        $cached = @($script:LastScan.Items | Where-Object { $_.Mod.Id -ieq $id }) | Select-Object -First 1
                        if ($null -ne $cached) {
                            $cached.Mod.Location = $toggleRes.Location
                            $cached.Mod.FolderPath = $toggleRes.FolderPath
                        }
                    }
                    $stateWord = if ($enabled) { 'Enabled' } else { 'Disabled' }
                    $msg = "$stateWord '$($target.Id)'."
                    Write-AppLog -Message $msg
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok       = $true
                        id       = $target.Id
                        enabled  = $toggleRes.Enabled
                        location = $toggleRes.Location
                        message  = $msg
                    })
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 409 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                }
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/catalog') {
                $script:GuiConfig = Load-Config
                $script:GuiState = Load-State
                $nomnom = Get-NomnomIndex -Config $script:GuiConfig -State $script:GuiState -Quiet
                $scanCfg = [pscustomobject]@{
                    includeDisabledPlugins = $true
                    pinnedMods             = $script:GuiConfig.pinnedMods
                    modOverrides           = $script:GuiConfig.modOverrides
                    githubMods             = $script:GuiConfig.githubMods
                }
                $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $scanCfg -NomnomIndex $nomnom
                $installedMap = @{}
                foreach ($im in (@($installed.NommMods) + @($installed.GitHubMods))) {
                    $installedMap[$im.Id.ToLowerInvariant()] = [pscustomobject]@{
                        Location = $im.Location
                        Enabled  = ($im.Location -ne 'disabled')
                        Version  = $im.Version
                    }
                    if ($im.RepoKey) {
                        $installedMap['repo:' + $im.RepoKey] = [pscustomobject]@{
                            Location = $im.Location
                            Enabled  = ($im.Location -ne 'disabled')
                            Version  = $im.Version
                        }
                    }
                }

                $catalogList = New-Object System.Collections.Generic.List[object]
                foreach ($rec in $nomnom.ById.Values) {
                    $art = if ($null -ne $rec.LatestStable) { $rec.LatestStable } else { $rec.LatestAny }
                    if ($null -eq $art) { continue }
                    $artUrl = [string](Get-ObjectProperty -Object $art -Name 'downloadUrl' -Default '')
                    if ([string]::IsNullOrWhiteSpace($artUrl)) { continue }
                    $cat = [string](Get-ObjectProperty -Object $art -Name 'category' -Default 'release')
                    $ext = Get-ObjectProperty -Object $art -Name 'extends'
                    $extId = if ($null -ne $ext) { [string](Get-ObjectProperty -Object $ext -Name 'id' -Default '') } else { '' }
                    $deps = @(Get-ObjectProperty -Object $art -Name 'dependencies' -Default @() | Where-Object { $_ } | ForEach-Object { [string](Get-ObjectProperty -Object $_ -Name 'id' -Default '') } | Where-Object { $_ })
                    $incomp = @(Get-ObjectProperty -Object $art -Name 'incompatibilities' -Default @() | Where-Object { $_ } | ForEach-Object { if ($_ -is [string]) { $_ } else { [string](Get-ObjectProperty -Object $_ -Name 'id' -Default '') } } | Where-Object { $_ })
                    $isInst = $installedMap.ContainsKey($rec.Id.ToLowerInvariant()) -or ($rec.RepoKey -and $installedMap.ContainsKey('repo:' + $rec.RepoKey))
                    $instInfo = if ($installedMap.ContainsKey($rec.Id.ToLowerInvariant())) { $installedMap[$rec.Id.ToLowerInvariant()] } elseif ($rec.RepoKey -and $installedMap.ContainsKey('repo:' + $rec.RepoKey)) { $installedMap['repo:' + $rec.RepoKey] } else { $null }
                    $isAddon = ($rec.Type -eq 'addon') -or ($extId -ieq $script:BlueprinterId)
                    $catalogList.Add([ordered]@{
                        id                = [string]$rec.Id
                        displayName       = [string]$rec.DisplayName
                        description       = [string]$rec.Description
                        authors           = (@($rec.Authors) -join ', ')
                        contributors      = (@($rec.Contributors) -join ', ')
                        tags              = [object[]]@($rec.Tags | Where-Object { $_ })
                        urls              = [object[]]@($rec.Urls | Where-Object { $_ })
                        imageUrl          = [string]$rec.ImageUrl
                        isClientOrServer  = [string]$rec.IsClientOrServer
                        isAiAssisted      = [string]$rec.IsAiAssisted
                        downloadCount     = [int]$rec.DownloadCount
                        type              = if ($isAddon) { 'addon' } else { 'plugin' }
                        version           = [string](Get-ObjectProperty -Object $art -Name 'version' -Default '')
                        gameVersion       = [string](Get-ObjectProperty -Object $art -Name 'gameVersion' -Default '')
                        downloadUrl       = $artUrl
                        isPre             = [bool](Test-IsPreReleaseCategory -Category $cat)
                        repo              = if ($rec.RepoKey) { "$($rec.GitHubOwner)/$($rec.GitHubRepoName)" } else { '' }
                        extendsId         = $extId
                        extends           = [object[]]@(if (-not [string]::IsNullOrWhiteSpace($extId)) { $extId })
                        dependencies      = [object[]]@($deps)
                        incompatibilities = [object[]]@($incomp)
                        installed         = [bool]$isInst
                        enabled           = if ($null -ne $instInfo) { [bool]$instInfo.Enabled } else { $false }
                    })
                }
                $sorted = @($catalogList | Sort-Object -Property @{ Expression = { $_['downloadCount'] }; Descending = $true }, @{ Expression = { $_['displayName'] }; Descending = $false })
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok    = $true
                    count = $sorted.Count
                    items = [object[]]$sorted
                })
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/readme') {
                $repoQ = if ($req.QueryString.ContainsKey('repo')) { [string]$req.QueryString['repo'] } else { '' }
                $urlQ = if ($req.QueryString.ContainsKey('url')) { [string]$req.QueryString['url'] } else { '' }
                if ([string]::IsNullOrWhiteSpace($repoQ) -and [string]::IsNullOrWhiteSpace($urlQ)) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Missing repo or url parameter.' })
                    continue
                }
                $cacheKey = "$($repoQ.ToLowerInvariant())|$urlQ"
                if ($script:ReadmeCache.ContainsKey($cacheKey)) {
                    Write-JsonResponse -Response $res -Data $script:ReadmeCache[$cacheKey]
                    continue
                }
                $candidates = @(Get-GitHubRawReadmeCandidates -Repo $repoQ -InfoUrl $urlQ)
                $foundText = $null
                $hitUrl = ''
                foreach ($cand in $candidates) {
                    try {
                        $txt = Get-RawTextFromUrl -Url $cand -TimeoutSeconds 8
                        if (-not [string]::IsNullOrWhiteSpace($txt)) {
                            $foundText = $txt
                            $hitUrl = $cand
                            break
                        }
                    } catch { }
                }
                if ($null -eq $foundText) {
                    $notFound = [ordered]@{ ok = $false; error = 'No README found on GitHub.' }
                    $script:ReadmeCache[$cacheKey] = $notFound
                    Write-JsonResponse -Response $res -Data $notFound
                    continue
                }
                $lastSlash = $hitUrl.LastIndexOf('/')
                $rawBase = if ($lastSlash -gt 0) { $hitUrl.Substring(0, $lastSlash + 1) } else { '' }
                $payload = [ordered]@{
                    ok         = $true
                    markdown   = $foundText
                    sourceUrl  = $hitUrl
                    rawBaseUrl = $rawBase
                }
                $script:ReadmeCache[$cacheKey] = $payload
                Write-JsonResponse -Response $res -Data $payload
                continue
            }

            if ($method -eq 'POST' -and ($path -eq '/api/catalog/install' -or $path -eq '/api/catalog/install/stream')) {
                $isStream = ($path -eq '/api/catalog/install/stream')
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $usePre = [bool](Get-ObjectProperty -Object $body -Name 'includePrereleases' -Default $false)
                if ($isStream) { Write-NdjsonStreamStart -Stream $res }
                $emit = {
                    param($msg, $cur, $tot, $modId)
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                            type    = 'progress'
                            message = [string]$msg
                            current = [int]$cur
                            total   = [int]$tot
                            modId   = [string]$modId
                        })
                    }
                }
                $replyDone = {
                    param($data, $statusCode = 200)
                    if ($isStream) {
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{ type = 'done'; data = $data })
                    } else {
                        Write-JsonResponse -Response $res -StatusCode $statusCode -Data $data
                    }
                }

                if ([string]::IsNullOrWhiteSpace($id)) {
                    & $replyDone ([ordered]@{ ok = $false; error = 'Missing mod id.' }) 400
                    continue
                }
                try {
                    & $emit 'Looking up mod in NOMNOM catalog...' 0 3 $id
                    $nomnom = Get-NomnomIndex -Config $script:GuiConfig -State $script:GuiState -Quiet
                    if (-not $nomnom.ById.ContainsKey($id.ToLowerInvariant())) {
                        & $replyDone ([ordered]@{ ok = $false; error = "Mod '$id' not found in NOMNOM catalog." }) 404
                        continue
                    }
                    $rec = $nomnom.ById[$id.ToLowerInvariant()]
                    $iRes = Install-NomnomMod -NomnomRecord $rec -GameDir $script:ResolvedGameDir -IncludePrereleases $usePre -ProgressCallback $emit -MaxBackups $script:GuiConfig.maxBackupsPerMod -Config $script:GuiConfig -NomnomIndex $nomnom
                    $bakNote = if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectProperty -Object $iRes -Name 'BackupPath' -Default ''))) { ' (backup saved)' } else { '' }
                    $msg = "Installed '$($iRes.DisplayName)' ($($iRes.Version))$bakNote."
                    $kmWarn = ''
                    if ($null -ne $iRes.KeptMaps) {
                        if (-not [string]::IsNullOrWhiteSpace($iRes.KeptMaps.Message)) { $msg = "$msg $($iRes.KeptMaps.Message)" }
                        if (-not [string]::IsNullOrWhiteSpace($iRes.KeptMaps.Warning)) {
                            $kmWarn = [string]$iRes.KeptMaps.Warning
                            $msg = "$msg Warning: $kmWarn"
                        }
                    }
                    Write-AppLog -Message $msg
                    & $replyDone ([ordered]@{
                        ok          = $true
                        id          = $iRes.Id
                        displayName = $iRes.DisplayName
                        version     = $iRes.Version
                        location    = $iRes.Location
                        message     = $msg
                        warning     = $kmWarn
                    }) 200
                } catch {
                    Write-AppLog -Level 'ERROR' -Message "Catalog install failed for '$id': $($_.Exception.Message)"
                    & $replyDone ([ordered]@{ ok = $false; error = $_.Exception.Message }) 500
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/mod/pin') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $pinned = [bool](Get-ObjectProperty -Object $body -Name 'pinned' -Default $false)
                if ([string]::IsNullOrWhiteSpace($id)) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Missing mod id.' })
                    continue
                }
                $script:GuiConfig.pinnedMods = @($script:GuiConfig.pinnedMods | Where-Object { $_ -and $_ -ine $id })
                if ($pinned) {
                    $script:GuiConfig.pinnedMods = @($script:GuiConfig.pinnedMods) + $id
                }
                Save-Config -Config $script:GuiConfig
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; id = $id; pinned = $pinned })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/mod/prerelease') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $source = [string](Get-ObjectProperty -Object $body -Name 'source' -Default 'NOMM')
                $includePre = [bool](Get-ObjectProperty -Object $body -Name 'includePrereleases' -Default $false)
                if ($source -eq 'NOMM') {
                    Set-ModOverride -Config $script:GuiConfig -ModId $id -Updates @{ includePrereleases = $includePre }
                } else {
                    $entry = @($script:GuiConfig.githubMods | Where-Object { $_.name -ieq $id }) | Select-Object -First 1
                    if ($null -eq $entry) {
                        Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = 'GitHub mod not found.' })
                        continue
                    }
                    $entry | Add-Member -MemberType NoteProperty -Name 'includePrereleases' -Value $includePre -Force
                    Save-Config -Config $script:GuiConfig
                }
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; id = $id; includePrereleases = $includePre })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/mod/remove') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $delFiles = [bool](Get-ObjectProperty -Object $body -Name 'deleteFiles' -Default $false)
                $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                $target = @($installed.GitHubMods | Where-Object { $_.Id -ieq $id }) | Select-Object -First 1
                $script:GuiConfig.githubMods = @($script:GuiConfig.githubMods | Where-Object { $_.name -ine $id -and $_.repo -ine $id })
                Save-Config -Config $script:GuiConfig
                if ($delFiles -and $null -ne $target -and (Test-Path -LiteralPath $target.FolderPath)) {
                    Remove-Item -LiteralPath $target.FolderPath -Recurse -Force
                }
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; id = $id })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/mod/uninstall') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                if ([string]::IsNullOrWhiteSpace($id)) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Missing mod id.' })
                    continue
                }
                $scanCfg = [pscustomobject]@{
                    includeDisabledPlugins = $true
                    pinnedMods             = $script:GuiConfig.pinnedMods
                    modOverrides           = $script:GuiConfig.modOverrides
                    githubMods             = $script:GuiConfig.githubMods
                    maxBackupsPerMod       = $script:GuiConfig.maxBackupsPerMod
                    nomnomManifestUrl      = $script:GuiConfig.nomnomManifestUrl
                    autoHandoffToNomm      = $script:GuiConfig.autoHandoffToNomm
                }
                $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $scanCfg
                $target = (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods)) | Where-Object { $_.Id -ieq $id } | Select-Object -First 1
                if ($null -eq $target) {
                    Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "Mod '$id' is not installed." })
                    continue
                }
                try {
                    $uRes = Remove-InstalledMod -Mod $target -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                    $keptMaps = [string](Get-ObjectProperty -Object $uRes -Name 'KeptMapsPath' -Default '')
                    $msg = if (-not [string]::IsNullOrWhiteSpace($keptMaps)) {
                        "Uninstalled '$($target.Id)' (maps kept in $keptMaps)."
                    } else {
                        "Uninstalled '$($target.Id)'."
                    }
                    Write-AppLog -Message $msg
                    Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; id = $target.Id; message = $msg; backupPath = $uRes.BackupPath; keptMapsPath = $keptMaps })
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 409 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                }
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/backups') {
                $id = [string]$req.QueryString['id']
                $safeId = Get-SafeFileName -Name $id
                $dir = Join-Path $script:BackupsDir $safeId
                $list = New-Object System.Collections.Generic.List[object]
                if (Test-Path -LiteralPath $dir -PathType Container) {
                    $snaps = @(Get-ChildItem -LiteralPath $dir -Directory | Sort-Object Name -Descending)
                    foreach ($s in $snaps) {
                        $parsedDt = [datetime]::MinValue
                        $createdAt = if ([datetime]::TryParseExact($s.Name, 'yyyyMMdd-HHmmss-fff', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsedDt)) {
                            $parsedDt.ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                        } else {
                            $s.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                        }
                        $list.Add([ordered]@{
                            name      = [string]$s.Name
                            createdAt = $createdAt
                        })
                    }
                }
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; id = $id; backups = @($list.ToArray()) })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/rollback') {
                $body = Read-RequestJson -Request $req
                $id = [string](Get-ObjectProperty -Object $body -Name 'id' -Default '')
                $backupName = [string](Get-ObjectProperty -Object $body -Name 'backupName' -Default '')
                if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($backupName) -or $backupName -match '[\\/]') {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Invalid mod id or backup name.' })
                    continue
                }
                $safeId = Get-SafeFileName -Name $id
                $backupPath = Join-Path (Join-Path $script:BackupsDir $safeId) $backupName
                $installed = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                $match = (@($installed.NommMods) + @($installed.GitHubMods) + @($installed.LocalMods)) | Where-Object { $_.Id -ieq $id } | Select-Object -First 1
                if ($null -eq $match) {
                    Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "Installed mod '$id' not found." })
                    continue
                }
                try {
                    $rbRes = Invoke-ModRollback -Mod $match -BackupPath $backupPath -Config $script:GuiConfig -GameDir $script:ResolvedGameDir
                    $savedName = [string](Get-ObjectProperty -Object $rbRes -Name 'SavedBackupName' -Default '')
                    $msg = "Restored '$($match.Id)' from $backupName."
                    if (-not [string]::IsNullOrWhiteSpace($savedName)) {
                        $msg = "$msg Your previous version was saved as $savedName."
                    }
                    if ($null -ne $rbRes.KeptMaps -and -not [string]::IsNullOrWhiteSpace($rbRes.KeptMaps.Message)) {
                        $msg = "$msg $($rbRes.KeptMaps.Message)"
                    }
                    if (-not [string]::IsNullOrWhiteSpace($rbRes.Warning)) {
                        $msg = "$msg Warning: $($rbRes.Warning)"
                    }
                    Write-AppLog -Message "Rolled back '$($match.Id)' to backup $backupName (saved previous version as $savedName)"
                    Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true; message = $msg; warning = $rbRes.Warning; savedBackupName = $savedName })
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 409 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/settings') {
                $body = Read-RequestJson -Request $req
                $pInc = $body.PSObject.Properties['includeDisabledPlugins']
                if ($null -ne $pInc) { $script:GuiConfig.includeDisabledPlugins = [bool]$pInc.Value }
                $pHand = $body.PSObject.Properties['autoHandoffToNomm']
                if ($null -ne $pHand) { $script:GuiConfig.autoHandoffToNomm = [bool]$pHand.Value }
                $pMax = $body.PSObject.Properties['maxBackupsPerMod']
                if ($null -ne $pMax) {
                    $mv = [int]$pMax.Value
                    if ($mv -ge 1 -and $mv -le 10) { $script:GuiConfig.maxBackupsPerMod = $mv }
                }
                $pAiProv = $body.PSObject.Properties['aiProvider']
                if ($null -ne $pAiProv) {
                    $pv = [string]$pAiProv.Value
                    if ($pv -in @('commandcode', 'google_ai_studio', 'custom', 'disabled')) {
                        $script:GuiConfig | Add-Member -MemberType NoteProperty -Name 'aiProvider' -Value $pv -Force
                    }
                }
                $pAiUrl = $body.PSObject.Properties['aiBaseUrl']
                if ($null -ne $pAiUrl) {
                    $script:GuiConfig | Add-Member -MemberType NoteProperty -Name 'aiBaseUrl' -Value ([string]$pAiUrl.Value).Trim() -Force
                }
                $pAiModel = $body.PSObject.Properties['aiModel']
                if ($null -ne $pAiModel) {
                    $script:GuiConfig | Add-Member -MemberType NoteProperty -Name 'aiModel' -Value ([string]$pAiModel.Value).Trim() -Force
                }
                Save-Config -Config $script:GuiConfig

                $pClearTok = $body.PSObject.Properties['clearToken']
                if ($null -ne $pClearTok -and [bool]$pClearTok.Value) {
                    Save-GitHubToken -Token ''
                } else {
                    $pTok = $body.PSObject.Properties['githubToken']
                    if ($null -ne $pTok -and -not [string]::IsNullOrWhiteSpace([string]$pTok.Value)) {
                        Save-GitHubToken -Token ([string]$pTok.Value)
                    }
                }
                $pClearAi = $body.PSObject.Properties['clearAiKey']
                if ($null -ne $pClearAi -and [bool]$pClearAi.Value) {
                    Save-AiApiKey -ApiKey ''
                } else {
                    $pAiKey = $body.PSObject.Properties['aiApiKey']
                    if ($null -ne $pAiKey -and -not [string]::IsNullOrWhiteSpace([string]$pAiKey.Value)) {
                        Save-AiApiKey -ApiKey ([string]$pAiKey.Value)
                    }
                }
                $pClearCache = $body.PSObject.Properties['clearCache']
                if ($null -ne $pClearCache -and [bool]$pClearCache.Value) {
                    if (Test-Path -LiteralPath $script:StatePath) {
                        Remove-Item -LiteralPath $script:StatePath -Force
                    }
                    $script:GuiState = Load-State
                }
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok     = $true
                    config = (Build-SafeConfigPayload)
                })
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/compat/cache') {
                $dataRoot = if ($savedToolDataDir) { $savedToolDataDir } else { $script:GuiToolDir }
                $inst = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                $allInst = @($inst.NommMods) + @($inst.GithubMods) + @($inst.LocalMods)
                $cacheRes = Get-ValidCompatCache -ToolDataDir $dataRoot -GameDir $script:ResolvedGameDir -InstalledMods $allInst
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok               = $true
                    gameFingerprint  = $cacheRes.gameFingerprint
                    playerLogChecked = [bool](Get-ObjectProperty -Object $cacheRes -Name 'playerLogChecked' -Default $false)
                    playerLogNote    = [string](Get-ObjectProperty -Object $cacheRes -Name 'playerLogNote' -Default '')
                    entries          = $cacheRes.entries
                })
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/compat/log-health') {
                $dataRoot = if ($savedToolDataDir) { $savedToolDataDir } else { $script:GuiToolDir }
                $inst = Get-InstalledMods -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                $allInst = @($inst.NommMods) + @($inst.GithubMods) + @($inst.LocalMods)
                $rtRep = Get-RuntimeHealthReport -GameDir $script:ResolvedGameDir -InstalledMods $allInst -ToolDataDir $dataRoot
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok               = $true
                    logPresent       = [bool]$rtRep.logOutputPresent
                    playerLogChecked = [bool]$rtRep.playerLogChecked
                    playerLogNote    = [string]$rtRep.playerLogNote
                    sessionTimeUtc   = [string]$rtRep.sessionTimeUtc
                    byModId          = $rtRep.byModId
                })
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/ai/models') {
                $aiKey = Get-AiApiKey
                $aiBase = [string](Get-ObjectProperty -Object $script:GuiConfig -Name 'aiBaseUrl' -Default '')
                if ([string]::IsNullOrWhiteSpace($aiKey) -or [string]::IsNullOrWhiteSpace($aiBase)) {
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok     = $false
                        error  = 'Configure an AI Base URL and API Key first.'
                        models = [object[]]@()
                    })
                    continue
                }
                try {
                    $models = [object[]]@(Get-AiProviderModels -BaseUrl $aiBase -ApiKey $aiKey | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok     = $true
                        models = $models
                    })
                } catch {
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok     = $false
                        error  = $_.Exception.Message
                        models = [object[]]@()
                    })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/compat/scan/stream') {
                $body = Read-RequestJson -Request $req
                $scanReq = @{
                    modId             = [string](Get-ObjectProperty -Object $body -Name 'modId' -Default '')
                    targetMode        = [string](Get-ObjectProperty -Object $body -Name 'targetMode' -Default 'catalog')
                    displayName       = [string](Get-ObjectProperty -Object $body -Name 'displayName' -Default '')
                    repo              = [string](Get-ObjectProperty -Object $body -Name 'repo' -Default '')
                    downloadUrl       = [string](Get-ObjectProperty -Object $body -Name 'downloadUrl' -Default '')
                    targetVersion     = [string](Get-ObjectProperty -Object $body -Name 'targetVersion' -Default '')
                    gameVersion       = [string](Get-ObjectProperty -Object $body -Name 'gameVersion' -Default '')
                    dependencies      = @(Get-ObjectProperty -Object $body -Name 'dependencies' -Default @())
                    extends           = @(Get-ObjectProperty -Object $body -Name 'extends' -Default @())
                    incompatibilities = @(Get-ObjectProperty -Object $body -Name 'incompatibilities' -Default @())
                }
                # Resolve download URL automatically if omitted for pending updates or catalog items
                if ($scanReq.targetMode -eq 'update' -and [string]::IsNullOrWhiteSpace($scanReq.downloadUrl) -and $null -ne $script:LastScan) {
                    $matchedItem = $script:LastScan.Items | Where-Object { $_.Mod.Id -eq $scanReq.modId } | Select-Object -First 1
                    if ($null -ne $matchedItem -and $null -ne $matchedItem.SelectedAsset) {
                        $scanReq.downloadUrl = [string]$matchedItem.SelectedAsset.Url
                    } elseif ($null -ne $matchedItem -and $null -ne $matchedItem.NomnomRecord -and $null -ne $matchedItem.NomnomRecord.LatestAny) {
                        $scanReq.downloadUrl = [string](Get-ObjectProperty -Object $matchedItem.NomnomRecord.LatestAny -Name 'downloadUrl' -Default '')
                    }
                } elseif ($scanReq.targetMode -eq 'catalog' -and [string]::IsNullOrWhiteSpace($scanReq.downloadUrl) -and -not [string]::IsNullOrWhiteSpace($scanReq.modId)) {
                    try {
                        $nomnomForScan = Get-NomnomIndex -Config $script:GuiConfig -State $script:GuiState -Quiet
                        $modKey = $scanReq.modId.ToLowerInvariant()
                        if ($null -ne $nomnomForScan -and $nomnomForScan.ById.ContainsKey($modKey)) {
                            $catRec = $nomnomForScan.ById[$modKey]
                            $catArt = if ($null -ne $catRec.LatestStable) { $catRec.LatestStable } else { $catRec.LatestAny }
                            if ($null -ne $catArt) {
                                $scanReq.downloadUrl = [string](Get-ObjectProperty -Object $catArt -Name 'downloadUrl' -Default '')
                                if ([string]::IsNullOrWhiteSpace($scanReq.targetVersion)) {
                                    $scanReq.targetVersion = [string](Get-ObjectProperty -Object $catArt -Name 'version' -Default '')
                                }
                                if ([string]::IsNullOrWhiteSpace($scanReq.gameVersion)) {
                                    $scanReq.gameVersion = [string](Get-ObjectProperty -Object $catArt -Name 'gameVersion' -Default '')
                                }
                            }
                        }
                    } catch { }
                }
                $dataRoot = if ($savedToolDataDir) { $savedToolDataDir } else { $script:GuiToolDir }
                Write-NdjsonStreamStart -Stream $res
                try {
                    $report = Invoke-ModCompatibilityScan -GameDir $script:ResolvedGameDir -ToolDataDir $dataRoot -Request $scanReq -OnProgress {
                        param($stage, $msg, $pct)
                        Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                            type    = 'progress'
                            stage   = $stage
                            message = $msg
                            percent = $pct
                        })
                    }
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type   = 'result'
                        ok     = $true
                        report = $report
                    })
                } catch {
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type  = 'error'
                        ok    = $false
                        error = $_.Exception.Message
                    })
                }
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/modpack/export') {
                $nomnomIdx = $null
                if ($null -ne $script:LastScan -and $null -ne $script:LastScan.PSObject.Properties['NomnomIndex']) {
                    $nomnomIdx = $script:LastScan.NomnomIndex
                }
                $pack = Export-ModPack -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -NomnomIndex $nomnomIdx
                $bundleable = Get-BundleableModOptions -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -NomnomIndex $nomnomIdx
                $fname = "nuclear-option-modpack-$(Get-Date -Format 'yyyy-MM-dd').json"
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok             = $true
                    pack           = $pack
                    bundleableMods = [object[]]$bundleable
                    fileName       = $fname
                })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/log-export') {
                $body = Read-RequestJson -Request $req
                $packName = [string](Get-ObjectProperty -Object $body -Name 'fileName' -Default 'nuclear-option-modpack.json')
                $packObj = Get-ObjectProperty -Object $body -Name 'pack'
                $entries = @()
                if ($null -ne $packObj) {
                    $entries = @(Get-ObjectProperty -Object $packObj -Name 'mods' -Default @() | ForEach-Object {
                        [ordered]@{
                            id         = [string](Get-ObjectProperty -Object $_ -Name 'id' -Default '')
                            oldVersion = [string](Get-ObjectProperty -Object $_ -Name 'version' -Default '-')
                            newVersion = [string](Get-ObjectProperty -Object $_ -Name 'version' -Default '-')
                            result     = if ([string](Get-ObjectProperty -Object $_ -Name 'sourceStatus' -Default '') -eq 'unverified') { 'exported-unverified' } else { 'exported' }
                        }
                    })
                }
                Write-ModPackLog -Action 'export' -PackName $packName -Entries $entries
                Write-JsonResponse -Response $res -Data ([ordered]@{ ok = $true })
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/verify-source') {
                $body = Read-RequestJson -Request $req
                $modId = [string](Get-ObjectProperty -Object $body -Name 'modId' -Default '')
                $url = [string](Get-ObjectProperty -Object $body -Name 'url' -Default '')
                if ([string]::IsNullOrWhiteSpace($modId) -or [string]::IsNullOrWhiteSpace($url)) {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = 'Both modId and url are required.' })
                    continue
                }
                $vRes = Set-VerifiedCustomModSource -ModId $modId -Url $url -GameDir $script:ResolvedGameDir -Config $script:GuiConfig
                if ($vRes.Ok) {
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok       = $true
                        modId    = $vRes.ModId
                        url      = $vRes.Url
                        fileName = $vRes.FileName
                        repo     = $vRes.Repo
                        version  = $vRes.Version
                    })
                } else {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{
                        ok              = $false
                        error           = [string]$vRes.Error
                        expectedVersion = [string](Get-ObjectProperty -Object $vRes -Name 'ExpectedVersion' -Default '')
                        actualVersion   = [string](Get-ObjectProperty -Object $vRes -Name 'ActualVersion' -Default '')
                    })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/export/zip') {
                $body = Read-RequestJson -Request $req
                $incIds = @(Get-ObjectProperty -Object $body -Name 'includeModIds' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [string]$_ })
                $nomnomIdx = $null
                if ($null -ne $script:LastScan -and $null -ne $script:LastScan.PSObject.Properties['NomnomIndex']) {
                    $nomnomIdx = $script:LastScan.NomnomIndex
                }
                $fname = "nuclear-option-modpack-$(Get-Date -Format 'yyyy-MM-dd').zip"
                $tmpZip = Join-Path ([System.IO.Path]::GetTempPath()) ("nomm-mp-exp-" + [guid]::NewGuid().ToString('N') + '.zip')
                try {
                    Export-ModPackZip -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -DestinationZip $tmpZip -IncludeModIds $incIds -NomnomIndex $nomnomIdx | Out-Null
                    Write-FileStreamResponse -Stream $res -FilePath $tmpZip -ContentType 'application/zip' -DownloadFileName $fname
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 500 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                } finally {
                    if (Test-Path -LiteralPath $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue }
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/upload') {
                $upFile = [string](Get-ObjectProperty -Object $req -Name 'BodyFilePath' -Default '')
                $qFileName = if ($req.QueryString.ContainsKey('fileName')) { [string]$req.QueryString['fileName'] } else { 'modpack.zip' }
                $disableOthers = if ($req.QueryString.ContainsKey('disableOthers')) { ($req.QueryString['disableOthers'] -ine 'false' -and $req.QueryString['disableOthers'] -ne '0') } else { $true }
                try {
                    Assert-SupportedModPackFileName -FileName $qFileName
                    if ([string]::IsNullOrWhiteSpace($upFile) -or -not (Test-Path -LiteralPath $upFile -PathType Leaf)) {
                        throw 'No mod pack zip file was uploaded.'
                    }
                    $readZip = Read-ModPackZip -ZipPath $upFile
                    $plan = Get-ModPackPlan -Pack $readZip.Pack -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -DisableOthers $disableOthers
                    if ($null -eq $script:UploadedModPacks) { $script:UploadedModPacks = @{} }
                    $packToken = [guid]::NewGuid().ToString('N')
                    $script:UploadedModPacks[$packToken] = [pscustomobject]@{
                        ZipPath  = $upFile
                        FileName = $qFileName
                        Pack     = $readZip.Pack
                    }
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok        = $true
                        packToken = $packToken
                        fileName  = $qFileName
                        pack      = $readZip.Pack
                        plan      = $plan
                    })
                } catch {
                    if (-not [string]::IsNullOrWhiteSpace($upFile) -and (Test-Path -LiteralPath $upFile)) {
                        Remove-Item -LiteralPath $upFile -Force -ErrorAction SilentlyContinue
                    }
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/preview') {
                $body = Read-RequestJson -Request $req
                $fileName = [string](Get-ObjectProperty -Object $body -Name 'fileName' -Default '')
                try {
                    Assert-SupportedModPackFileName -FileName $fileName
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                    continue
                }
                $packToken = [string](Get-ObjectProperty -Object $body -Name 'packToken' -Default '')
                $packObj = Get-ObjectProperty -Object $body -Name 'pack'
                $packText = [string](Get-ObjectProperty -Object $body -Name 'packText' -Default '')
                if ($null -eq $packObj -and -not [string]::IsNullOrWhiteSpace($packToken) -and $null -ne $script:UploadedModPacks -and $script:UploadedModPacks.ContainsKey($packToken)) {
                    $packObj = $script:UploadedModPacks[$packToken].Pack
                }
                if ($null -eq $packObj -and -not [string]::IsNullOrWhiteSpace($packText)) {
                    try {
                        $packObj = $packText | ConvertFrom-Json
                    } catch {
                        Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = "Invalid JSON: $($_.Exception.Message)" })
                        continue
                    }
                }
                $disableOthers = [bool](Get-ObjectProperty -Object $body -Name 'disableOthers' -Default $true)
                try {
                    $plan = Get-ModPackPlan -Pack $packObj -GameDir $script:ResolvedGameDir -Config $script:GuiConfig -DisableOthers $disableOthers
                    Write-JsonResponse -Response $res -Data ([ordered]@{
                        ok   = $true
                        plan = $plan
                    })
                } catch {
                    Write-JsonResponse -Response $res -StatusCode 400 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/modpack/apply/stream') {
                $body = Read-RequestJson -Request $req
                $packToken = [string](Get-ObjectProperty -Object $body -Name 'packToken' -Default '')
                $packName = [string](Get-ObjectProperty -Object $body -Name 'packName' -Default '')
                $packObj = Get-ObjectProperty -Object $body -Name 'pack'
                $packText = [string](Get-ObjectProperty -Object $body -Name 'packText' -Default '')
                $packZipPath = ''
                if (-not [string]::IsNullOrWhiteSpace($packToken) -and $null -ne $script:UploadedModPacks -and $script:UploadedModPacks.ContainsKey($packToken)) {
                    $upEntry = $script:UploadedModPacks[$packToken]
                    $packObj = $upEntry.Pack
                    $packZipPath = [string]$upEntry.ZipPath
                    if ([string]::IsNullOrWhiteSpace($packName)) { $packName = [string]$upEntry.FileName }
                }
                if ($null -eq $packObj -and -not [string]::IsNullOrWhiteSpace($packText)) {
                    try { $packObj = $packText | ConvertFrom-Json } catch { $packObj = $null }
                }
                $disableOthers = [bool](Get-ObjectProperty -Object $body -Name 'disableOthers' -Default $true)
                $confirmCustomRaw = Get-ObjectProperty -Object $body -Name 'confirmCustomBuild' -Default @()
                $confirmCustomIds = New-Object System.Collections.Generic.List[string]
                if ($confirmCustomRaw -is [System.Collections.IEnumerable] -and -not ($confirmCustomRaw -is [string])) {
                    foreach ($c in $confirmCustomRaw) {
                        if (-not [string]::IsNullOrWhiteSpace([string]$c)) { $confirmCustomIds.Add([string]$c) }
                    }
                } elseif ($null -ne $confirmCustomRaw -and -not ($confirmCustomRaw -is [string])) {
                    foreach ($p in $confirmCustomRaw.PSObject.Properties) {
                        if ([bool]$p.Value) { $confirmCustomIds.Add([string]$p.Name) }
                    }
                }
                $approvedBundledIds = @(Get-ObjectProperty -Object $body -Name 'approvedBundledIds' -Default @() | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [string]$_ })

                Write-NdjsonStreamStart -Stream $res
                try {
                    $summary = Invoke-ModPackApply `
                        -Pack $packObj `
                        -GameDir $script:ResolvedGameDir `
                        -Config $script:GuiConfig `
                        -State $script:GuiState `
                        -DisableOthers $disableOthers `
                        -ConfirmCustomBuildIds @($confirmCustomIds.ToArray()) `
                        -PackZipPath $packZipPath `
                        -ApprovedBundledIds $approvedBundledIds `
                        -PackName $packName `
                        -ProgressCallback {
                            param($msg, $cur, $tot, $mId)
                            Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                                type    = 'progress'
                                message = $msg
                                current = $cur
                                total   = $tot
                                modId   = $mId
                            })
                        }
                    $script:LastScan = $null
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type    = 'result'
                        ok      = $true
                        summary = $summary
                    })
                } catch {
                    Write-NdjsonEvent -Stream $res -Object ([ordered]@{
                        type  = 'error'
                        ok    = $false
                        error = $_.Exception.Message
                    })
                }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/export') {
                $body = Read-RequestJson -Request $req
                $incGh = [bool](Get-ObjectProperty -Object $body -Name 'includeGithubMods' -Default $false)
                $incTok = [bool](Get-ObjectProperty -Object $body -Name 'includeToken' -Default $false)
                $exportDir = if ($savedToolDataDir) { $savedToolDataDir } else { $script:GuiToolDir }
                $zipPath = Join-Path $exportDir 'Erans-Nuclear-Manager-Portable.zip'
                Export-PortableZip -Config $script:GuiConfig -DestinationZip $zipPath -IncludeGitHubModList $incGh -IncludeGitHubToken $incTok | Out-Null
                Write-JsonResponse -Response $res -Data ([ordered]@{
                    ok       = $true
                    path     = $zipPath
                    fileName = [System.IO.Path]::GetFileName($zipPath)
                })
                continue
            }

            Write-JsonResponse -Response $res -StatusCode 404 -Data ([ordered]@{ ok = $false; error = "Unknown endpoint: $method $path" })
        } catch {
            Write-AppLog -Level 'ERROR' -Message "HTTP $method $path failed: $($_.Exception.Message)"
            try {
                Write-JsonResponse -Response $res -StatusCode 500 -Data ([ordered]@{ ok = $false; error = $_.Exception.Message })
            } catch { }
        } finally {
            if ($null -ne $stream) { try { $stream.Dispose() } catch { } }
            if ($null -ne $client) { try { $client.Close() } catch { } }
        }
    }
} finally {
    if ($null -ne $listener) {
        try { $listener.Stop() } catch { }
    }
    Write-AppLog -Message 'GUI server stopped.'
}
