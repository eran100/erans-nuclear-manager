#Requires -Version 5.1
Set-StrictMode -Version Latest

# ============================================================================
# Eran's Nuclear Manager — Dynamic Compatibility Scanner (PowerShell 5.1 Library)
# Dot-sourced by nomm_gh_gui.ps1 and tests\test_compat.ps1
# ============================================================================

$script:CompatMonoCecilLoaded = $false
$script:CompatAssemblyIndexCache = @{
    Key   = ''
    Value = $null
}
$script:CompatDllIdentityCache = @{}
$script:CompatLogHealthCache = @{
    Key   = ''
    Value = $null
}

function Read-TextFileShared {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxBytes = 2097152
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $fs = $null
    $sr = $null
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        if ($fs.Length -gt $MaxBytes) {
            # Read head (first 16KB for header/version) + tail (last MaxBytes - 16KB for recent errors)
            $headLen = [Math]::Min(16384, [int]$fs.Length)
            $headBuf = New-Object byte[] $headLen
            $null = $fs.Read($headBuf, 0, $headLen)
            $tailLen = [Math]::Min(($MaxBytes - $headLen), [int]($fs.Length - $headLen))
            $null = $fs.Seek(-$tailLen, [System.IO.SeekOrigin]::End)
            $tailBuf = New-Object byte[] $tailLen
            $null = $fs.Read($tailBuf, 0, $tailLen)
            return ([System.Text.Encoding]::UTF8.GetString($headBuf) + "`n" + [System.Text.Encoding]::UTF8.GetString($tailBuf))
        }
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        return $sr.ReadToEnd()
    } catch {
        return $null
    } finally {
        if ($null -ne $sr) { $sr.Dispose() }
        if ($null -ne $fs) { $fs.Dispose() }
    }
}

function Get-GameEnvironmentProfile {
    param([Parameter(Mandatory = $true)][string]$GameDir)

    $exePath = Join-Path $GameDir 'NuclearOption.exe'
    $buildHashPath = Join-Path $GameDir 'build-hash.txt'
    $logPath = Join-Path $GameDir 'BepInEx\LogOutput.log'
    $bepDllPath = Join-Path $GameDir 'BepInEx\core\BepInEx.dll'
    $cecilPath = Join-Path $GameDir 'BepInEx\core\Mono.Cecil.dll'
    $unityPlayerPath = Join-Path $GameDir 'UnityPlayer.dll'
    $ggmPath = Join-Path $GameDir 'NuclearOption_Data\globalgamemanagers'
    $managedDir = Join-Path $GameDir 'NuclearOption_Data\Managed'

    $gameExeLastWriteUtc = $null
    if (Test-Path -LiteralPath $exePath) {
        try { $gameExeLastWriteUtc = (Get-Item -LiteralPath $exePath).LastWriteTimeUtc } catch {}
    }

    $buildHash = ''
    if (Test-Path -LiteralPath $buildHashPath) {
        try { $buildHash = ([System.IO.File]::ReadAllText($buildHashPath)).Trim() } catch {}
    }

    $unityVersion = ''
    $bepInExVersion = ''
    $gameVersion = ''

    $logHead = Read-TextFileShared -Path $logPath -MaxBytes 16384
    if (-not [string]::IsNullOrWhiteSpace($logHead)) {
        $mUnity = [regex]::Match($logHead, 'Running under Unity v([0-9]+\.[0-9]+\.[0-9]+[^\s\r\n]*)')
        if ($mUnity.Success) { $unityVersion = $mUnity.Groups[1].Value.Trim() }
        $mBep = [regex]::Match($logHead, 'BepInEx\s+([0-9]+\.[0-9]+\.[0-9]+(?:\.[0-9]+)?)')
        if ($mBep.Success) { $bepInExVersion = $mBep.Groups[1].Value.Trim() }
    }

    if ([string]::IsNullOrWhiteSpace($bepInExVersion) -and (Test-Path -LiteralPath $bepDllPath)) {
        try {
            $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($bepDllPath)
            if (-not [string]::IsNullOrWhiteSpace($vi.FileVersion)) { $bepInExVersion = $vi.FileVersion.Trim() }
        } catch {}
    }

    if ([string]::IsNullOrWhiteSpace($unityVersion) -and (Test-Path -LiteralPath $unityPlayerPath)) {
        try {
            $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($unityPlayerPath)
            if (-not [string]::IsNullOrWhiteSpace($vi.ProductVersion)) { $unityVersion = $vi.ProductVersion.Trim() }
            elseif (-not [string]::IsNullOrWhiteSpace($vi.FileVersion)) { $unityVersion = $vi.FileVersion.Trim() }
        } catch {}
    }

    # Extract game version (and fallback Unity version) from NuclearOption_Data\globalgamemanagers
    if (Test-Path -LiteralPath $ggmPath) {
        $fs = $null
        try {
            $fs = [System.IO.FileStream]::new($ggmPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $readLen = [Math]::Min(65536, [int]$fs.Length)
            $buf = New-Object byte[] $readLen
            $null = $fs.Read($buf, 0, $readLen)
            $ascii = [System.Text.Encoding]::ASCII.GetString($buf)

            # Look for Nuclear Option product name followed closely by a 0.xx(.y) version string
            $mProd = [regex]::Match($ascii, 'Nuclear Option[^\x20-\x7E]{1,32}(0\.[0-9]{1,3}(?:\.[0-9]{1,3})?)')
            if ($mProd.Success) {
                $gameVersion = $mProd.Groups[1].Value
            } else {
                $mAny = [regex]::Match($ascii, '\x00(0\.[2-9][0-9](?:\.[0-9]{1,3})?)\x00')
                if ($mAny.Success) { $gameVersion = $mAny.Groups[1].Value }
            }

            if ([string]::IsNullOrWhiteSpace($unityVersion)) {
                $mU = [regex]::Match($ascii, '((?:20[12][0-9]|6000)\.[0-9]+\.[0-9]+[a-z][0-9]+)')
                if ($mU.Success) { $unityVersion = $mU.Groups[1].Value }
            }
        } catch {
        } finally {
            if ($null -ne $fs) { $fs.Dispose() }
        }
    }

    if ([string]::IsNullOrWhiteSpace($gameVersion) -and -not [string]::IsNullOrWhiteSpace($buildHash)) {
        $gameVersion = "build-$buildHash"
    }

    $unityMajor = 0
    $mMaj = [regex]::Match($unityVersion, '^([0-9]+)\.')
    if ($mMaj.Success) {
        $unityMajor = [int]$mMaj.Groups[1].Value
    }

    return [pscustomobject]@{
        gameVersion         = $gameVersion
        unityVersion        = $unityVersion
        unityMajor          = $unityMajor
        bepInExVersion      = $bepInExVersion
        buildHash           = $buildHash
        gameExeLastWriteUtc = if ($null -ne $gameExeLastWriteUtc) { $gameExeLastWriteUtc.ToString('o') } else { '' }
        hasMonoCecil        = (Test-Path -LiteralPath $cecilPath)
        managedDir          = $managedDir
        monoCecilPath       = $cecilPath
    }
}

function Get-DefaultPlayerLogPath {
    if ([string]::IsNullOrWhiteSpace($env:USERPROFILE)) { return '' }
    return (Join-Path $env:USERPROFILE 'AppData\LocalLow\Shockfront\NuclearOption\Player.log')
}

function Get-DllIdentityInfo {
    param(
        [Parameter(Mandatory = $true)][string]$DllPath,
        [string]$MonoCecilPath = ''
    )
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) { return $null }
    $fi = Get-Item -LiteralPath $DllPath -ErrorAction SilentlyContinue
    if ($null -eq $fi) { return $null }

    $cacheKey = "$($fi.FullName)|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)"
    if ($script:CompatDllIdentityCache.ContainsKey($cacheKey)) {
        return $script:CompatDllIdentityCache[$cacheKey]
    }

    $cecilOk = $script:CompatMonoCecilLoaded
    if (-not $cecilOk -and -not [string]::IsNullOrWhiteSpace($MonoCecilPath)) {
        $cecilOk = Ensure-MonoCecilLoaded -MonoCecilPath $MonoCecilPath
    }
    if (-not $cecilOk) {
        return [pscustomobject]@{
            loaded            = $false
            path              = $fi.FullName
            fileName          = $fi.Name
            size              = [long]$fi.Length
            lastWriteUtcTicks = [long]$fi.LastWriteTimeUtc.Ticks
            assemblyName      = ''
            mvid              = ''
            plugins           = [object[]]@()
            types             = [object[]]@()
        }
    }

    $holder = $null
    try {
        $holder = Read-CecilAssemblyFromFile -DllPath $fi.FullName
        $asm = $holder.Assembly
        $mainMod = $asm.MainModule
        $asmName = [string]$asm.Name.Name
        $mvid = $mainMod.Mvid.ToString('N').ToLowerInvariant()

        $plugins = New-Object 'System.Collections.Generic.List[object]'
        $types = New-Object 'System.Collections.Generic.List[string]'
        $typeSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

        $queue = New-Object 'System.Collections.Generic.Queue[object]'
        foreach ($t in $mainMod.Types) { $queue.Enqueue($t) }
        while ($queue.Count -gt 0) {
            $t = $queue.Dequeue()
            $fn = ([string]$t.FullName).Replace('/', '+')
            if (-not [string]::IsNullOrWhiteSpace($fn) -and
                -not $fn.StartsWith('<', [System.StringComparison]::Ordinal) -and
                -not $fn.StartsWith('System.', [System.StringComparison]::Ordinal) -and
                -not $fn.StartsWith('Microsoft.', [System.StringComparison]::Ordinal)) {
                if ($typeSeen.Add($fn)) {
                    $types.Add($fn)
                }
            }
            if ($t.HasCustomAttributes) {
                foreach ($attr in $t.CustomAttributes) {
                    if ($attr.AttributeType.Name -eq 'BepInPlugin' -and $attr.ConstructorArguments.Count -ge 3) {
                        $pGuid = [string]$attr.ConstructorArguments[0].Value
                        $pName = [string]$attr.ConstructorArguments[1].Value
                        $pVer  = [string]$attr.ConstructorArguments[2].Value
                        if (-not [string]::IsNullOrWhiteSpace($pName)) {
                            $plugins.Add([pscustomobject]@{
                                guid    = $pGuid
                                name    = $pName
                                version = $pVer
                            })
                        }
                    }
                }
            }
            if ($t.HasNestedTypes) {
                foreach ($nt in $t.NestedTypes) { $queue.Enqueue($nt) }
            }
        }

        $info = [pscustomobject]@{
            loaded            = $true
            path              = $fi.FullName
            fileName          = $fi.Name
            size              = [long]$fi.Length
            lastWriteUtcTicks = [long]$fi.LastWriteTimeUtc.Ticks
            assemblyName      = $asmName
            mvid              = $mvid
            plugins           = [object[]]@($plugins.ToArray())
            types             = [object[]]@($types.ToArray())
        }
        $script:CompatDllIdentityCache[$cacheKey] = $info
        return $info
    } catch {
        return [pscustomobject]@{
            loaded            = $false
            path              = $fi.FullName
            fileName          = $fi.Name
            size              = [long]$fi.Length
            lastWriteUtcTicks = [long]$fi.LastWriteTimeUtc.Ticks
            assemblyName      = ''
            mvid              = ''
            plugins           = [object[]]@()
            types             = [object[]]@()
        }
    } finally {
        if ($null -ne $holder) {
            if ($null -ne $holder.Assembly) { $holder.Assembly.Dispose() }
            if ($null -ne $holder.Stream) { $holder.Stream.Dispose() }
        }
    }
}

function Get-ModIdentitySnapshot {
    param(
        [Parameter(Mandatory = $true)]$Mod,
        [string]$MonoCecilPath = '',
        [string[]]$ExcludedSubdirs = @()
    )
    $id = [string](Get-ObjectProperty -Object $Mod -Name 'Id' -Default '')
    $folder = [string](Get-ObjectProperty -Object $Mod -Name 'FolderPath' -Default '')
    $ver = [string](Get-ObjectProperty -Object $Mod -Name 'Version' -Default '')
    if ([string]::IsNullOrWhiteSpace($ver)) {
        $ver = [string](Get-ObjectProperty -Object $Mod -Name 'InstalledVersion' -Default '')
    }
    $isEnabled = Test-ModIsEnabled $Mod
    $dllList = New-Object 'System.Collections.Generic.List[object]'
    $nobpList = New-Object 'System.Collections.Generic.List[object]'
    $mvidSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $isLeaf = $false

    if (-not [string]::IsNullOrWhiteSpace($folder) -and (Test-Path -LiteralPath $folder)) {
        $isLeaf = Test-Path -LiteralPath $folder -PathType Leaf
        $exclPrefixes = New-Object 'System.Collections.Generic.List[string]'
        foreach ($ex in @($ExcludedSubdirs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
            $exclPrefixes.Add(($ex.Replace('/', '\').TrimEnd('\') + '\'))
        }
        if (-not $isLeaf -and $id -ieq 'com.nikkorap.blueprinter') {
            $bpAddons = ($folder.Replace('/', '\').TrimEnd('\') + '\addons\')
            $exclPrefixes.Add($bpAddons)
        }
        $files = if ($isLeaf) {
            @(Get-Item -LiteralPath $folder -ErrorAction SilentlyContinue)
        } else {
            @(Get-ChildItem -LiteralPath $folder -Recurse -File -ErrorAction SilentlyContinue)
        }
        foreach ($f in @($files | Where-Object { $_ })) {
            if ($exclPrefixes.Count -gt 0) {
                $fNorm = $f.FullName.Replace('/', '\')
                $skipFile = $false
                foreach ($ep in $exclPrefixes) {
                    if ($fNorm.StartsWith($ep, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $skipFile = $true; break
                    }
                }
                if ($skipFile) { continue }
            }
            $ext = $f.Extension.ToLowerInvariant()
            if ($ext -eq '.dll') {
                $di = Get-DllIdentityInfo -DllPath $f.FullName -MonoCecilPath $MonoCecilPath
                if ($null -ne $di) {
                    $dllList.Add($di)
                    if (-not [string]::IsNullOrWhiteSpace($di.mvid)) {
                        $null = $mvidSet.Add($di.mvid)
                    }
                }
            } elseif ($ext -eq '.nobp') {
                $nobpList.Add([pscustomobject]@{
                    path              = $f.FullName
                    name              = $f.Name
                    size              = [long]$f.Length
                    version           = $ver
                    lastWriteUtcTicks = [long]$f.LastWriteTimeUtc.Ticks
                })
            }
        }
    }

    $sortedMvids = @($mvidSet | Sort-Object)
    $sortedNobps = @($nobpList.ToArray() | Sort-Object name, size | ForEach-Object {
        [pscustomobject]@{
            name    = $_.name
            size    = [long]$_.size
            version = $_.version
        }
    })

    return [pscustomobject]@{
        modId      = $id
        isEnabled  = [bool]$isEnabled
        folderPath = $folder
        isLeaf     = [bool]$isLeaf
        dlls       = [object[]]@($dllList.ToArray())
        nobpFiles  = [object[]]@($nobpList.ToArray())
        dllMvids   = [object[]]@($sortedMvids)
        nobpIdents = [object[]]@($sortedNobps)
    }
}

function Test-RuntimeIdentityMatch {
    param(
        $SavedEntry,
        $ModSnapshot
    )
    if ($null -eq $SavedEntry -or $null -eq $ModSnapshot) { return $false }
    $savedMvids = @(Get-ObjectProperty -Object $SavedEntry -Name 'dllMvids' -Default @() | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object)
    $curMvids   = @($ModSnapshot.dllMvids | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object)

    if ($curMvids.Count -gt 0 -or $savedMvids.Count -gt 0) {
        if ($curMvids.Count -ne $savedMvids.Count) { return $false }
        for ($i = 0; $i -lt $curMvids.Count; $i++) {
            if ($curMvids[$i] -ine $savedMvids[$i]) { return $false }
        }
        return $true
    }

    $savedNobps = @(Get-ObjectProperty -Object $SavedEntry -Name 'nobpIdents' -Default @() | Where-Object { $_ })
    $curNobps   = @($ModSnapshot.nobpIdents | Where-Object { $_ })
    if ($curNobps.Count -eq 0 -or $curNobps.Count -ne $savedNobps.Count) { return $false }
    for ($i = 0; $i -lt $curNobps.Count; $i++) {
        $sn = [string](Get-ObjectProperty -Object $savedNobps[$i] -Name 'name' -Default '')
        $ss = [long](Get-ObjectProperty -Object $savedNobps[$i] -Name 'size' -Default -1)
        $sv = [string](Get-ObjectProperty -Object $savedNobps[$i] -Name 'version' -Default '')
        if ($curNobps[$i].name -ine $sn -or [long]$curNobps[$i].size -ne $ss -or $curNobps[$i].version -ine $sv) {
            return $false
        }
    }
    return $true
}

function Get-RuntimeHealthStorePath {
    param([Parameter(Mandatory = $true)][string]$ToolDataDir)
    return (Join-Path $ToolDataDir 'local\runtime_health.json')
}

function Load-RuntimeHealthStore {
    param([Parameter(Mandatory = $true)][string]$ToolDataDir)
    $path = Get-RuntimeHealthStorePath -ToolDataDir $ToolDataDir
    $res = Read-JsonObjectSafe -Path $path
    $map = [ordered]@{}
    if ($res.Status -eq 'Damaged') {
        Move-DamagedFile -Path $path -DamagedDir (Join-Path $ToolDataDir 'local\damaged') | Out-Null
        return $map
    }
    $obj = $res.Value
    # Version 2 excludes nested mod folders (e.g. Blueprinter addons\) from parent snapshots; ignore older v1 entries
    if ($null -ne $obj -and [int](Get-ObjectProperty -Object $obj -Name 'version' -Default 0) -ge 2) {
        $entries = Get-ObjectProperty -Object $obj -Name 'entries'
        if ($null -ne $entries -and ($entries -is [System.Management.Automation.PSCustomObject] -or $entries -is [System.Collections.IDictionary])) {
            foreach ($p in $entries.PSObject.Properties) {
                $map[$p.Name] = $p.Value
            }
        }
    }
    return $map
}

function Save-RuntimeHealthStore {
    param(
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)]$EntriesMap
    )
    $localDir = Join-Path $ToolDataDir 'local'
    if (-not (Test-Path -LiteralPath $localDir)) {
        New-Item -ItemType Directory -Path $localDir -Force | Out-Null
    }
    $out = [ordered]@{
        version = 2
        entries = $EntriesMap
    }
    Save-JsonFile -Path (Get-RuntimeHealthStorePath -ToolDataDir $ToolDataDir) -Object $out -Depth 10
}

function Resolve-PlayerLogFrameModId {
    param(
        [Parameter(Mandatory = $true)][string]$FrameLine,
        [Parameter(Mandatory = $true)]$RanModByMvid,
        [Parameter(Mandatory = $true)]$RanModByType,
        [Parameter(Mandatory = $true)]$RxMvid
    )
    # 1. Check 32-hex MVID in angle brackets after "in"
    $mMvid = $RxMvid.Match($FrameLine)
    if ($mMvid.Success) {
        $mvidKey = $mMvid.Groups[1].Value.ToLowerInvariant()
        $found = ''
        if ($RanModByMvid.TryGetValue($mvidKey, [ref]$found)) {
            return $found
        }
    }

    # 2. Extract exact full type name before the method (for PDB/source-path frames)
    $atIdx = $FrameLine.IndexOf('at ', [System.StringComparison]::Ordinal)
    if ($atIdx -lt 0) { return '' }
    $rest = $FrameLine.Substring($atIdx + 3).TrimStart()
    if ($rest.Length -eq 0 -or $rest[0] -eq '(') { return '' }

    $parenIdx = $rest.IndexOf(' (', [System.StringComparison]::Ordinal)
    if ($parenIdx -lt 0) { $parenIdx = $rest.IndexOf('(', [System.StringComparison]::Ordinal) }
    $sig = if ($parenIdx -gt 0) { $rest.Substring(0, $parenIdx).Trim() } else { $rest.Trim() }
    if ([string]::IsNullOrWhiteSpace($sig)) { return '' }

    $typeName = ''
    $colonIdx = $sig.LastIndexOf(':')
    if ($colonIdx -gt 0) {
        $typeName = $sig.Substring(0, $colonIdx)
    } elseif ($sig.EndsWith('..ctor', [System.StringComparison]::Ordinal)) {
        $typeName = $sig.Substring(0, $sig.Length - 6)
    } elseif ($sig.EndsWith('..cctor', [System.StringComparison]::Ordinal)) {
        $typeName = $sig.Substring(0, $sig.Length - 7)
    } else {
        $dotIdx = $sig.LastIndexOf('.')
        if ($dotIdx -gt 0) {
            $typeName = $sig.Substring(0, $dotIdx)
        }
    }
    if ([string]::IsNullOrWhiteSpace($typeName)) { return '' }

    $foundByType = ''
    if ($RanModByType.TryGetValue($typeName, [ref]$foundByType)) {
        return $foundByType
    }
    # Handle generic type instantiation like MyMod.Foo`1[System.String] -> MyMod.Foo`1
    $brackIdx = $typeName.IndexOf('[')
    if ($brackIdx -gt 0) {
        $stripped = $typeName.Substring(0, $brackIdx)
        if ($RanModByType.TryGetValue($stripped, [ref]$foundByType)) {
            return $foundByType
        }
    }
    return ''
}

function Get-RuntimeHealthReport {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [object[]]$InstalledMods = @(),
        [string]$PlayerLogPath = '',
        [string]$ToolDataDir = '',
        [string]$MonoCecilPath = '',
        $GameProfile = $null,
        [nullable[bool]]$GameRunningOverride = $null,
        [switch]$NoCache
    )

    if ([string]::IsNullOrWhiteSpace($MonoCecilPath)) {
        $MonoCecilPath = Join-Path $GameDir 'BepInEx\core\Mono.Cecil.dll'
    }
    $null = Ensure-MonoCecilLoaded -MonoCecilPath $MonoCecilPath

    $logPath = Join-Path $GameDir 'BepInEx\LogOutput.log'
    $effectivePlayerLog = if ([string]::IsNullOrWhiteSpace($PlayerLogPath)) { Get-DefaultPlayerLogPath } else { $PlayerLogPath }

    $logExists = $false
    $logSize = [long]0
    $logTicks = [long]0
    $logLastWriteUtc = $null
    try {
        if (Test-Path -LiteralPath $logPath -PathType Leaf -ErrorAction Stop) {
            $lfi = Get-Item -LiteralPath $logPath -ErrorAction Stop
            if ($null -ne $lfi) {
                $logExists = $true
                $logSize = [long]$lfi.Length
                $logTicks = [long]$lfi.LastWriteTimeUtc.Ticks
                $logLastWriteUtc = $lfi.LastWriteTimeUtc
            }
        }
    } catch {
        $logExists = $false
    }

    $plExists = $false
    $plSize = [long]0
    $plTicks = [long]0
    $plLastWriteUtc = $null
    $plAccessDenied = $false
    if (-not [string]::IsNullOrWhiteSpace($effectivePlayerLog)) {
        try {
            if (Test-Path -LiteralPath $effectivePlayerLog -PathType Leaf -ErrorAction Stop) {
                $pfi = Get-Item -LiteralPath $effectivePlayerLog -ErrorAction Stop
                if ($null -ne $pfi) {
                    $plExists = $true
                    $plSize = [long]$pfi.Length
                    $plTicks = [long]$pfi.LastWriteTimeUtc.Ticks
                    $plLastWriteUtc = $pfi.LastWriteTimeUtc
                }
            }
        } catch {
            $plExists = $false
            $plAccessDenied = $true
        }
    }

    $gameRunning = if ($null -ne $GameRunningOverride) {
        [bool]$GameRunningOverride
    } else {
        @(Get-Process -Name 'NuclearOption' -ErrorAction SilentlyContinue).Count -gt 0
    }

    # Build identity snapshots for all installed mods (each file belongs only to the deepest matching mod folder)
    $allModDirPrefixes = New-Object 'System.Collections.Generic.List[string]'
    foreach ($m0 in @($InstalledMods | Where-Object { $_ })) {
        $f0 = [string](Get-ObjectProperty -Object $m0 -Name 'FolderPath' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($f0) -and (Test-Path -LiteralPath $f0 -PathType Container)) {
            $allModDirPrefixes.Add(($f0.Replace('/', '\').TrimEnd('\') + '\'))
        }
    }

    $snapshotsById = @{}
    $excludedByModId = @{}
    $modSigParts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($m in @($InstalledMods | Where-Object { $_ })) {
        $id = [string](Get-ObjectProperty -Object $m -Name 'Id' -Default '')
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        $mFolder = [string](Get-ObjectProperty -Object $m -Name 'FolderPath' -Default '')
        $exclList = New-Object 'System.Collections.Generic.List[string]'
        if (-not [string]::IsNullOrWhiteSpace($mFolder) -and (Test-Path -LiteralPath $mFolder -PathType Container)) {
            $myPref = $mFolder.Replace('/', '\').TrimEnd('\') + '\'
            foreach ($otherPref in $allModDirPrefixes) {
                if ($otherPref.Length -gt $myPref.Length -and $otherPref.StartsWith($myPref, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $exclList.Add($otherPref)
                }
            }
            if ($id -ieq 'com.nikkorap.blueprinter') {
                $exclList.Add(($myPref + 'addons\'))
            }
        }
        $exclArr = @($exclList.ToArray())
        $excludedByModId[$id] = $exclArr
        $snap = Get-ModIdentitySnapshot -Mod $m -MonoCecilPath $MonoCecilPath -ExcludedSubdirs $exclArr
        $snapshotsById[$id] = $snap
        $mvidStr = ($snap.dllMvids -join ',')
        $nobpStr = (@($snap.nobpFiles | ForEach-Object { "$($_.name):$($_.size):$($_.lastWriteUtcTicks)" }) -join ',')
        $modSigParts.Add("$id|$([int]$snap.isEnabled)|$mvidStr|$nobpStr")
    }

    $gameFp = ''
    if ($null -ne $GameProfile) {
        $gameFp = Get-CompatGameFingerprint -GameProfile $GameProfile
    } elseif (-not [string]::IsNullOrWhiteSpace($ToolDataDir)) {
        $gp = Get-GameEnvironmentProfile -GameDir $GameDir
        $gameFp = Get-CompatGameFingerprint -GameProfile $gp
    }

    $cacheKey = "$GameDir|$effectivePlayerLog|$ToolDataDir|$gameFp|$logExists|$logSize|$logTicks|$plExists|$plSize|$plTicks|$gameRunning|$($modSigParts -join ';')"
    if (-not $NoCache -and $script:CompatLogHealthCache.Key -eq $cacheKey -and $null -ne $script:CompatLogHealthCache.Value) {
        return $script:CompatLogHealthCache.Value
    }

    # Lookup structures for ENABLED mods only (disabled mods can never claim session evidence)
    $pluginKeyToInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)
    $resourceAsmToInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    $enabledFolderMatchers = New-Object 'System.Collections.Generic.List[object]'
    $enabledNobpPathToInfo = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($id in $snapshotsById.Keys) {
        $snap = $snapshotsById[$id]
        if (-not $snap.isEnabled) { continue }

        foreach ($dll in @($snap.dlls)) {
            if (-not $dll.loaded) { continue }
            if ($logTicks -gt 0 -and $dll.lastWriteUtcTicks -gt $logTicks) { continue }
            if (-not [string]::IsNullOrWhiteSpace($dll.assemblyName) -and -not $resourceAsmToInfo.ContainsKey($dll.assemblyName)) {
                $resourceAsmToInfo[$dll.assemblyName] = [pscustomobject]@{ modId = $id; dll = $dll }
            }
            foreach ($p in @($dll.plugins)) {
                $pKey = "$($p.name) $($p.version)"
                if (-not $pluginKeyToInfo.ContainsKey($pKey)) {
                    $pluginKeyToInfo[$pKey] = [pscustomobject]@{
                        modId      = $id
                        pluginName = $p.name
                        dll        = $dll
                    }
                }
            }
        }

        foreach ($nb in @($snap.nobpFiles)) {
            if ($logTicks -gt 0 -and $nb.lastWriteUtcTicks -gt $logTicks) { continue }
            $normNb = $nb.path.Replace('/', '\')
            if (-not $enabledNobpPathToInfo.ContainsKey($normNb)) {
                $enabledNobpPathToInfo[$normNb] = [pscustomobject]@{ modId = $id; snap = $snap }
            }
        }

        if (-not $snap.isLeaf -and -not [string]::IsNullOrWhiteSpace($snap.folderPath)) {
            $normDir = $snap.folderPath.Replace('/', '\').TrimEnd('\') + '\'
            $exclForFm = if ($excludedByModId.ContainsKey($id)) { @($excludedByModId[$id]) } else { @() }
            $enabledFolderMatchers.Add([pscustomobject]@{
                modId           = $id
                dirPrefix       = $normDir
                excludedSubdirs = $exclForFm
                snap            = $snap
            })
        }
    }
    # Sort folder matchers deepest-first so nested mods (e.g. Blueprinter addons\) always win regardless of mod list order
    $sortedFolderMatchers = @($enabledFolderMatchers | Sort-Object { $_.dirPrefix.Length } -Descending)

    # Active ran-mod tracking for this session
    $ranMods = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $ranPluginNameToModId = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    $ranModByMvid = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $ranModByType = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)

    $registerDllAsRan = {
        param([string]$mId, $dllObj)
        if ($null -eq $dllObj -or -not $dllObj.loaded) { return }
        if (-not [string]::IsNullOrWhiteSpace($dllObj.mvid) -and -not $ranModByMvid.ContainsKey($dllObj.mvid)) {
            $ranModByMvid[$dllObj.mvid] = $mId
        }
        foreach ($tn in @($dllObj.types)) {
            if (-not $ranModByType.ContainsKey($tn)) {
                $ranModByType[$tn] = $mId
            }
        }
    }

    $rxLoad = [regex]::new('^\[Info\s*:\s*BepInEx\]\s+Loading\s+\[([^\]]+)\]', [System.Text.RegularExpressions.RegexOptions]::Compiled)
    $rxBundle = [regex]::new('^\[Info\s*:\s*Blueprinter\]\s+\[BundleRegistry\]\s+Loaded\s+(.+?)\s+from\s+(.+)$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
    $rxLogErr = [regex]::new('^\[(?:Error|Fatal)\s*:\s*([^\]]+)\]\s*(.*)$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
    $rxCrit = [regex]::new('(TypeLoadException|MissingMethodException|MissingFieldException|MissingMemberException|HarmonyException)', [System.Text.RegularExpressions.RegexOptions]::Compiled)

    # Track [Error/Fatal : Source] lines in LogOutput.log keyed by exact Source
    $logErrBySource = @{}
    $shareMode = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete

    if ($logExists) {
        $fs = $null
        $sr = $null
        try {
            $fs = [System.IO.FileStream]::new($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $shareMode)
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
            $curErrRec = $null
            while ($null -ne ($line = $sr.ReadLine())) {
                if ($line.Length -eq 0) { $curErrRec = $null; continue }
                $c0 = $line[0]
                if ($c0 -eq '[') {
                    $curErrRec = $null
                    if ($line.StartsWith('[Info', [System.StringComparison]::Ordinal)) {
                        if ($line.IndexOf('Loading [', [System.StringComparison]::Ordinal) -ge 0) {
                            $mL = $rxLoad.Match($line)
                            if ($mL.Success) {
                                $inside = $mL.Groups[1].Value.Trim()
                                $pInfo = $null
                                if ($pluginKeyToInfo.TryGetValue($inside, [ref]$pInfo)) {
                                    $null = $ranMods.Add($pInfo.modId)
                                    $ranPluginNameToModId[$pInfo.pluginName] = $pInfo.modId
                                    & $registerDllAsRan $pInfo.modId $pInfo.dll
                                }
                            }
                        } elseif ($line.IndexOf('[BundleRegistry] Loaded ', [System.StringComparison]::Ordinal) -ge 0) {
                            $mB = $rxBundle.Match($line)
                            if ($mB.Success) {
                                $place = $mB.Groups[2].Value.Trim()
                                $matchedModId = ''
                                $matchedDll = $null
                                if ($place.StartsWith('resource:', [System.StringComparison]::OrdinalIgnoreCase)) {
                                    $restRes = $place.Substring(9)
                                    $cIdx = $restRes.IndexOf(':')
                                    if ($cIdx -gt 0) {
                                        $asmKey = $restRes.Substring(0, $cIdx)
                                        $rInfo = $null
                                        if ($resourceAsmToInfo.TryGetValue($asmKey, [ref]$rInfo)) {
                                            $matchedModId = $rInfo.modId
                                            $matchedDll = $rInfo.dll
                                        }
                                    }
                                } else {
                                    $normPlace = $place.Replace('/', '\')
                                    $nbInfo = $null
                                    if ($enabledNobpPathToInfo.TryGetValue($normPlace, [ref]$nbInfo)) {
                                        $matchedModId = $nbInfo.modId
                                    } else {
                                        foreach ($fm in $sortedFolderMatchers) {
                                            if ($normPlace.StartsWith($fm.dirPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                                                $inExcluded = $false
                                                foreach ($exSub in @($fm.excludedSubdirs)) {
                                                    if ($normPlace.StartsWith($exSub, [System.StringComparison]::OrdinalIgnoreCase)) {
                                                        $inExcluded = $true; break
                                                    }
                                                }
                                                if ($inExcluded) { continue }
                                                $fileOk = $true
                                                if ($logTicks -gt 0 -and (Test-Path -LiteralPath $normPlace -PathType Leaf)) {
                                                    $pfi2 = Get-Item -LiteralPath $normPlace -ErrorAction SilentlyContinue
                                                    if ($null -ne $pfi2 -and $pfi2.LastWriteTimeUtc.Ticks -gt $logTicks) { $fileOk = $false }
                                                }
                                                if ($fileOk) {
                                                    $matchedModId = $fm.modId
                                                    break
                                                }
                                            }
                                        }
                                    }
                                }
                                if (-not [string]::IsNullOrWhiteSpace($matchedModId)) {
                                    $null = $ranMods.Add($matchedModId)
                                    if ($null -ne $matchedDll) {
                                        & $registerDllAsRan $matchedModId $matchedDll
                                    } elseif ($snapshotsById.ContainsKey($matchedModId)) {
                                        foreach ($d in @($snapshotsById[$matchedModId].dlls)) {
                                            if ($d.loaded -and ($logTicks -le 0 -or $d.lastWriteUtcTicks -le $logTicks)) {
                                                & $registerDllAsRan $matchedModId $d
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } elseif ($line.StartsWith('[Error', [System.StringComparison]::Ordinal) -or $line.StartsWith('[Fatal', [System.StringComparison]::Ordinal)) {
                        $mE = $rxLogErr.Match($line)
                        if ($mE.Success) {
                            $src = $mE.Groups[1].Value.Trim()
                            if (-not $logErrBySource.ContainsKey($src)) {
                                $logErrBySource[$src] = [ordered]@{
                                    errorCount          = 0
                                    criticalCount       = 0
                                    startupFailureCount = 0
                                    snippets            = (New-Object 'System.Collections.Generic.List[string]')
                                    snippetSet          = (New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal))
                                    lastCountedCrit     = $false
                                    lastCountedStartup  = $false
                                }
                            }
                            $rec = $logErrBySource[$src]
                            $rec.errorCount++
                            $rec.lastCountedCrit = $false
                            $rec.lastCountedStartup = $false
                            if ($rxCrit.IsMatch($line)) {
                                $rec.criticalCount++
                                $rec.lastCountedCrit = $true
                            }
                            if ($line.IndexOf('BepInEx.Bootstrap.Chainloader:Start', [System.StringComparison]::Ordinal) -ge 0) {
                                $rec.startupFailureCount++
                                $rec.lastCountedStartup = $true
                            }
                            $snip = $line.Trim()
                            if ($snip.Length -gt 260) { $snip = $snip.Substring(0, 260) + '...' }
                            if ($rec.snippets.Count -lt 5 -and $rec.snippetSet.Add($snip)) {
                                $rec.snippets.Add($snip)
                            }
                            $curErrRec = $rec
                        }
                    }
                } elseif ($null -ne $curErrRec -and ($c0 -eq ' ' -or $c0 -eq "`t")) {
                    if (-not $curErrRec.lastCountedStartup -and $line.IndexOf('BepInEx.Bootstrap.Chainloader:Start', [System.StringComparison]::Ordinal) -ge 0) {
                        $curErrRec.startupFailureCount++
                        $curErrRec.lastCountedStartup = $true
                    }
                    if (-not $curErrRec.lastCountedCrit -and $rxCrit.IsMatch($line)) {
                        $curErrRec.criticalCount++
                        $curErrRec.lastCountedCrit = $true
                    }
                } else {
                    $curErrRec = $null
                }
            }
        } catch {
        } finally {
            if ($null -ne $sr) { $sr.Dispose() }
            if ($null -ne $fs) { $fs.Dispose() }
        }
    }

    # Initialize per-mod session stats for every mod that ran
    $sessionStats = @{}
    foreach ($mId in $ranMods) {
        $sessionStats[$mId] = [ordered]@{
            errorCount          = 0
            criticalCount       = 0
            startupFailureCount = 0
            firstError          = ''
            firstErrorLog       = ''
            snippets            = (New-Object 'System.Collections.Generic.List[object]')
            snippetSet          = (New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal))
        }
    }

    # Merge LogOutput.log errors ONLY when Source is an exact plugin name that ran
    foreach ($src in $logErrBySource.Keys) {
        $targetModId = ''
        if ($ranPluginNameToModId.TryGetValue($src, [ref]$targetModId)) {
            $rec = $logErrBySource[$src]
            $st = $sessionStats[$targetModId]
            $st.errorCount += $rec.errorCount
            $st.criticalCount += $rec.criticalCount
            $st.startupFailureCount += $rec.startupFailureCount
            foreach ($sn in $rec.snippets) {
                if ([string]::IsNullOrWhiteSpace($st.firstError)) {
                    $st.firstError = $sn
                    $st.firstErrorLog = 'LogOutput.log'
                }
                if ($st.snippets.Count -lt 5 -and $st.snippetSet.Add("LogOutput.log|$sn")) {
                    $st.snippets.Add([pscustomobject]@{ log = 'LogOutput.log'; text = $sn })
                }
            }
        }
    }

    # Read Player.log (with 5-minute mismatch guard when game is closed)
    $playerLogChecked = $false
    $playerLogNote = ''
    $unassignedCount = 0

    if (-not $plExists) {
        $playerLogNote = if ($plAccessDenied) { 'Player.log could not be read (access denied)' } else { 'Player.log not found' }
    } elseif ($logExists -and (-not $gameRunning) -and $null -ne $plLastWriteUtc -and $null -ne $logLastWriteUtc -and ([Math]::Abs(($plLastWriteUtc - $logLastWriteUtc).TotalMinutes) -gt 5.0)) {
        $playerLogNote = 'Player.log ignored (last written more than 5 minutes apart from LogOutput.log)'
    } else {
        $rxExStart = [regex]::new('^([\w.]*Exception)(?::|$)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
        $rxMvid = [regex]::new('\bin\s+<([0-9a-fA-F]{32})>', [System.Text.RegularExpressions.RegexOptions]::Compiled)
        $rxUnityFrame = [regex]::new('^[A-Za-z_][\w.`+<>]*(?:\.[A-Za-z_][\w.`+<>]*)*:[A-Za-z_.][\w.`+<>]*\([^)]*\)\s*$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
        $frameCache = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)

        $inEx = $false
        $exType = ''
        $exHeader = ''
        $exAssignedMod = ''
        $exIsStartup = $false

        $flushEx = {
            if (-not $inEx) { return }
            if (-not [string]::IsNullOrWhiteSpace($exAssignedMod) -and $sessionStats.ContainsKey($exAssignedMod)) {
                $st = $sessionStats[$exAssignedMod]
                $st.errorCount++
                if ($exIsStartup) { $st.startupFailureCount++ }
                if ($rxCrit.IsMatch($exType)) { $st.criticalCount++ }
                $snip = $exHeader.Trim()
                if ($snip.Length -gt 260) { $snip = $snip.Substring(0, 260) + '...' }
                if ([string]::IsNullOrWhiteSpace($st.firstError)) {
                    $st.firstError = $snip
                    $st.firstErrorLog = 'Player.log'
                }
                if ($st.snippets.Count -lt 5 -and $st.snippetSet.Add("Player.log|$snip")) {
                    $st.snippets.Add([pscustomobject]@{ log = 'Player.log'; text = $snip })
                }
            } else {
                $unassignedCount++
            }
            $inEx = $false
            $exType = ''
            $exHeader = ''
            $exAssignedMod = ''
            $exIsStartup = $false
        }

        $pfs = $null
        $psr = $null
        try {
            $pfs = [System.IO.FileStream]::new($effectivePlayerLog, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $shareMode)
            $psr = [System.IO.StreamReader]::new($pfs, [System.Text.Encoding]::UTF8, $true)
            while ($null -ne ($line = $psr.ReadLine())) {
                if ($inEx) {
                    if ($line.Length -ge 5 -and ($line.StartsWith('  at ', [System.StringComparison]::Ordinal) -or ($line[0] -eq ' ' -and $line.TrimStart().StartsWith('at ', [System.StringComparison]::Ordinal)) -or ($line[0] -eq "`t" -and $line.TrimStart().StartsWith('at ', [System.StringComparison]::Ordinal)))) {
                        if (-not $exIsStartup -and ($line.IndexOf('BepInEx.Bootstrap.Chainloader:Start', [System.StringComparison]::Ordinal) -ge 0 -or $line.IndexOf('BepInEx.Bootstrap.Chainloader.Start', [System.StringComparison]::Ordinal) -ge 0)) {
                            $exIsStartup = $true
                        }
                        if ([string]::IsNullOrWhiteSpace($exAssignedMod)) {
                            $cachedMod = ''
                            if (-not $frameCache.TryGetValue($line, [ref]$cachedMod)) {
                                $cachedMod = Resolve-PlayerLogFrameModId -FrameLine $line -RanModByMvid $ranModByMvid -RanModByType $ranModByType -RxMvid $rxMvid
                                $frameCache[$line] = $cachedMod
                            }
                            if (-not [string]::IsNullOrWhiteSpace($cachedMod)) {
                                $exAssignedMod = $cachedMod
                            }
                        }
                        continue
                    } elseif ($line.Length -ge 5 -and $line[0] -ne ' ' -and $line[0] -ne "`t" -and $line.IndexOf(':') -gt 0 -and $line.IndexOf('(') -gt 0 -and $rxUnityFrame.IsMatch($line)) {
                        if (-not $exIsStartup -and ($line.IndexOf('BepInEx.Bootstrap.Chainloader:Start', [System.StringComparison]::Ordinal) -ge 0 -or $line.IndexOf('BepInEx.Bootstrap.Chainloader.Start', [System.StringComparison]::Ordinal) -ge 0)) {
                            $exIsStartup = $true
                        }
                        continue
                    } elseif ($line.StartsWith('Rethrow as ', [System.StringComparison]::Ordinal) -or $line.StartsWith('---', [System.StringComparison]::Ordinal)) {
                        continue
                    } else {
                        . $flushEx
                    }
                }

                if ($line.Length -ge 9 -and $line[0] -ne ' ' -and $line[0] -ne "`t" -and $line.IndexOf('Exception', [System.StringComparison]::Ordinal) -ge 0) {
                    $mEx = $rxExStart.Match($line)
                    if ($mEx.Success) {
                        $inEx = $true
                        $exType = $mEx.Groups[1].Value
                        $exHeader = $line
                        $exAssignedMod = ''
                        $exIsStartup = $false
                    }
                }
            }
            . $flushEx
            $playerLogChecked = $true
        } catch {
            $playerLogChecked = $false
            $playerLogNote = 'Player.log could not be read (locked or inaccessible)'
        } finally {
            if ($null -ne $psr) { $psr.Dispose() }
            if ($null -ne $pfs) { $pfs.Dispose() }
        }
    }

    $sessionTimeIso = if ($null -ne $logLastWriteUtc) { $logLastWriteUtc.ToString('o') } else { '' }
    $byModId = @{}

    foreach ($mId in $sessionStats.Keys) {
        $st = $sessionStats[$mId]
        $resKind = if ($st.startupFailureCount -gt 0) {
            'startup_failed'
        } elseif ($st.errorCount -ge 5 -or $st.criticalCount -gt 0) {
            'errors'
        } elseif ($st.errorCount -ge 1) {
            'minor'
        } elseif ($playerLogChecked) {
            'clean'
        } else {
            'unknown'
        }

        $snap = $snapshotsById[$mId]
        $snipStrings = @($st.snippets | ForEach-Object { "[$($_.log)] $($_.text)" })
        $byModId[$mId] = [pscustomobject]@{
            modId               = $mId
            ranInSession        = $true
            fromMemory          = $false
            loadedInLog         = $true
            result              = $resKind
            hasRuntimeErrors    = ($resKind -in @('startup_failed', 'errors'))
            errorCount          = [int]$st.errorCount
            criticalCount       = [int]$st.criticalCount
            startupFailureCount = [int]$st.startupFailureCount
            firstError          = $st.firstError
            firstErrorLog       = $st.firstErrorLog
            snippets            = [object[]]@($snipStrings)
            snippetItems        = [object[]]@($st.snippets.ToArray())
            sessionTimeUtc      = $sessionTimeIso
            playerLogChecked    = [bool]$playerLogChecked
            playerLogNote       = $playerLogNote
            gameFingerprint     = $gameFp
            dllMvids            = [object[]]@($snap.dllMvids)
            nobpIdents          = [object[]]@($snap.nobpIdents)
        }
    }

    # Persist to & merge from local\runtime_health.json when ToolDataDir is provided
    if (-not [string]::IsNullOrWhiteSpace($ToolDataDir) -and -not [string]::IsNullOrWhiteSpace($gameFp)) {
        $store = Load-RuntimeHealthStore -ToolDataDir $ToolDataDir
        $storeDirty = $false

        # Update store for every mod that RAN in this session (newer or equal session replaces old)
        foreach ($mId in $byModId.Keys) {
            $cur = $byModId[$mId]
            $storeKey = $mId.ToLowerInvariant()
            $shouldWrite = $true
            if ($store.Contains($storeKey)) {
                $prev = $store[$storeKey]
                $prevFp = [string](Get-ObjectProperty -Object $prev -Name 'gameFingerprint' -Default '')
                $prevTime = [string](Get-ObjectProperty -Object $prev -Name 'sessionTimeUtc' -Default '')
                if ($prevFp -eq $gameFp -and (Test-RuntimeIdentityMatch -SavedEntry $prev -ModSnapshot $snapshotsById[$mId])) {
                    if (-not [string]::IsNullOrWhiteSpace($prevTime) -and -not [string]::IsNullOrWhiteSpace($cur.sessionTimeUtc)) {
                        try {
                            $dtPrev = [DateTimeOffset]::Parse($prevTime).UtcDateTime
                            $dtCur  = [DateTimeOffset]::Parse($cur.sessionTimeUtc).UtcDateTime
                            if ($dtCur -lt $dtPrev) {
                                $shouldWrite = $false
                            }
                        } catch {}
                    }
                    # Avoid dirty write if identical record already saved
                    if ($shouldWrite -and $prevTime -eq $cur.sessionTimeUtc -and
                        ([string](Get-ObjectProperty -Object $prev -Name 'result' -Default '')) -eq $cur.result -and
                        ([bool](Get-ObjectProperty -Object $prev -Name 'playerLogChecked' -Default $false)) -eq $cur.playerLogChecked -and
                        ([int](Get-ObjectProperty -Object $prev -Name 'errorCount' -Default 0)) -eq $cur.errorCount) {
                        $shouldWrite = $false
                    }
                }
            }
            if ($shouldWrite) {
                $store[$storeKey] = [ordered]@{
                    modId               = $cur.modId
                    dllMvids            = [object[]]@($cur.dllMvids)
                    nobpIdents          = [object[]]@($cur.nobpIdents)
                    gameFingerprint     = $gameFp
                    sessionTimeUtc      = $cur.sessionTimeUtc
                    playerLogChecked    = [bool]$cur.playerLogChecked
                    playerLogNote       = $cur.playerLogNote
                    result              = $cur.result
                    errorCount          = [int]$cur.errorCount
                    criticalCount       = [int]$cur.criticalCount
                    startupFailureCount = [int]$cur.startupFailureCount
                    firstError          = $cur.firstError
                    firstErrorLog       = $cur.firstErrorLog
                    snippets            = [object[]]@($cur.snippets)
                    snippetItems        = [object[]]@($cur.snippetItems)
                }
                $storeDirty = $true
            }
        }

        if ($storeDirty) {
            try { Save-RuntimeHealthStore -ToolDataDir $ToolDataDir -EntriesMap $store } catch {}
        }

        # For installed mods that did NOT run in this session, restore remembered result ONLY if exact identity & gameFingerprint match
        foreach ($mId in $snapshotsById.Keys) {
            if ($byModId.ContainsKey($mId)) { continue }
            $storeKey = $mId.ToLowerInvariant()
            if (-not $store.Contains($storeKey)) { continue }
            $saved = $store[$storeKey]
            $savedFp = [string](Get-ObjectProperty -Object $saved -Name 'gameFingerprint' -Default '')
            if ($savedFp -ne $gameFp) { continue }
            if (-not (Test-RuntimeIdentityMatch -SavedEntry $saved -ModSnapshot $snapshotsById[$mId])) { continue }
            $savedRes = [string](Get-ObjectProperty -Object $saved -Name 'result' -Default 'unknown')
            $savedPlChecked = [bool](Get-ObjectProperty -Object $saved -Name 'playerLogChecked' -Default $false)
            if ($savedRes -eq 'clean' -and -not $savedPlChecked) { $savedRes = 'unknown' }
            $byModId[$mId] = [pscustomobject]@{
                modId               = $mId
                ranInSession        = $false
                fromMemory          = $true
                loadedInLog         = $true
                result              = $savedRes
                hasRuntimeErrors    = ($savedRes -in @('startup_failed', 'errors'))
                errorCount          = [int](Get-ObjectProperty -Object $saved -Name 'errorCount' -Default 0)
                criticalCount       = [int](Get-ObjectProperty -Object $saved -Name 'criticalCount' -Default 0)
                startupFailureCount = [int](Get-ObjectProperty -Object $saved -Name 'startupFailureCount' -Default 0)
                firstError          = [string](Get-ObjectProperty -Object $saved -Name 'firstError' -Default '')
                firstErrorLog       = [string](Get-ObjectProperty -Object $saved -Name 'firstErrorLog' -Default '')
                snippets            = [object[]]@(Get-ObjectProperty -Object $saved -Name 'snippets' -Default @())
                snippetItems        = [object[]]@(Get-ObjectProperty -Object $saved -Name 'snippetItems' -Default @())
                sessionTimeUtc      = [string](Get-ObjectProperty -Object $saved -Name 'sessionTimeUtc' -Default '')
                playerLogChecked    = $savedPlChecked
                playerLogNote       = [string](Get-ObjectProperty -Object $saved -Name 'playerLogNote' -Default '')
                gameFingerprint     = $savedFp
                dllMvids            = [object[]]@($snapshotsById[$mId].dllMvids)
                nobpIdents          = [object[]]@($snapshotsById[$mId].nobpIdents)
            }
        }
    }

    $report = [pscustomobject]@{
        byModId          = $byModId
        logOutputPresent = [bool]$logExists
        playerLogChecked = [bool]$playerLogChecked
        playerLogNote    = $playerLogNote
        sessionTimeUtc   = $sessionTimeIso
        unassignedCount  = [int]$unassignedCount
    }
    $script:CompatLogHealthCache.Key = $cacheKey
    $script:CompatLogHealthCache.Value = $report
    return $report
}

function Get-InstalledModLogHealth {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [object[]]$InstalledMods = @(),
        [string]$PlayerLogPath = '',
        [string]$ToolDataDir = '',
        [string]$MonoCecilPath = '',
        $GameProfile = $null,
        [nullable[bool]]$GameRunningOverride = $null,
        [switch]$NoCache
    )
    $rep = Get-RuntimeHealthReport -GameDir $GameDir -InstalledMods $InstalledMods -PlayerLogPath $PlayerLogPath -ToolDataDir $ToolDataDir -MonoCecilPath $MonoCecilPath -GameProfile $GameProfile -GameRunningOverride $GameRunningOverride -NoCache:$NoCache
    return $rep.byModId
}


# ============================================================================
# UnityFS AssetBundle Header Parser
# ============================================================================
function Get-UnityFsHeaderFromBytes {
    param(
        [byte[]]$Bytes,
        [string]$SourceName = ''
    )
    if ($null -eq $Bytes -or $Bytes.Length -lt 20) { return $null }
    # Check "UnityFS\0" magic (8 bytes: 55 6E 69 74 79 46 53 00)
    $magic = [System.Text.Encoding]::ASCII.GetString($Bytes, 0, 7)
    if ($magic -ne 'UnityFS' -or $Bytes[7] -ne 0) { return $null }

    # Offset 8..11 = big-endian int32 format version; offset 12 = null-terminated playerVersion; next = null-terminated generatorVersion
    $pos = 12
    $nullIdx1 = [Array]::IndexOf($Bytes, [byte]0, $pos)
    if ($nullIdx1 -lt $pos -or ($nullIdx1 - $pos) -gt 48) { return $null }
    $playerVer = [System.Text.Encoding]::ASCII.GetString($Bytes, $pos, ($nullIdx1 - $pos))

    $pos2 = $nullIdx1 + 1
    if ($pos2 -ge $Bytes.Length) { return $null }
    $nullIdx2 = [Array]::IndexOf($Bytes, [byte]0, $pos2)
    if ($nullIdx2 -lt $pos2 -or ($nullIdx2 - $pos2) -gt 64) { return $null }
    $genVer = [System.Text.Encoding]::ASCII.GetString($Bytes, $pos2, ($nullIdx2 - $pos2))

    $maj = 0
    $mMaj = [regex]::Match($genVer, '^([0-9]+)\.')
    if ($mMaj.Success) { $maj = [int]$mMaj.Groups[1].Value }

    return [pscustomobject]@{
        source           = $SourceName
        playerVersion    = $playerVer
        generatorVersion = $genVer
        unityMajor       = $maj
    }
}

function Ensure-MonoCecilLoaded {
    param([string]$MonoCecilPath)
    if ($script:CompatMonoCecilLoaded) { return $true }
    if ([string]::IsNullOrWhiteSpace($MonoCecilPath) -or -not (Test-Path -LiteralPath $MonoCecilPath)) {
        return $false
    }
    try {
        [void][System.Reflection.Assembly]::LoadFrom($MonoCecilPath)
        $script:CompatMonoCecilLoaded = $true
        return $true
    } catch {
        return $false
    }
}

function Read-CecilAssemblyFromFile {
    param([Parameter(Mandatory = $true)][string]$DllPath)
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $ms = New-Object System.IO.MemoryStream
    $fs = [System.IO.FileStream]::new($DllPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $fs.CopyTo($ms)
    } finally {
        $fs.Dispose()
    }
    $ms.Position = 0
    $rp = New-Object Mono.Cecil.ReaderParameters
    $rp.ReadSymbols = $false
    $asm = [Mono.Cecil.AssemblyDefinition]::ReadAssembly($ms, $rp)
    return [pscustomobject]@{
        Assembly = $asm
        Stream   = $ms
    }
}

function Get-UnityFsBundleInfo {
    param(
        [string[]]$ModFiles = @(),
        [int]$GameUnityMajor = 0,
        [bool]$MonoCecilLoaded = $false
    )
    $bundles = New-Object 'System.Collections.Generic.List[object]'
    $mismatches = New-Object 'System.Collections.Generic.List[string]'

    foreach ($file in @($ModFiles | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
        $ext = [System.IO.Path]::GetExtension($file).ToLowerInvariant()
        $name = [System.IO.Path]::GetFileName($file)

        if ($ext -in @('.nobp', '.bundle', '.assets', '.unity3d')) {
            $fs = $null
            try {
                $fs = [System.IO.FileStream]::new($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                $len = [Math]::Min(256, [int]$fs.Length)
                $buf = New-Object byte[] $len
                $null = $fs.Read($buf, 0, $len)
                $hdr = Get-UnityFsHeaderFromBytes -Bytes $buf -SourceName $name
                if ($null -ne $hdr) {
                    $bundles.Add($hdr)
                    # Unity 6000 is backward-compatible with Unity 2022.3 LTS UnityFS format 7 bundles; only flag pre-2022 as structural mismatch
                    if ($GameUnityMajor -gt 0 -and $hdr.unityMajor -gt 0 -and $hdr.unityMajor -ne $GameUnityMajor) {
                        if (-not ($GameUnityMajor -ge 6000 -and $hdr.unityMajor -eq 2022)) {
                            $mismatches.Add("$name built for Unity $($hdr.generatorVersion) (game uses Unity $GameUnityMajor.x)")
                        }
                    }
                }
            } catch {
            } finally {
                if ($null -ne $fs) { $fs.Dispose() }
            }
        } elseif ($ext -eq '.dll' -and $MonoCecilLoaded) {
            $holder = $null
            try {
                $holder = Read-CecilAssemblyFromFile -DllPath $file
                foreach ($res in $holder.Assembly.MainModule.Resources) {
                    if ($res.ResourceType.ToString() -eq 'Embedded') {
                        $rs = $null
                        try {
                            $rs = $res.GetResourceStream()
                            $len = [Math]::Min(256, [int]$rs.Length)
                            if ($len -ge 20) {
                                $buf = New-Object byte[] $len
                                $null = $rs.Read($buf, 0, $len)
                                $srcLabel = "$name::$($res.Name)"
                                $hdr = Get-UnityFsHeaderFromBytes -Bytes $buf -SourceName $srcLabel
                                if ($null -ne $hdr) {
                                    $bundles.Add($hdr)
                                    if ($GameUnityMajor -gt 0 -and $hdr.unityMajor -gt 0 -and $hdr.unityMajor -ne $GameUnityMajor) {
                                        if (-not ($GameUnityMajor -ge 6000 -and $hdr.unityMajor -eq 2022)) {
                                            $mismatches.Add("$srcLabel built for Unity $($hdr.generatorVersion) (game uses Unity $GameUnityMajor.x)")
                                        }
                                    }
                                }
                            }
                        } catch {
                        } finally {
                            if ($null -ne $rs) { $rs.Dispose() }
                        }
                    }
                }
            } catch {
            } finally {
                if ($null -ne $holder) {
                    if ($null -ne $holder.Assembly) { $holder.Assembly.Dispose() }
                    if ($null -ne $holder.Stream) { $holder.Stream.Dispose() }
                }
            }
        }
    }

    return [pscustomobject]@{
        bundles    = @($bundles.ToArray())
        mismatches = @($mismatches.ToArray())
    }
}

# ============================================================================
# Mono.Cecil Live Game Indexer & Mod Binary / Harmony / IL Scanner
# ============================================================================
function Get-HarmonyPatchTargetsFromAssembly {
    param([Parameter(Mandatory = $true)]$Assembly)

    $targets = New-Object 'System.Collections.Generic.List[object]'
    $transpilers = New-Object 'System.Collections.Generic.List[string]'

    foreach ($t in $Assembly.MainModule.Types) {
        $classTargetType = ''
        $classTargetMethod = ''
        $isHarmonyClass = $false

        foreach ($attr in $t.CustomAttributes) {
            if ($attr.AttributeType.Name -eq 'HarmonyPatch') {
                $isHarmonyClass = $true
                $tName = ''
                $mName = ''
                foreach ($arg in $attr.ConstructorArguments) {
                    if ($arg.Type.FullName -eq 'System.Type' -and $null -ne $arg.Value) {
                        $tName = $arg.Value.FullName
                    } elseif ($arg.Type.FullName -eq 'System.String' -and -not [string]::IsNullOrWhiteSpace([string]$arg.Value)) {
                        $mName = [string]$arg.Value
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($tName)) { $classTargetType = $tName }
                if (-not [string]::IsNullOrWhiteSpace($mName)) { $classTargetMethod = $mName }
                if (-not [string]::IsNullOrWhiteSpace($classTargetType) -and -not [string]::IsNullOrWhiteSpace($classTargetMethod)) {
                    $targets.Add([pscustomobject]@{
                        targetType   = $classTargetType
                        targetMethod = $classTargetMethod
                        patchSource  = $t.FullName
                    })
                }
            }
        }

        foreach ($m in $t.Methods) {
            $isTranspiler = $false
            foreach ($attr in $m.CustomAttributes) {
                if ($attr.AttributeType.Name -eq 'HarmonyTranspiler') {
                    $isTranspiler = $true
                } elseif ($attr.AttributeType.Name -eq 'HarmonyPatch') {
                    $isHarmonyClass = $true
                    $mtName = $classTargetType
                    $mmName = ''
                    foreach ($arg in $attr.ConstructorArguments) {
                        if ($arg.Type.FullName -eq 'System.Type' -and $null -ne $arg.Value) {
                            $mtName = $arg.Value.FullName
                        } elseif ($arg.Type.FullName -eq 'System.String' -and -not [string]::IsNullOrWhiteSpace([string]$arg.Value)) {
                            $mmName = [string]$arg.Value
                        }
                    }
                    if (-not [string]::IsNullOrWhiteSpace($mtName) -and -not [string]::IsNullOrWhiteSpace($mmName)) {
                        $targets.Add([pscustomobject]@{
                            targetType   = $mtName
                            targetMethod = $mmName
                            patchSource  = "$($t.FullName)::$($m.Name)"
                        })
                    }
                }
            }
            if ($isTranspiler -or ($isHarmonyClass -and $m.Name -eq 'Transpiler')) {
                $transpilers.Add("$($t.FullName)::$($m.Name)")
            }
        }
    }

    return [pscustomobject]@{
        targets     = @($targets.ToArray())
        transpilers = @($transpilers.ToArray())
    }
}

function Add-AssemblyTypesToIndex {
    param(
        [Parameter(Mandatory = $true)]$Assembly,
        [Parameter(Mandatory = $true)][string]$AsmName,
        [Parameter(Mandatory = $true)]$TypeSet,
        [Parameter(Mandatory = $true)]$MemberMap,
        [hashtable]$BaseTypeMap = $null
    )
    $allTypes = New-Object 'System.Collections.Generic.Queue[object]'
    foreach ($t in $Assembly.MainModule.Types) { $allTypes.Enqueue($t) }
    while ($allTypes.Count -gt 0) {
        $t = $allTypes.Dequeue()
        $fullName = $t.FullName
        $null = $TypeSet.Add($fullName)
        $null = $TypeSet.Add("$AsmName|$fullName")

        if ($null -ne $BaseTypeMap -and $null -ne $t.BaseType) {
            $BaseTypeMap[$fullName] = $t.BaseType.FullName
        }

        if (-not $MemberMap.ContainsKey($fullName)) {
            $MemberMap[$fullName] = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        }
        $mSet = $MemberMap[$fullName]
        foreach ($m in $t.Methods) {
            $null = $mSet.Add("M:$($m.Name)")
            $null = $mSet.Add("M:$($m.Name)/$($m.Parameters.Count)")
        }
        foreach ($f in $t.Fields) {
            $null = $mSet.Add("F:$($f.Name)")
            if ($f.Name -match '^<([^>]+)>k__BackingField$') {
                $null = $mSet.Add("F:$($Matches[1])")
            }
        }
        foreach ($p in $t.Properties) {
            $null = $mSet.Add("P:$($p.Name)")
            $null = $mSet.Add("F:$($p.Name)")
        }
        if ($t.HasNestedTypes) {
            foreach ($nt in $t.NestedTypes) { $allTypes.Enqueue($nt) }
        }
    }
}

function Test-ModIsEnabled {
    param($Mod)
    if ($null -eq $Mod) { return $false }
    $p = $Mod.PSObject.Properties['IsEnabled']
    if ($null -ne $p) { return [bool]$p.Value }
    $loc = [string](Get-ObjectProperty -Object $Mod -Name 'Location' -Default 'enabled-plugin')
    return ($loc -ne 'disabled')
}

function Get-LiveAssemblyIndex {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [string]$MonoCecilPath = '',
        [object[]]$InstalledMods = @()
    )
    if ([string]::IsNullOrWhiteSpace($MonoCecilPath)) {
        $MonoCecilPath = Join-Path $GameDir 'BepInEx\core\Mono.Cecil.dll'
    }
    if (-not (Ensure-MonoCecilLoaded -MonoCecilPath $MonoCecilPath)) {
        return [pscustomobject]@{
            loaded             = $false
            indexedAssemblies  = @()
            types              = $null
            members            = $null
            harmonyTargetsByMod = @{}
        }
    }

    $managedDir = Join-Path $GameDir 'NuclearOption_Data\Managed'
    $asmCSharpPath = Join-Path $managedDir 'Assembly-CSharp.dll'
    $mtimeKey = ''
    if (Test-Path -LiteralPath $asmCSharpPath) {
        $mtimeKey = (Get-Item -LiteralPath $asmCSharpPath).LastWriteTimeUtc.Ticks.ToString()
    }
    $enabledModIds = @($InstalledMods | Where-Object { Test-ModIsEnabled $_ } | ForEach-Object { $_.Id }) -join ','
    $cacheKey = "$GameDir|$mtimeKey|$enabledModIds"
    if ($script:CompatAssemblyIndexCache.Key -eq $cacheKey -and $null -ne $script:CompatAssemblyIndexCache.Value) {
        return $script:CompatAssemblyIndexCache.Value
    }

    $typeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    $memberMap = @{}
    $baseTypeMap = @{}
    $indexedAsms = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    if (Test-Path -LiteralPath $managedDir) {
        $managedDlls = @(Get-ChildItem -LiteralPath $managedDir -Filter '*.dll' -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -eq 'Assembly-CSharp.dll' -or $_.Name -eq 'Assembly-CSharp-firstpass.dll' -or $_.Name -like 'UnityEngine*.dll'
        })
        foreach ($dll in $managedDlls) {
            $holder = $null
            try {
                $holder = Read-CecilAssemblyFromFile -DllPath $dll.FullName
                $asmName = $holder.Assembly.Name.Name
                $null = $indexedAsms.Add($asmName)
                Add-AssemblyTypesToIndex -Assembly $holder.Assembly -AsmName $asmName -TypeSet $typeSet -MemberMap $memberMap -BaseTypeMap $baseTypeMap
            } catch {
            } finally {
                if ($null -ne $holder) {
                    if ($null -ne $holder.Assembly) { $holder.Assembly.Dispose() }
                    if ($null -ne $holder.Stream) { $holder.Stream.Dispose() }
                }
            }
        }
    }

    # Index enabled plugin DLLs (for dependency APIs like Blueprinter) and collect Harmony patch targets per mod
    $harmonyTargetsByMod = @{}
    foreach ($m in @($InstalledMods | Where-Object { Test-ModIsEnabled $_ })) {
        $folder = [string](Get-ObjectProperty -Object $m -Name 'FolderPath' -Default '')
        if ([string]::IsNullOrWhiteSpace($folder) -or -not (Test-Path -LiteralPath $folder)) { continue }
        $modTargets = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        if (Test-Path -LiteralPath $folder -PathType Leaf) {
            $fi = Get-Item -LiteralPath $folder -ErrorAction SilentlyContinue
            $dlls = if ($null -ne $fi -and $fi.Extension -ieq '.dll') { @($fi) } else { @() }
        } else {
            $dlls = @(Get-ChildItem -LiteralPath $folder -Filter '*.dll' -File -ErrorAction SilentlyContinue)
        }
        foreach ($dll in $dlls) {
            $holder = $null
            try {
                $holder = Read-CecilAssemblyFromFile -DllPath $dll.FullName
                $asmName = $holder.Assembly.Name.Name
                $null = $indexedAsms.Add($asmName)
                Add-AssemblyTypesToIndex -Assembly $holder.Assembly -AsmName $asmName -TypeSet $typeSet -MemberMap $memberMap -BaseTypeMap $baseTypeMap
                $hp = Get-HarmonyPatchTargetsFromAssembly -Assembly $holder.Assembly
                foreach ($t in @($hp.targets)) {
                    $null = $modTargets.Add("$($t.targetType)::$($t.targetMethod)")
                }
            } catch {
            } finally {
                if ($null -ne $holder) {
                    if ($null -ne $holder.Assembly) { $holder.Assembly.Dispose() }
                    if ($null -ne $holder.Stream) { $holder.Stream.Dispose() }
                }
            }
        }
        if ($modTargets.Count -gt 0) {
            $harmonyTargetsByMod[$m.Id] = @($modTargets)
        }
    }

    $idx = [pscustomobject]@{
        loaded              = ($indexedAsms.Count -gt 0)
        indexedAssemblies   = @($indexedAsms)
        types               = $typeSet
        members             = $memberMap
        baseTypes           = $baseTypeMap
        harmonyTargetsByMod = $harmonyTargetsByMod
    }
    $script:CompatAssemblyIndexCache.Key = $cacheKey
    $script:CompatAssemblyIndexCache.Value = $idx
    return $idx
}

function Test-MemberInLiveIndex {
    param(
        [Parameter(Mandatory = $true)]$LiveIndex,
        [Parameter(Mandatory = $true)][string]$TypeFullName,
        [Parameter(Mandatory = $true)][string]$MemberKind,
        [Parameter(Mandatory = $true)][string]$MemberName,
        [int]$ParamCount = -1
    )
    $curType = $TypeFullName
    $baseMap = Get-ObjectProperty -Object $LiveIndex -Name 'baseTypes' -Default $null
    for ($depth = 0; $depth -lt 10 -and -not [string]::IsNullOrWhiteSpace($curType); $depth++) {
        if ($LiveIndex.members.ContainsKey($curType)) {
            $mSet = $LiveIndex.members[$curType]
            if ($MemberKind -eq 'M' -and $ParamCount -ge 0) {
                if ($mSet.Contains("M:$MemberName/$ParamCount") -or $mSet.Contains("M:$MemberName")) { return $true }
            } elseif ($mSet.Contains("${MemberKind}:${MemberName}")) {
                return $true
            }
        }
        if ($null -ne $baseMap -and $baseMap.ContainsKey($curType)) {
            $curType = [string]$baseMap[$curType]
        } else {
            break
        }
    }
    return $false
}

function Invoke-ModBinaryScan {
    param(
        [Parameter(Mandatory = $true)][string]$ScanDir,
        [Parameter(Mandatory = $true)]$GameProfile,
        $LiveIndex = $null,
        [hashtable]$ModMeta = @{},
        [object[]]$InstalledMods = @()
    )

    $missingTypes = New-Object 'System.Collections.Generic.List[string]'
    $missingMembers = New-Object 'System.Collections.Generic.List[string]'
    $brokenHarmonyPatches = New-Object 'System.Collections.Generic.List[string]'
    $transpilers = New-Object 'System.Collections.Generic.List[string]'
    $missingReflectionTargets = New-Object 'System.Collections.Generic.List[string]'
    $missingDependencies = New-Object 'System.Collections.Generic.List[string]'
    $incompatibilities = New-Object 'System.Collections.Generic.List[string]'
    $harmonyOverlaps = New-Object 'System.Collections.Generic.List[string]'
    $sameAuthorHarmonyOverlaps = New-Object 'System.Collections.Generic.List[string]'
    $unresolvedReflectionCount = 0
    $missingCodeInStartupOrHarmony = $false

    $modFiles = @()
    if (Test-Path -LiteralPath $ScanDir -PathType Leaf) {
        $modFiles = @($ScanDir)
    } elseif (Test-Path -LiteralPath $ScanDir -PathType Container) {
        $modFiles = @(Get-ChildItem -LiteralPath $ScanDir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }
    $dllFiles = @($modFiles | Where-Object { [System.IO.Path]::GetExtension($_).ToLowerInvariant() -eq '.dll' })

    $cecilUsed = $false
    $cecilNote = ''
    if (-not $GameProfile.hasMonoCecil -or $null -eq $LiveIndex -or -not $LiveIndex.loaded) {
        $cecilNote = 'Mono.Cecil.dll or game Managed assemblies not available; skipped deep DLL ABI/Harmony inspection.'
    } else {
        $cecilUsed = Ensure-MonoCecilLoaded -MonoCecilPath $GameProfile.monoCecilPath
        if (-not $cecilUsed) {
            $cecilNote = 'Failed to load BepInEx\core\Mono.Cecil.dll; skipped deep DLL inspection.'
        }
    }

    # 1. UnityFS AssetBundle version check (standalone files + embedded DLL resources)
    $ufsInfo = Get-UnityFsBundleInfo -ModFiles $modFiles -GameUnityMajor ([int]$GameProfile.unityMajor) -MonoCecilLoaded $cecilUsed

    # Build installed/enabled mod lookup for dependency, incompatibility & author checks
    $enabledIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $installedIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $installedOwnerById = @{}
    foreach ($im in @($InstalledMods | Where-Object { $_ })) {
        if (-not [string]::IsNullOrWhiteSpace($im.Id)) {
            $null = $installedIdSet.Add($im.Id)
            if (Test-ModIsEnabled $im) { $null = $enabledIdSet.Add($im.Id) }
            $imOwner = [string](Get-ObjectProperty -Object $im -Name 'GitHubOwner' -Default '')
            if ([string]::IsNullOrWhiteSpace($imOwner)) {
                $imRepo = [string](Get-ObjectProperty -Object $im -Name 'Repo' -Default '')
                if ($imRepo -match '^([^/\s]+)/') { $imOwner = $Matches[1] }
            }
            if (-not [string]::IsNullOrWhiteSpace($imOwner)) {
                $installedOwnerById[$im.Id] = $imOwner.ToLowerInvariant()
            }
        }
    }
    $selfModId = if ($ModMeta.ContainsKey('id')) { [string]$ModMeta['id'] } else { '' }
    $selfOwner = ''
    if ($ModMeta.ContainsKey('repo') -and [string]$ModMeta['repo'] -match '^([^/\s]+)/') {
        $selfOwner = $Matches[1].ToLowerInvariant()
    } elseif (-not [string]::IsNullOrWhiteSpace($selfModId) -and $installedOwnerById.ContainsKey($selfModId)) {
        $selfOwner = $installedOwnerById[$selfModId]
    }
    $selfPrefix = ''
    if ($selfModId -match '^([A-Za-z0-9_-]{3,})\.') {
        $candPref = $Matches[1].ToLowerInvariant()
        if ($candPref -notin @('com', 'org', 'net', 'mod', 'no', 'nomm')) { $selfPrefix = $candPref }
    }

    # 2. NOMNOM metadata dependencies, extends, incompatibilities
    $reqDeps = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($depKey in @('dependencies', 'extends')) {
        if ($ModMeta.ContainsKey($depKey) -and $null -ne $ModMeta[$depKey]) {
            foreach ($d in @($ModMeta[$depKey])) {
                $ds = if ($d -is [string]) { $d } else { [string](Get-ObjectProperty -Object $d -Name 'id' -Default '') }
                if (-not [string]::IsNullOrWhiteSpace($ds)) { $null = $reqDeps.Add($ds.Trim()) }
            }
        }
    }
    if ($ModMeta.ContainsKey('incompatibilities') -and $null -ne $ModMeta['incompatibilities']) {
        foreach ($inc in @($ModMeta['incompatibilities'])) {
            $incId = if ($inc -is [string]) { $inc } else { [string](Get-ObjectProperty -Object $inc -Name 'id' -Default '') }
            if (-not [string]::IsNullOrWhiteSpace($incId) -and $enabledIdSet.Contains($incId.Trim())) {
                $incompatibilities.Add("Incompatible with enabled mod: $incId")
            }
        }
    }

    # 3. Mono.Cecil deep DLL inspection
    if ($cecilUsed -and $dllFiles.Count -gt 0) {
        $indexedAsmSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($a in @($LiveIndex.indexedAssemblies)) { $null = $indexedAsmSet.Add($a) }

        foreach ($dllPath in $dllFiles) {
            $dllName = [System.IO.Path]::GetFileName($dllPath)
            $holder = $null
            try {
                $holder = Read-CecilAssemblyFromFile -DllPath $dllPath
                $modAsm = $holder.Assembly
                $mainMod = $modAsm.MainModule
                $dllMissingTypes = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
                $dllMissingMembers = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

                # 3a. TypeReferences against indexed game/plugin assemblies
                foreach ($tr in $mainMod.GetTypeReferences()) {
                    $scopeName = if ($null -ne $tr.Scope) { $tr.Scope.Name } else { '' }
                    if ($scopeName -and $indexedAsmSet.Contains($scopeName)) {
                        if (-not $LiveIndex.types.Contains($tr.FullName)) {
                            $null = $dllMissingTypes.Add($tr.FullName)
                            $item = "$dllName -> missing type $($tr.FullName) (in $scopeName)"
                            if (-not $missingTypes.Contains($item)) { $missingTypes.Add($item) }
                        }
                    }
                }

                # 3b. MemberReferences (Methods & Fields) against indexed game/plugin assemblies
                foreach ($mr in $mainMod.GetMemberReferences()) {
                    $dt = $mr.DeclaringType
                    if ($null -eq $dt -or $dt.IsGenericInstance -or $dt.IsArray) { continue }
                    $scopeName = if ($null -ne $dt.Scope) { $dt.Scope.Name } else { '' }
                    if ($scopeName -and $indexedAsmSet.Contains($scopeName)) {
                        if (-not $LiveIndex.types.Contains($dt.FullName)) { continue } # Already reported in missingTypes
                        if ($mr -is [Mono.Cecil.MethodReference]) {
                            if ($mr.Name -eq '.ctor' -or $mr.Name -eq '.cctor') { continue }
                            if (-not (Test-MemberInLiveIndex -LiveIndex $LiveIndex -TypeFullName $dt.FullName -MemberKind 'M' -MemberName $mr.Name -ParamCount $mr.Parameters.Count)) {
                                $null = $dllMissingMembers.Add("M:$($dt.FullName)::$($mr.Name)/$($mr.Parameters.Count)")
                                $item = "$dllName -> missing method $($dt.FullName)::$($mr.Name)()"
                                if (-not $missingMembers.Contains($item)) { $missingMembers.Add($item) }
                            }
                        } elseif ($mr -is [Mono.Cecil.FieldReference]) {
                            if (-not (Test-MemberInLiveIndex -LiveIndex $LiveIndex -TypeFullName $dt.FullName -MemberKind 'F' -MemberName $mr.Name)) {
                                $null = $dllMissingMembers.Add("F:$($dt.FullName)::$($mr.Name)")
                                $item = "$dllName -> missing field $($dt.FullName)::$($mr.Name)"
                                if (-not $missingMembers.Contains($item)) { $missingMembers.Add($item) }
                            }
                        }
                    }
                }

                # 3b-reach. Check if any missing type/member in this DLL is reachable from BepInPlugin startup or Harmony patch methods
                if (-not $missingCodeInStartupOrHarmony -and ($dllMissingTypes.Count -gt 0 -or $dllMissingMembers.Count -gt 0)) {
                    $localMethods = @{}
                    $bfs = New-Object 'System.Collections.Generic.Queue[object]'
                    $visited = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
                    $allModTypes = New-Object 'System.Collections.Generic.Queue[object]'
                    foreach ($mt0 in $mainMod.Types) { $allModTypes.Enqueue($mt0) }
                    $flatTypes = New-Object 'System.Collections.Generic.List[object]'
                    while ($allModTypes.Count -gt 0) {
                        $mt = $allModTypes.Dequeue()
                        $flatTypes.Add($mt)
                        foreach ($mm in $mt.Methods) {
                            $localMethods[$mm.FullName] = $mm
                        }
                        if ($mt.HasNestedTypes) {
                            foreach ($nt in $mt.NestedTypes) { $allModTypes.Enqueue($nt) }
                        }
                    }
                    $harmonyMethodAttrs = @('HarmonyPatch', 'HarmonyPrefix', 'HarmonyPostfix', 'HarmonyTranspiler', 'HarmonyFinalizer', 'HarmonyTargetMethod', 'HarmonyTargetMethods', 'HarmonyPrepare', 'HarmonyCleanup')
                    $harmonyMethodNames = @('Prefix', 'Postfix', 'Transpiler', 'Finalizer', 'Prepare', 'Cleanup', 'TargetMethod', 'TargetMethods')
                    $startupNames = @('Awake', 'OnEnable', 'Start', '.ctor', '.cctor')
                    foreach ($mt in $flatTypes) {
                        $isPlugClass = $false
                        $isHarmClass = $false
                        if ($mt.HasCustomAttributes) {
                            foreach ($ca in $mt.CustomAttributes) {
                                if ($ca.AttributeType.Name -eq 'BepInPlugin') { $isPlugClass = $true }
                                elseif ($ca.AttributeType.Name -eq 'HarmonyPatch') { $isHarmClass = $true }
                            }
                        }
                        foreach ($mm in $mt.Methods) {
                            $isSeed = $false
                            if ($isPlugClass -and $mm.Name -in $startupNames) {
                                $isSeed = $true
                            } elseif ($isHarmClass -and $mm.Name -in $harmonyMethodNames) {
                                $isSeed = $true
                            } elseif ($mm.HasCustomAttributes) {
                                foreach ($ca in $mm.CustomAttributes) {
                                    if ($ca.AttributeType.Name -in $harmonyMethodAttrs) { $isSeed = $true; break }
                                }
                            }
                            if ($isSeed -and $visited.Add($mm.FullName)) {
                                $bfs.Enqueue($mm)
                            }
                        }
                    }
                    while ($bfs.Count -gt 0 -and -not $missingCodeInStartupOrHarmony) {
                        $curM = $bfs.Dequeue()
                        if (-not $curM.HasBody) { continue }
                        foreach ($ins in $curM.Body.Instructions) {
                            $opObj = $ins.Operand
                            if ($null -eq $opObj) { continue }
                            if ($opObj -is [Mono.Cecil.TypeReference]) {
                                if ($dllMissingTypes.Contains($opObj.FullName)) {
                                    $missingCodeInStartupOrHarmony = $true; break
                                }
                            } elseif ($opObj -is [Mono.Cecil.MethodReference]) {
                                $dt2 = $opObj.DeclaringType
                                if ($null -ne $dt2) {
                                    if ($dllMissingTypes.Contains($dt2.FullName) -or
                                        $dllMissingMembers.Contains("M:$($dt2.FullName)::$($opObj.Name)/$($opObj.Parameters.Count)")) {
                                        $missingCodeInStartupOrHarmony = $true; break
                                    }
                                }
                                $opName = $ins.OpCode.Name
                                if ($opName -eq 'call' -or $opName -eq 'callvirt' -or $opName -eq 'newobj') {
                                    $ck = $opObj.FullName
                                    if ($localMethods.ContainsKey($ck) -and $visited.Add($ck)) {
                                        $bfs.Enqueue($localMethods[$ck])
                                    } elseif ($opObj -is [Mono.Cecil.GenericInstanceMethod]) {
                                        $ek = $opObj.ElementMethod.FullName
                                        if ($localMethods.ContainsKey($ek) -and $visited.Add($ek)) {
                                            $bfs.Enqueue($localMethods[$ek])
                                        }
                                    }
                                }
                            } elseif ($opObj -is [Mono.Cecil.FieldReference]) {
                                $dt2 = $opObj.DeclaringType
                                if ($null -ne $dt2) {
                                    if ($dllMissingTypes.Contains($dt2.FullName) -or
                                        $dllMissingMembers.Contains("F:$($dt2.FullName)::$($opObj.Name)")) {
                                        $missingCodeInStartupOrHarmony = $true; break
                                    }
                                }
                            }
                        }
                    }
                }

                # 3c. HarmonyPatch targets, Transpilers, and Cross-Mod Harmony Overlaps
                $hpInfo = Get-HarmonyPatchTargetsFromAssembly -Assembly $modAsm
                foreach ($trp in @($hpInfo.transpilers)) {
                    $transpilers.Add("$dllName -> $trp")
                }
                foreach ($ht in @($hpInfo.targets)) {
                    $tFull = $ht.targetType
                    $mName = $ht.targetMethod
                    if ($LiveIndex.types.Contains($tFull)) {
                        if (-not (Test-MemberInLiveIndex -LiveIndex $LiveIndex -TypeFullName $tFull -MemberKind 'M' -MemberName $mName)) {
                            $item = "$dllName -> broken [HarmonyPatch] target ${tFull}::${mName}()"
                            if (-not $brokenHarmonyPatches.Contains($item)) { $brokenHarmonyPatches.Add($item) }
                        }
                    }
                    # Check cross-mod Harmony overlap (distinguish same-author vs different-author mods)
                    $sig = "${tFull}::${mName}"
                    foreach ($otherModId in $LiveIndex.harmonyTargetsByMod.Keys) {
                        if (-not [string]::IsNullOrWhiteSpace($selfModId) -and $otherModId -eq $selfModId) { continue }
                        if (@($LiveIndex.harmonyTargetsByMod[$otherModId]) -contains $sig) {
                            $otherOwner = if ($installedOwnerById.ContainsKey($otherModId)) { $installedOwnerById[$otherModId] } else { '' }
                            $otherPrefix = ''
                            if ($otherModId -match '^([A-Za-z0-9_-]{3,})\.') {
                                $cp = $Matches[1].ToLowerInvariant()
                                if ($cp -notin @('com', 'org', 'net', 'mod', 'no', 'nomm')) { $otherPrefix = $cp }
                            }
                            $isSameAuthor = (
                                (-not [string]::IsNullOrWhiteSpace($selfOwner) -and -not [string]::IsNullOrWhiteSpace($otherOwner) -and $selfOwner -eq $otherOwner) -or
                                (-not [string]::IsNullOrWhiteSpace($selfPrefix) -and -not [string]::IsNullOrWhiteSpace($otherPrefix) -and $selfPrefix -eq $otherPrefix)
                            )
                            if ($isSameAuthor) {
                                $ov = "Same-author overlap with '$otherModId' on $sig (usually intentional/compatible)"
                                if (-not $sameAuthorHarmonyOverlaps.Contains($ov)) { $sameAuthorHarmonyOverlaps.Add($ov) }
                            } else {
                                $ov = "Both this mod and enabled mod '$otherModId' patch $sig"
                                if (-not $harmonyOverlaps.Contains($ov)) { $harmonyOverlaps.Add($ov) }
                            }
                        }
                    }
                }

                # 3d. [BepInDependency] attributes + Deep IL Reflection scan
                foreach ($t in $mainMod.Types) {
                    foreach ($attr in $t.CustomAttributes) {
                        if ($attr.AttributeType.Name -eq 'BepInDependency' -and $attr.ConstructorArguments.Count -ge 1) {
                            $depGuid = [string]$attr.ConstructorArguments[0].Value
                            # Check if SoftDependency (enum value 2)
                            $isSoft = $false
                            if ($attr.ConstructorArguments.Count -ge 2 -and [int]$attr.ConstructorArguments[1].Value -eq 2) {
                                $isSoft = $true
                            }
                            if (-not $isSoft -and -not [string]::IsNullOrWhiteSpace($depGuid)) {
                                $null = $reqDeps.Add($depGuid.Trim())
                            }
                        }
                    }

                    foreach ($m in $t.Methods) {
                        if (-not $m.HasBody) { continue }
                        $ins = $m.Body.Instructions
                        $lastTypeToken = ''
                        $lastTypeIdx = -999
                        $lastStr = ''
                        $lastStrIdx = -999
                        for ($i = 0; $i -lt $ins.Count; $i++) {
                            $op = $ins[$i].OpCode.Name
                            if ($op -eq 'ldtoken' -and $ins[$i].Operand -is [Mono.Cecil.TypeReference]) {
                                $lastTypeToken = $ins[$i].Operand.FullName
                                $lastTypeIdx = $i
                            } elseif ($op -eq 'ldstr' -and $ins[$i].Operand -is [string]) {
                                $lastStr = [string]$ins[$i].Operand
                                $lastStrIdx = $i
                            } elseif ($op -eq 'call' -or $op -eq 'callvirt') {
                                $callee = $ins[$i].Operand
                                if ($callee -is [Mono.Cecil.MethodReference]) {
                                    $cDecl = $callee.DeclaringType.Name
                                    $cName = $callee.Name
                                    if (($cDecl -eq 'AccessTools' -and $cName -in @('Method', 'Field', 'Property', 'TypeByName')) -or
                                        ($cDecl -eq 'Type' -and $cName -in @('GetMethod', 'GetField', 'GetProperty', 'GetType'))) {
                                        $typeIsAdjacent = (($i - $lastTypeIdx) -le 6)
                                        $strIsAdjacent  = (($i - $lastStrIdx) -le 5)
                                        if ($typeIsAdjacent -and $strIsAdjacent -and -not [string]::IsNullOrWhiteSpace($lastTypeToken) -and -not [string]::IsNullOrWhiteSpace($lastStr) -and $LiveIndex.types.Contains($lastTypeToken)) {
                                            $kind = if ($cName -like '*Field*') { 'F' } elseif ($cName -like '*Property*') { 'P' } else { 'M' }
                                            if ($cName -notin @('TypeByName', 'GetType')) {
                                                if (-not (Test-MemberInLiveIndex -LiveIndex $LiveIndex -TypeFullName $lastTypeToken -MemberKind $kind -MemberName $lastStr)) {
                                                    $refItem = "$dllName -> reflection $cDecl.$cName(${lastTypeToken}, '$lastStr') not found"
                                                    if (-not $missingReflectionTargets.Contains($refItem)) { $missingReflectionTargets.Add($refItem) }
                                                }
                                            }
                                        } elseif ($strIsAdjacent -and $cName -in @('TypeByName', 'GetType') -and -not [string]::IsNullOrWhiteSpace($lastStr)) {
                                            if ($lastStr -notlike 'System.*' -and $lastStr -notlike 'UnityEngine.*' -and -not $LiveIndex.types.Contains($lastStr)) {
                                                $unresolvedReflectionCount++
                                            }
                                        }
                                        $lastStr = ''
                                        $lastStrIdx = -999
                                        $lastTypeToken = ''
                                        $lastTypeIdx = -999
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {
            } finally {
                if ($null -ne $holder) {
                    if ($null -ne $holder.Assembly) { $holder.Assembly.Dispose() }
                    if ($null -ne $holder.Stream) { $holder.Stream.Dispose() }
                }
            }
        }
    }

    # Resolve all collected required dependencies against enabled mods
    foreach ($dep in $reqDeps) {
        if (-not [string]::IsNullOrWhiteSpace($selfModId) -and $dep -eq $selfModId) { continue }
        if (-not $enabledIdSet.Contains($dep)) {
            $stateNote = if ($installedIdSet.Contains($dep)) { 'installed but disabled' } else { 'not installed' }
            $missingDependencies.Add("Required dependency '$dep' is $stateNote")
        }
    }

    return [pscustomobject]@{
        monoCecilUsed             = [bool]$cecilUsed
        cecilNote                 = $cecilNote
        dllCount                  = $dllFiles.Count
        missingTypes              = @($missingTypes.ToArray())
        missingMembers            = @($missingMembers.ToArray())
        brokenHarmonyPatches      = @($brokenHarmonyPatches.ToArray())
        transpilers               = @($transpilers.ToArray())
        missingReflectionTargets  = @($missingReflectionTargets.ToArray())
        unresolvedReflectionCount = [int]$unresolvedReflectionCount
        unityBundles              = @($ufsInfo.bundles)
        unityMismatches           = @($ufsInfo.mismatches)
        missingDependencies           = @($missingDependencies.ToArray())
        incompatibilities             = @($incompatibilities.ToArray())
        harmonyOverlaps               = @($harmonyOverlaps.ToArray())
        sameAuthorHarmonyOverlaps     = @($sameAuthorHarmonyOverlaps.ToArray())
        missingCodeInStartupOrHarmony = [bool]$missingCodeInStartupOrHarmony
    }
}


# ============================================================================
# GitHub Community Signals, Deterministic Verdict & OpenAI-Compatible AI Client
# ============================================================================
function Get-ModGitHubSignals {
    param(
        [string]$Repo = '',
        $State = $null,
        [string]$Token = '',
        [string]$GameExeLastWriteUtc = ''
    )

    $releaseTag = ''
    $releasePublishedUtc = ''
    $releasePredatesGame = $false
    $releaseNotes = ''
    $openIssues = New-Object 'System.Collections.Generic.List[object]'
    $readmeExcerpt = ''

    if ([string]::IsNullOrWhiteSpace($Repo) -or $Repo -notmatch '^[^/\s]+/[^/\s]+$') {
        return [pscustomobject]@{
            releaseTag          = ''
            releasePublishedUtc = ''
            releasePredatesGame = $false
            releaseNotes        = ''
            openIssues          = [object[]]@()
            readmeExcerpt       = ''
        }
    }

    if ($null -eq $State) { $State = Load-State }
    $repoParts = $Repo.Trim() -split '/', 2
    $ghOwner = $repoParts[0]
    $ghRepoName = $repoParts[1]

    # 1. Latest release metadata (uses Owner/Repo signature of Get-LatestGitHubRelease)
    try {
        $rel = Get-LatestGitHubRelease -Owner $ghOwner -Repo $ghRepoName -IncludePrereleases $true -State $State
        if ($null -ne $rel -and $null -ne $rel.Release) {
            $releaseTag = [string](Get-ObjectProperty -Object $rel -Name 'TagName' -Default '')
            $pub = [string](Get-ObjectProperty -Object $rel.Release -Name 'published_at' -Default '')
            $releasePublishedUtc = $pub
            $body = [string](Get-ObjectProperty -Object $rel.Release -Name 'body' -Default '')
            if ($body.Length -gt 1200) { $body = $body.Substring(0, 1200) + '...' }
            $releaseNotes = $body

            if (-not [string]::IsNullOrWhiteSpace($pub) -and -not [string]::IsNullOrWhiteSpace($GameExeLastWriteUtc)) {
                try {
                    $relDt = [DateTimeOffset]::Parse($pub).UtcDateTime
                    $exeDt = [DateTimeOffset]::Parse($GameExeLastWriteUtc).UtcDateTime
                    if (($exeDt - $relDt).TotalHours -gt 24) {
                        $releasePredatesGame = $true
                    }
                } catch {}
            }
        }
    } catch {}

    # 2. Recent open issues & PRs (top 10, ETag-cached via -IsGitHubApi)
    try {
        $issuesUrl = "https://api.github.com/repos/$ghOwner/$ghRepoName/issues?state=open&per_page=10&sort=updated"
        $res = Invoke-CachedJsonGet -Url $issuesUrl -State $State -IsGitHubApi
        if ($null -ne $res -and $null -ne $res.Data) {
            foreach ($iss in @($res.Data | Select-Object -First 10)) {
                $title = [string](Get-ObjectProperty -Object $iss -Name 'title' -Default '')
                if ([string]::IsNullOrWhiteSpace($title)) { continue }
                $body = [string](Get-ObjectProperty -Object $iss -Name 'body' -Default '')
                if ($body.Length -gt 240) { $body = $body.Substring(0, 240) + '...' }
                $openIssues.Add([pscustomobject]@{
                    number    = [int](Get-ObjectProperty -Object $iss -Name 'number' -Default 0)
                    title     = $title
                    createdAt = [string](Get-ObjectProperty -Object $iss -Name 'created_at' -Default '')
                    isPr      = ($null -ne (Get-ObjectProperty -Object $iss -Name 'pull_request'))
                    excerpt   = $body
                })
            }
        }
    } catch {}

    # 3. Raw README excerpt (0 GitHub API quota)
    try {
        $rawUrls = @(
            "https://raw.githubusercontent.com/$Repo/main/README.md",
            "https://raw.githubusercontent.com/$Repo/master/README.md"
        )
        foreach ($u in $rawUrls) {
            try {
                $req = [System.Net.HttpWebRequest]::Create($u)
                $req.Method = 'GET'
                $req.UserAgent = 'Erans-Nuclear-Manager'
                $req.Timeout = 8000
                $resp = $req.GetResponse()
                try {
                    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $txt = $sr.ReadToEnd()
                    $sr.Dispose()
                    if (-not [string]::IsNullOrWhiteSpace($txt)) {
                        $readmeExcerpt = if ($txt.Length -gt 1800) { $txt.Substring(0, 1800) + '...' } else { $txt }
                        break
                    }
                } finally {
                    $resp.Dispose()
                }
            } catch {}
        }
    } catch {}

    return [pscustomobject]@{
        releaseTag          = $releaseTag
        releasePublishedUtc = $releasePublishedUtc
        releasePredatesGame = [bool]$releasePredatesGame
        releaseNotes        = $releaseNotes
        openIssues          = [object[]]@($openIssues.ToArray())
        readmeExcerpt       = $readmeExcerpt
    }
}

function Get-VerdictRank {
    param([string]$Verdict)
    switch ($Verdict) {
        'likely_broken'     { return 2 }
        'caution'           { return 1 }
        'likely_compatible' { return 0 }
        default             { return 1 }
    }
}

function Resolve-FinalCompatVerdict {
    param(
        $Findings = $null,
        $RuntimeHealth = $null,
        [string]$OriginalVerdict = 'likely_compatible',
        [string]$TargetMode = 'installed'
    )

    $origV = if ($OriginalVerdict -in @('likely_compatible', 'caution', 'likely_broken')) { $OriginalVerdict } else { 'likely_compatible' }

    $missingTypes         = @()
    $missingMembers       = @()
    $brokenHarmonyPatches = @()
    $missingDependencies  = @()
    $incompatibilities    = @()
    $hardFailures         = @()
    $structuralWarnings   = @()
    $softWarnings         = @()
    $openIssuesCount      = 0
    $hasReachField        = $false
    $missingInStartup     = $false

    if ($null -ne $Findings) {
        $missingTypes         = @(Get-ObjectProperty -Object $Findings -Name 'missingTypes' -Default @() | Where-Object { $_ })
        $missingMembers       = @(Get-ObjectProperty -Object $Findings -Name 'missingMembers' -Default @() | Where-Object { $_ })
        $brokenHarmonyPatches = @(Get-ObjectProperty -Object $Findings -Name 'brokenHarmonyPatches' -Default @() | Where-Object { $_ })
        $missingDependencies  = @(Get-ObjectProperty -Object $Findings -Name 'missingDependencies' -Default @() | Where-Object { $_ })
        $incompatibilities    = @(Get-ObjectProperty -Object $Findings -Name 'incompatibilities' -Default @() | Where-Object { $_ })
        $hardFailures         = @(Get-ObjectProperty -Object $Findings -Name 'hardFailures' -Default @() | Where-Object { $_ })
        $structuralWarnings   = @(Get-ObjectProperty -Object $Findings -Name 'structuralWarnings' -Default @() | Where-Object { $_ })
        $softWarnings         = @(Get-ObjectProperty -Object $Findings -Name 'softWarnings' -Default @() | Where-Object { $_ })
        $openIssuesCount      = [int](Get-ObjectProperty -Object $Findings -Name 'openIssuesCount' -Default 0)
        if ($Findings -is [System.Collections.IDictionary]) {
            if ($Findings.Contains('missingCodeInStartupOrHarmony') -and $null -ne $Findings['missingCodeInStartupOrHarmony']) {
                $hasReachField = $true
                $missingInStartup = [bool]$Findings['missingCodeInStartupOrHarmony']
            }
        } elseif ($null -ne $Findings.PSObject.Properties['missingCodeInStartupOrHarmony'] -and $null -ne $Findings.PSObject.Properties['missingCodeInStartupOrHarmony'].Value) {
            $hasReachField = $true
            $missingInStartup = [bool]$Findings.PSObject.Properties['missingCodeInStartupOrHarmony'].Value
        }
    }

    # Derive structured flags (also supporting older saved scans that only stored hardFailures strings)
    $hasDepOrIncomp = ($missingDependencies.Count -gt 0 -or $incompatibilities.Count -gt 0)
    $hasMissingCode = ($missingTypes.Count -gt 0 -or $missingMembers.Count -gt 0)
    $hasBrokenHarmony = ($brokenHarmonyPatches.Count -gt 0)

    if (-not $hasReachField -and $hardFailures.Count -gt 0) {
        foreach ($hf in $hardFailures) {
            $s = [string]$hf
            if ($s -match '^Required dependency\b|^Incompatible with enabled mod:') { $hasDepOrIncomp = $true }
            if ($s -match '-> missing (type|method|field)\b') { $hasMissingCode = $true }
            if ($s -match '-> broken \[HarmonyPatch\]') { $hasBrokenHarmony = $true }
        }
    }

    # Non-installed modes (update / catalog / github): missing code & dependency rules stay as-is;
    # GitHub reports & AI can give at most caution; installed session never proves anything about a different version.
    if ($TargetMode -ne 'installed') {
        $hasHard = $hasDepOrIncomp -or $hasMissingCode -or $hasBrokenHarmony -or (-not $hasReachField -and $hardFailures.Count -gt 0)
        if ($hasHard) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'likely_broken'
                reason          = 'Missing game code, broken Harmony patch, or missing dependency detected'
                ruleApplied     = 'remote_hard_failure'
            }
        }
        if ($structuralWarnings.Count -gt 0) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'caution'
                reason          = 'Structural compatibility warnings detected'
                ruleApplied     = 'remote_structural'
            }
        }
        if ($origV -in @('caution', 'likely_broken')) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'caution'
                reason          = 'Warnings or community reports suggest caution'
                ruleApplied     = 'remote_caution_cap'
            }
        }
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'likely_compatible'
            reason          = 'All binary, Harmony, and dependency checks passed'
            ruleApplied     = 'remote_clean'
        }
    }

    # Installed mode: extract remembered/current runtime health result
    $rtRes = ''
    $rtErrCount = 0
    if ($null -ne $RuntimeHealth) {
        $rtRes = [string](Get-ObjectProperty -Object $RuntimeHealth -Name 'result' -Default '')
        $rtPlChecked = [bool](Get-ObjectProperty -Object $RuntimeHealth -Name 'playerLogChecked' -Default $false)
        if ($rtRes -eq 'clean' -and -not $rtPlChecked) {
            $rtRes = 'unknown'
        }
        $rtErrCount = [int](Get-ObjectProperty -Object $RuntimeHealth -Name 'errorCount' -Default 0)
    }

    # Rule 1: startup_failed -> likely_broken
    if ($rtRes -eq 'startup_failed') {
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'likely_broken'
            reason          = 'Crashed at startup in your last session with this mod'
            ruleApplied     = 'rule_1_startup_failed'
        }
    }

    # Rule 2: required dependency missing now or enabled mod marked incompatible -> likely_broken
    if ($hasDepOrIncomp) {
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'likely_broken'
            reason          = 'Missing a required dependency or incompatible with an enabled mod'
            ruleApplied     = 'rule_2_dep_or_incompat'
        }
    }

    # Rule 3: runtime errors (5+ or critical) -> caution
    if ($rtRes -eq 'errors') {
        $errWord = if ($rtErrCount -eq 1) { 'error' } else { 'errors' }
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'caution'
            reason          = "Started, but logged $rtErrCount $errWord"
            ruleApplied     = 'rule_3_runtime_errors'
        }
    }

    # Rule 4 & Rule 5: clean or minor runtime result
    if ($rtRes -in @('clean', 'minor')) {
        if ($hasMissingCode -or $hasBrokenHarmony) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'caution'
                reason          = 'Started fine, but some features may not work'
                ruleApplied     = 'rule_4_clean_with_missing_code'
            }
        }
        if ($rtRes -eq 'minor') {
            $mWord = if ($rtErrCount -eq 1) { 'error' } else { 'errors' }
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'likely_compatible'
                reason          = "Started, with $rtErrCount minor $mWord"
                ruleApplied     = 'rule_5_minor'
            }
        }
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'likely_compatible'
            reason          = 'Started and ran without problems'
            ruleApplied     = 'rule_5_clean'
        }
    }

    # No runtime result (not run yet or unknown)
    # Rule 6: missing code at startup or in Harmony patch, or broken Harmony patch target -> likely_broken
    if ($hasReachField) {
        if ($missingInStartup -or $hasBrokenHarmony) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'likely_broken'
                reason          = 'Not run yet with this version'
                ruleApplied     = 'rule_6_startup_or_harmony_missing'
            }
        }
    } else {
        # Older saved scans without missingCodeInStartupOrHarmony: if they have hard failures and no result, keep likely_broken
        if ($hardFailures.Count -gt 0) {
            return [pscustomobject]@{
                originalVerdict = $origV
                finalVerdict    = 'likely_broken'
                reason          = 'Not run yet with this version'
                ruleApplied     = 'rule_6_legacy_hard_failure'
            }
        }
    }

    # Rule 7: missing code only elsewhere -> caution
    if ($hasMissingCode) {
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'caution'
            reason          = 'Not run yet with this version; missing game code found outside startup and Harmony patches'
            ruleApplied     = 'rule_7_non_startup_missing'
        }
    }

    # Rule 8: only warnings, GitHub reports, or AI opinion -> at most caution
    # Open issues are a ceiling (never worse than caution), not a reason to turn likely_compatible into caution.
    if ($structuralWarnings.Count -gt 0 -or $origV -in @('caution', 'likely_broken')) {
        return [pscustomobject]@{
            originalVerdict = $origV
            finalVerdict    = 'caution'
            reason          = 'Not run yet with this version; warnings or community reports suggest caution'
            ruleApplied     = 'rule_8_caution_cap'
        }
    }

    return [pscustomobject]@{
        originalVerdict = $origV
        finalVerdict    = 'likely_compatible'
        reason          = 'All binary, Harmony, and dependency checks passed'
        ruleApplied     = 'rule_8_clean'
    }
}

function Resolve-DeterministicCompatVerdict {
    param(
        [Parameter(Mandatory = $true)]$BinaryScan,
        $LogHealth = $null,
        $GitHubSignals = $null,
        [Parameter(Mandatory = $true)]$GameProfile,
        [hashtable]$ModMeta = @{},
        [string]$TargetMode = 'catalog'
    )

    $hardFailures = New-Object 'System.Collections.Generic.List[string]'
    $structuralWarnings = New-Object 'System.Collections.Generic.List[string]'
    $softWarnings = New-Object 'System.Collections.Generic.List[string]'
    $infoNotes = New-Object 'System.Collections.Generic.List[string]'
    $historicalLogErrors = New-Object 'System.Collections.Generic.List[string]'

    $missingTypes         = @($BinaryScan.missingTypes | Where-Object { $_ })
    $missingMembers       = @($BinaryScan.missingMembers | Where-Object { $_ })
    $brokenHarmonyPatches = @($BinaryScan.brokenHarmonyPatches | Where-Object { $_ })
    $missingDependencies  = @($BinaryScan.missingDependencies | Where-Object { $_ })
    $incompatibilities    = @($BinaryScan.incompatibilities | Where-Object { $_ })
    $missingInStartup     = [bool](Get-ObjectProperty -Object $BinaryScan -Name 'missingCodeInStartupOrHarmony' -Default $false)

    foreach ($x in $missingTypes)         { $hardFailures.Add($x) }
    foreach ($x in $missingMembers)       { $hardFailures.Add($x) }
    foreach ($x in $brokenHarmonyPatches) { $hardFailures.Add($x) }
    foreach ($x in $missingDependencies)  { $hardFailures.Add($x) }
    foreach ($x in $incompatibilities)    { $hardFailures.Add($x) }

    $skipGitHub = ($ModMeta.ContainsKey('skipGitHubSignals') -and [bool]$ModMeta['skipGitHubSignals'])
    if ($skipGitHub) {
        $infoNotes.Add('GitHub information is for a different build')
    }

    # Normalize runtime health result (supports new result field and legacy test fixtures)
    $rtResult = ''
    $rtPlChecked = $false
    $rtErrCount = 0
    if ($null -ne $LogHealth) {
        $rtResult = [string](Get-ObjectProperty -Object $LogHealth -Name 'result' -Default '')
        $rtPlChecked = [bool](Get-ObjectProperty -Object $LogHealth -Name 'playerLogChecked' -Default $false)
        $rtErrCount = [int](Get-ObjectProperty -Object $LogHealth -Name 'errorCount' -Default 0)
        if ([string]::IsNullOrWhiteSpace($rtResult)) {
            $hasErrLegacy = [bool](Get-ObjectProperty -Object $LogHealth -Name 'hasRuntimeErrors' -Default $false)
            $critLegacy   = [int](Get-ObjectProperty -Object $LogHealth -Name 'criticalCount' -Default 0)
            $sfLegacy     = [int](Get-ObjectProperty -Object $LogHealth -Name 'startupFailureCount' -Default 0)
            if ($sfLegacy -gt 0) { $rtResult = 'startup_failed' }
            elseif ($hasErrLegacy -or $critLegacy -gt 0 -or $rtErrCount -ge 5) { $rtResult = 'errors' }
            elseif ($rtErrCount -ge 1) { $rtResult = 'minor' }
        }
        if ($rtResult -eq 'clean' -and -not $rtPlChecked) { $rtResult = 'unknown' }
    }

    $ranCleanOrMinor = ($TargetMode -eq 'installed' -and $rtResult -in @('clean', 'minor'))

    # Runtime log errors: for installed mode record into notes/warnings; for pending updates keep as historical context only
    if ($null -ne $LogHealth) {
        $snips = @(Get-ObjectProperty -Object $LogHealth -Name 'snippets' -Default @() | Where-Object { $_ })
        if ($TargetMode -eq 'installed') {
            if ($rtResult -eq 'startup_failed') {
                $firstErr = [string](Get-ObjectProperty -Object $LogHealth -Name 'firstError' -Default ($snips | Select-Object -First 1))
                $firstLog = [string](Get-ObjectProperty -Object $LogHealth -Name 'firstErrorLog' -Default '')
                $logSuffix = if ($firstLog) { " ($firstLog)" } else { '' }
                $hardFailures.Add("Crashed at startup in your last session$logSuffix`: $firstErr")
            } elseif ($rtResult -eq 'errors') {
                $firstErr = [string](Get-ObjectProperty -Object $LogHealth -Name 'firstError' -Default ($snips | Select-Object -First 1))
                $firstLog = [string](Get-ObjectProperty -Object $LogHealth -Name 'firstErrorLog' -Default '')
                $logSuffix = if ($firstLog) { " ($firstLog)" } else { '' }
                $structuralWarnings.Add("Started, but logged $rtErrCount error(s) in your last session$logSuffix`: $firstErr")
            } elseif ($rtResult -eq 'minor') {
                $infoNotes.Add("Ran with $rtErrCount minor error(s) in your last session.")
            } elseif ($rtResult -eq 'clean') {
                $infoNotes.Add('Started and ran without problems in your last session (both LogOutput.log and Player.log checked).')
            } elseif ($rtResult -eq 'unknown') {
                $plNote = [string](Get-ObjectProperty -Object $LogHealth -Name 'playerLogNote' -Default 'Player.log could not be read')
                $infoNotes.Add("Loaded in LogOutput.log, but runtime health is unknown ($plNote).")
            }
        } else {
            foreach ($s in $snips) { $historicalLogErrors.Add($s) }
        }
    }

    foreach ($x in @($BinaryScan.unityMismatches)) {
        if ($x) {
            if ($ranCleanOrMinor) { $infoNotes.Add($x) } else { $structuralWarnings.Add($x) }
        }
    }
    foreach ($x in @($BinaryScan.missingReflectionTargets)) {
        if ($x) {
            if ($ranCleanOrMinor) { $infoNotes.Add("Missing reflection target (ran without problems): $x") } else { $structuralWarnings.Add($x) }
        }
    }
    foreach ($x in @($BinaryScan.transpilers)) {
        if ($x) {
            if ($ranCleanOrMinor) { $infoNotes.Add("Uses IL HarmonyTranspiler (ran without problems): $x") }
            else { $softWarnings.Add("Uses IL HarmonyTranspiler (may need re-testing after future game patches): $x") }
        }
    }
    foreach ($x in @($BinaryScan.harmonyOverlaps)) {
        if ($x) {
            if ($ranCleanOrMinor) { $infoNotes.Add("$x (ran together without problems)") }
            else { $structuralWarnings.Add($x) }
        }
    }
    $sameAuth = Get-ObjectProperty -Object $BinaryScan -Name 'sameAuthorHarmonyOverlaps' -Default @()
    foreach ($x in @($sameAuth)) { if ($x) { $infoNotes.Add($x) } }

    # Soft contextual signals (skipped when mod ran clean/minor or when GitHub/meta is for a different custom build)
    if (-not $skipGitHub) {
        $modGameVer = if ($ModMeta.ContainsKey('gameVersion') -and $ModMeta['gameVersion']) { [string]$ModMeta['gameVersion'] } else { '' }
        $liveGameVer = [string]$GameProfile.gameVersion
        $mLive = [regex]::Match($liveGameVer, '^([0-9]+)\.([0-9]+)')
        $mMod  = [regex]::Match($modGameVer, '^([0-9]+)\.([0-9]+)')
        if ($mLive.Success -and $mMod.Success) {
            $cmp = Compare-ModVersion -VersionA $modGameVer -VersionB $liveGameVer
            if ($cmp -lt 0) {
                $msg = "meta.json lists Nuclear Option $modGameVer while your game is $liveGameVer (note: meta.json can be stale after GitHub updates)."
                if ($ranCleanOrMinor) { $infoNotes.Add($msg) } else { $softWarnings.Add($msg) }
            }
        }
        $bpTargetVer = if ($ModMeta.ContainsKey('blueprinterTargetVersion') -and $ModMeta['blueprinterTargetVersion']) { [string]$ModMeta['blueprinterTargetVersion'] } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($bpTargetVer)) {
            if ((Compare-ModVersion -VersionA $bpTargetVer -VersionB '2.2.0') -lt 0) {
                $msg = "meta.json lists Blueprinter $bpTargetVer (Nuclear Option 0.35 uses Blueprinter 2.2.0+)."
                if ($ranCleanOrMinor) { $infoNotes.Add($msg) } else { $softWarnings.Add($msg) }
            }
        }
        if ($null -ne $GitHubSignals -and $GitHubSignals.releasePredatesGame) {
            $msg = "Latest GitHub release ($($GitHubSignals.releasePublishedUtc)) predates your current NuclearOption.exe update ($($GameProfile.gameExeLastWriteUtc))."
            if ($ranCleanOrMinor) { $infoNotes.Add($msg) } else { $softWarnings.Add($msg) }
        }
    }

    $openIssuesCount = if (-not $skipGitHub -and $null -ne $GitHubSignals) { @($GitHubSignals.openIssues).Count } else { 0 }
    if ($openIssuesCount -gt 0) {
        if ($ranCleanOrMinor) {
            $infoNotes.Add("$openIssuesCount open GitHub issue(s) exist on the repository (mod ran without problems in your last session).")
        } else {
            $infoNotes.Add("$openIssuesCount open GitHub issue(s) exist on the repository.")
        }
    }

    $findingsObj = [pscustomobject]@{
        missingTypes                  = [object[]]@($missingTypes)
        missingMembers                = [object[]]@($missingMembers)
        brokenHarmonyPatches          = [object[]]@($brokenHarmonyPatches)
        missingDependencies           = [object[]]@($missingDependencies)
        incompatibilities             = [object[]]@($incompatibilities)
        hardFailures                  = [object[]]@($hardFailures.ToArray())
        structuralWarnings            = [object[]]@($structuralWarnings.ToArray())
        softWarnings                  = [object[]]@($softWarnings.ToArray())
        openIssuesCount               = [int]$openIssuesCount
        missingCodeInStartupOrHarmony = [bool]$missingInStartup
    }

    $rtForRule = if ($TargetMode -eq 'installed' -and -not [string]::IsNullOrWhiteSpace($rtResult)) {
        [pscustomobject]@{
            result           = $rtResult
            playerLogChecked = $rtPlChecked
            errorCount       = $rtErrCount
        }
    } else { $null }

    $baseOrig = if ($softWarnings.Count -gt 0 -or $structuralWarnings.Count -gt 0) { 'caution' } else { 'likely_compatible' }
    $resolved = Resolve-FinalCompatVerdict -Findings $findingsObj -RuntimeHealth $rtForRule -OriginalVerdict $baseOrig -TargetMode $TargetMode
    $verdict = $resolved.finalVerdict

    # Min allowed verdict (for AI floor) and Max allowed verdict (for AI ceiling)
    $minResolved = Resolve-FinalCompatVerdict -Findings $findingsObj -RuntimeHealth $rtForRule -OriginalVerdict 'likely_compatible' -TargetMode $TargetMode
    $maxResolved = Resolve-FinalCompatVerdict -Findings $findingsObj -RuntimeHealth $rtForRule -OriginalVerdict 'likely_broken' -TargetMode $TargetMode
    $minAllowed = $minResolved.finalVerdict
    $maxAllowed = $maxResolved.finalVerdict

    $summary = if (-not [string]::IsNullOrWhiteSpace($resolved.reason)) {
        $resolved.reason + '.'
    } else {
        switch ($verdict) {
            'likely_broken'     { "Found $($hardFailures.Count) critical compatibility issue(s) against your current Nuclear Option install." }
            'caution'           { "Found compatibility warnings that warrant testing before relying on this mod." }
            'likely_compatible' { "All binary, Harmony, Unity bundle, and dependency checks passed against your current Nuclear Option install." }
        }
    }

    return [pscustomobject]@{
        verdict                       = $verdict
        minAllowedVerdict             = $minAllowed
        maxAllowedVerdict             = $maxAllowed
        verdictReason                 = $resolved.reason
        findingsForVerdict            = $findingsObj
        runtimeHealthForVerdict       = $rtForRule
        targetMode                    = $TargetMode
        hardFailures                  = [object[]]@($hardFailures.ToArray())
        structuralWarnings            = [object[]]@($structuralWarnings.ToArray())
        softWarnings                  = [object[]]@($softWarnings.ToArray())
        infoNotes                     = [object[]]@($infoNotes.ToArray())
        historicalLogErrors           = [object[]]@($historicalLogErrors.ToArray())
        missingTypes                  = [object[]]@($missingTypes)
        missingMembers                = [object[]]@($missingMembers)
        brokenHarmonyPatches          = [object[]]@($brokenHarmonyPatches)
        missingDependencies           = [object[]]@($missingDependencies)
        incompatibilities             = [object[]]@($incompatibilities)
        missingCodeInStartupOrHarmony = [bool]$missingInStartup
        defaultSummary                = $summary
    }
}

function Invoke-OpenAiHttpJson {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [string]$BodyJson = '',
        [hashtable]$ExtraHeaders = @{},
        [int]$TimeoutMs = 30000
    )
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.UserAgent = 'Erans-Nuclear-Manager'
    $req.Accept = 'application/json'
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.Headers.Add('Authorization', "Bearer $ApiKey")
    if ($Url -match 'commandcode\.ai') {
        $req.Headers.Add('CommandCode-Session-Id', [guid]::NewGuid().ToString())
    }
    if ($null -ne $ExtraHeaders) {
        foreach ($hk in $ExtraHeaders.Keys) {
            $req.Headers.Add([string]$hk, [string]$ExtraHeaders[$hk])
        }
    }

    if ($Method -eq 'POST') {
        $req.ContentType = 'application/json; charset=utf-8'
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($BodyJson)
        $req.ContentLength = $bytes.Length
        $rs = $req.GetRequestStream()
        try { $rs.Write($bytes, 0, $bytes.Length) } finally { $rs.Dispose() }
    }

    $resp = $null
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } catch [System.Net.WebException] {
        $errBody = ''
        if ($null -ne $_.Exception.Response) {
            try {
                $esr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $errBody = $esr.ReadToEnd()
                $esr.Dispose()
            } catch {}
        }
        $msg = $_.Exception.Message
        if (-not [string]::IsNullOrWhiteSpace($errBody)) {
            if ($errBody.Length -gt 240) { $errBody = $errBody.Substring(0, 240) + '...' }
            $msg = "$msg — $errBody"
        }
        throw $msg
    } finally {
        if ($null -ne $resp) { $resp.Dispose() }
    }
}

function Get-AiProviderModels {
    param(
        [Parameter(Mandatory = $true)][string]$BaseUrl,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [scriptblock]$HttpGetOverride = $null
    )
    if ([string]::IsNullOrWhiteSpace($BaseUrl) -or [string]::IsNullOrWhiteSpace($ApiKey)) {
        return , ([object[]]@())
    }
    $url = $BaseUrl.TrimEnd('/') + '/models'
    $raw = if ($null -ne $HttpGetOverride) {
        & $HttpGetOverride $url $ApiKey
    } else {
        Invoke-OpenAiHttpJson -Url $url -Method 'GET' -ApiKey $ApiKey -TimeoutMs 15000
    }
    $parsed = $raw | ConvertFrom-Json
    $list = New-Object 'System.Collections.Generic.List[string]'
    $data = Get-ObjectProperty -Object $parsed -Name 'data'
    if ($null -ne $data) {
        foreach ($m in @($data)) {
            $id = [string](Get-ObjectProperty -Object $m -Name 'id' -Default '')
            if (-not [string]::IsNullOrWhiteSpace($id)) { $list.Add($id.Trim()) }
        }
    }
    # Write each model ID to pipeline so callers using @(...) always get a flat 1D array
    return $list.ToArray()
}

function Invoke-CompatAiAnalysis {
    param(
        [Parameter(Mandatory = $true)]$Payload,
        [Parameter(Mandatory = $true)]$Deterministic,
        [Parameter(Mandatory = $true)]$Config,
        [string]$ApiKey = '',
        [scriptblock]$HttpPostOverride = $null
    )

    $provider = [string](Get-ObjectProperty -Object $Config -Name 'aiProvider' -Default 'commandcode')
    $baseUrl  = [string](Get-ObjectProperty -Object $Config -Name 'aiBaseUrl' -Default '')
    $model    = [string](Get-ObjectProperty -Object $Config -Name 'aiModel' -Default '')

    $fallbackRisks = New-Object 'System.Collections.Generic.List[string]'
    foreach ($x in @($Deterministic.hardFailures))       { if ($fallbackRisks.Count -lt 6) { $fallbackRisks.Add($x) } }
    foreach ($x in @($Deterministic.structuralWarnings)) { if ($fallbackRisks.Count -lt 6) { $fallbackRisks.Add($x) } }
    foreach ($x in @($Deterministic.softWarnings))       { if ($fallbackRisks.Count -lt 6) { $fallbackRisks.Add($x) } }

    $fallbackRecs = New-Object 'System.Collections.Generic.List[string]'
    if ($Deterministic.verdict -eq 'likely_broken') {
        $fallbackRecs.Add('Wait for a mod update or install any missing dependencies before launching the game.')
    } elseif ($Deterministic.verdict -eq 'caution') {
        $fallbackRecs.Add('Test in a quick mission after installing; you can disable or roll back in one click if issues appear.')
    } else {
        $fallbackRecs.Add('Safe to install or update.')
    }

    if ($provider -eq 'disabled' -or [string]::IsNullOrWhiteSpace($ApiKey) -or [string]::IsNullOrWhiteSpace($baseUrl)) {
        $note = if ($provider -eq 'disabled') { 'AI analysis disabled in Settings — showing local binary scan results.' } else { 'No AI API key configured — showing local binary scan results.' }
        $detReason = [string](Get-ObjectProperty -Object $Deterministic -Name 'verdictReason' -Default '')
        return [pscustomobject]@{
            verdict         = $Deterministic.verdict
            originalVerdict = $Deterministic.verdict
            verdictReason   = $detReason
            confidence      = if ($Deterministic.hardFailures.Count -gt 0) { 'high' } else { 'medium' }
            summary         = $Deterministic.defaultSummary
            risks           = [object[]]@($fallbackRisks.ToArray())
            recommendations = [object[]]@($fallbackRecs.ToArray())
            aiStatus        = 'skipped'
            aiNote          = $note
            modelUsed       = ''
        }
    }

    # Build model attempt list (Command Code GOAT defaults to deepseek/deepseek-v4.1-flash with automatic backup meta/muse-ember-1.1)
    $userChoseModel = -not [string]::IsNullOrWhiteSpace($model)
    if (-not $userChoseModel) {
        $preset = Get-AiProviderDefaults -Provider $provider
        if (-not [string]::IsNullOrWhiteSpace($preset.defaultModel)) {
            $model = $preset.defaultModel
        } elseif ($null -eq $HttpPostOverride) {
            try {
                $avail = @(Get-AiProviderModels -BaseUrl $baseUrl -ApiKey $ApiKey | Where-Object { $_ })
                if ($avail.Count -gt 0) { $model = [string]$avail[0] }
            } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($model)) { $model = 'default' }
    }

    $modelsToTry = New-Object 'System.Collections.Generic.List[string]'
    $modelsToTry.Add($model)
    if ($provider -eq 'commandcode' -and $model -eq 'deepseek/deepseek-v4.1-flash') {
        $modelsToTry.Add('meta/muse-ember-1.1')
    }

    $sysPrompt = @"
You are a Nuclear Option (Unity/BepInEx/Blueprinter) mod compatibility analyst helping a non-technical gamer decide whether a mod or update will work safely with their current game install.
You are given deterministic binary/Harmony/UnityFS/dependency/log scan results plus GitHub release notes, README excerpt, and recent open issues.
Respond ONLY with a single valid JSON object with keys:
- "verdict": one of "likely_compatible", "caution", "likely_broken"
- "confidence": one of "high", "medium", "low"
- "summary": 2-3 clear, plain-English sentences explaining what was found and whether it is safe to use.
- "risks": array of short plain-English strings (empty array if none).
- "recommendations": array of 1-3 short actionable strings.
Rules:
- The manager enforces strict verdict rules based on what actually happened in the game (runtimeHealth) and binary scan results. Respect deterministic.verdict and deterministic.verdictReason; never choose "likely_broken" when there is no hard binary failure or startup crash.
- If runtimeHealth.result is "clean" or "minor" and nothing is missing, the mod ran in the user's game without problems — explain that clearly and do NOT mark it broken based on GitHub issues or old metadata.
- If runtimeHealth.result is "startup_failed", clearly report the startup crash.
- Unity 2022.3 LTS AssetBundles (.nobp / .bundle) are backward-compatible with Nuclear Option's Unity 6000.3 engine and do NOT by themselves indicate breakage.
- Do NOT warn that Blueprinter might be missing if gameEnvironment.blueprinterInstalled is true.
- IMPORTANT: meta.json gameVersion / Blueprinter version is often stale when a mod is updated from GitHub! Always trust runtimeHealth, README, GitHub release notes, and releasePublishedUtc date over meta.json when they disagree.
- Never claim a mod "loaded cleanly with 0 errors" unless runtimeHealth.playerLogChecked is true and runtimeHealth.result is "clean".
"@

    $userJson = ($Payload | ConvertTo-Json -Depth 10 -Compress)
    $lastErr = ''

    foreach ($tryModel in $modelsToTry) {
        $isCommandCodeClaude = ($baseUrl -match 'commandcode\.ai' -and $tryModel -match '^claude-')
        $targetUrl = if ($isCommandCodeClaude) { $baseUrl.TrimEnd('/') + '/messages' } else { $baseUrl.TrimEnd('/') + '/chat/completions' }
        $extraHeaders = @{}
        if ($isCommandCodeClaude) {
            $extraHeaders['anthropic-version'] = '2023-06-01'
            $reqObj = [ordered]@{
                model       = $tryModel
                max_tokens  = 1024
                temperature = 0.2
                system      = $sysPrompt
                messages    = @(
                    @{ role = 'user'; content = $userJson }
                )
            }
        } else {
            $reqObj = [ordered]@{
                model           = $tryModel
                temperature     = 0.2
                response_format = @{ type = 'json_object' }
                messages        = @(
                    @{ role = 'system'; content = $sysPrompt },
                    @{ role = 'user';   content = $userJson }
                )
            }
            if ($tryModel -match 'deepseek.*flash|muse-ember') {
                $reqObj['reasoning_effort'] = 'low'
            }
        }
        $reqBody = ($reqObj | ConvertTo-Json -Depth 10 -Compress)

        try {
            $reqHeaders = @{ Authorization = "Bearer $ApiKey" }
            if ($targetUrl -match 'commandcode\.ai') {
                $reqHeaders['CommandCode-Session-Id'] = [guid]::NewGuid().ToString()
            }
            foreach ($hk in $extraHeaders.Keys) { $reqHeaders[$hk] = $extraHeaders[$hk] }

            $rawResp = if ($null -ne $HttpPostOverride) {
                & $HttpPostOverride $targetUrl $reqHeaders $reqBody
            } else {
                Invoke-OpenAiHttpJson -Url $targetUrl -Method 'POST' -ApiKey $ApiKey -BodyJson $reqBody -ExtraHeaders $extraHeaders -TimeoutMs 30000
            }

            $respObj = $rawResp | ConvertFrom-Json
            $content = ''
            if ($isCommandCodeClaude) {
                $cBlocks = Get-ObjectProperty -Object $respObj -Name 'content'
                if ($null -ne $cBlocks -and @($cBlocks).Count -gt 0) {
                    $firstBlk = @($cBlocks) | Where-Object { (Get-ObjectProperty -Object $_ -Name 'type' -Default '') -eq 'text' } | Select-Object -First 1
                    if ($null -ne $firstBlk) { $content = [string](Get-ObjectProperty -Object $firstBlk -Name 'text' -Default '') }
                }
            } else {
                $choices = Get-ObjectProperty -Object $respObj -Name 'choices'
                if ($null -ne $choices -and @($choices).Count -gt 0) {
                    $firstChoice = @($choices)[0]
                    $msgObj = Get-ObjectProperty -Object $firstChoice -Name 'message'
                    $content = [string](Get-ObjectProperty -Object $msgObj -Name 'content' -Default '')
                }
            }

            # Strip optional markdown code fences around JSON
            $cleanJson = $content.Trim()
            if ($cleanJson -match '(?s)```(?:json)?\s*(\{.*\})\s*```') {
                $cleanJson = $Matches[1].Trim()
            } elseif ($cleanJson -match '(?s)(\{.*\})') {
                $cleanJson = $Matches[1].Trim()
            }

            $aiParsed = $cleanJson | ConvertFrom-Json
            $aiVerdict = [string](Get-ObjectProperty -Object $aiParsed -Name 'verdict' -Default $Deterministic.verdict)
            if ($aiVerdict -notin @('likely_compatible', 'caution', 'likely_broken')) {
                $aiVerdict = $Deterministic.verdict
            }

            # Enforce shared verdict rule (both floor and ceiling)
            $findingsForRule = Get-ObjectProperty -Object $Deterministic -Name 'findingsForVerdict' -Default $null
            $rtForRule       = Get-ObjectProperty -Object $Deterministic -Name 'runtimeHealthForVerdict' -Default $null
            $tModeForRule    = [string](Get-ObjectProperty -Object $Deterministic -Name 'targetMode' -Default 'catalog')
            $verdictReason   = [string](Get-ObjectProperty -Object $Deterministic -Name 'verdictReason' -Default '')
            if ($null -ne $findingsForRule) {
                $finalRes = Resolve-FinalCompatVerdict -Findings $findingsForRule -RuntimeHealth $rtForRule -OriginalVerdict $aiVerdict -TargetMode $tModeForRule
                $finalVerdict = $finalRes.finalVerdict
                $verdictReason = $finalRes.reason
            } else {
                $minRank = Get-VerdictRank -Verdict $Deterministic.minAllowedVerdict
                $maxV    = [string](Get-ObjectProperty -Object $Deterministic -Name 'maxAllowedVerdict' -Default 'likely_broken')
                $maxRank = Get-VerdictRank -Verdict $maxV
                $aiRank  = Get-VerdictRank -Verdict $aiVerdict
                if ($aiRank -lt $minRank) { $finalVerdict = $Deterministic.minAllowedVerdict }
                elseif ($aiRank -gt $maxRank) { $finalVerdict = $maxV }
                else { $finalVerdict = $aiVerdict }
            }

            $aiConf = [string](Get-ObjectProperty -Object $aiParsed -Name 'confidence' -Default 'medium')
            if ($aiConf -notin @('high', 'medium', 'low')) { $aiConf = 'medium' }
            $aiSummary = [string](Get-ObjectProperty -Object $aiParsed -Name 'summary' -Default $Deterministic.defaultSummary)
            $aiRisks = @((Get-ObjectProperty -Object $aiParsed -Name 'risks' -Default @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $aiRecs  = @((Get-ObjectProperty -Object $aiParsed -Name 'recommendations' -Default @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })

            return [pscustomobject]@{
                verdict         = $finalVerdict
                originalVerdict = $aiVerdict
                verdictReason   = $verdictReason
                confidence      = $aiConf
                summary         = $aiSummary
                risks           = [object[]]@($aiRisks)
                recommendations = [object[]]@($aiRecs)
                aiStatus        = 'ok'
                aiNote          = ''
                modelUsed       = $tryModel
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }

    $detReasonErr = [string](Get-ObjectProperty -Object $Deterministic -Name 'verdictReason' -Default '')
    return [pscustomobject]@{
        verdict         = $Deterministic.verdict
        originalVerdict = $Deterministic.verdict
        verdictReason   = $detReasonErr
        confidence      = if ($Deterministic.hardFailures.Count -gt 0) { 'high' } else { 'medium' }
        summary         = $Deterministic.defaultSummary
        risks           = [object[]]@($fallbackRisks.ToArray())
        recommendations = [object[]]@($fallbackRecs.ToArray())
        aiStatus        = 'error'
        aiNote          = "AI summary unavailable ($lastErr) — showing local binary scan results."
        modelUsed       = $model
    }
}

function Get-CompatGameFingerprint {
    param([Parameter(Mandatory = $true)]$GameProfile)
    $gv = [string](Get-ObjectProperty -Object $GameProfile -Name 'gameVersion' -Default '')
    $bh = [string](Get-ObjectProperty -Object $GameProfile -Name 'buildHash' -Default '')
    $ts = [string](Get-ObjectProperty -Object $GameProfile -Name 'gameExeLastWriteUtc' -Default '')
    return "$gv|$bh|$ts"
}

function Get-CompatCachePath {
    param([Parameter(Mandatory = $true)][string]$ToolDataDir)
    return (Join-Path $ToolDataDir 'local\compat_cache.json')
}

function Load-CompatCacheRaw {
    param([Parameter(Mandatory = $true)][string]$ToolDataDir)
    $path = Get-CompatCachePath -ToolDataDir $ToolDataDir
    $res = Read-JsonObjectSafe -Path $path
    $map = @{}
    if ($res.Status -eq 'Damaged') {
        Move-DamagedFile -Path $path -DamagedDir (Join-Path $ToolDataDir 'local\damaged') | Out-Null
        return $map
    }
    $obj = $res.Value
    if ($null -ne $obj) {
        $entries = Get-ObjectProperty -Object $obj -Name 'entries'
        if ($null -ne $entries -and ($entries -is [System.Management.Automation.PSCustomObject] -or $entries -is [System.Collections.IDictionary])) {
            foreach ($p in $entries.PSObject.Properties) {
                $map[$p.Name] = $p.Value
            }
        }
    }
    return $map
}

function Get-CompatLogPath {
    param([Parameter(Mandatory = $true)][string]$ToolDataDir)
    return (Join-Path $ToolDataDir 'local\logs\compat_scans.jsonl')
}

function Write-CompatScanLog {
    param(
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)]$Report,
        [Parameter(Mandatory = $true)][string]$GameFingerprint
    )
    $logsDir = Join-Path $ToolDataDir 'local\logs'
    if (-not (Test-Path -LiteralPath $logsDir)) {
        New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
    }
    $entry = [ordered]@{
        scannedAtUtc    = [string](Get-ObjectProperty -Object $Report -Name 'scannedAtUtc' -Default ([DateTime]::UtcNow.ToString('o')))
        gameFingerprint = $GameFingerprint
        modId           = [string](Get-ObjectProperty -Object $Report -Name 'modId' -Default '')
        displayName     = [string](Get-ObjectProperty -Object $Report -Name 'displayName' -Default '')
        targetMode      = [string](Get-ObjectProperty -Object $Report -Name 'targetMode' -Default '')
        targetVersion   = [string](Get-ObjectProperty -Object $Report -Name 'targetVersion' -Default '')
        verdict         = [string](Get-ObjectProperty -Object $Report -Name 'verdict' -Default '')
        confidence      = [string](Get-ObjectProperty -Object $Report -Name 'confidence' -Default '')
        aiStatus        = [string](Get-ObjectProperty -Object $Report -Name 'aiStatus' -Default '')
        modelUsed       = [string](Get-ObjectProperty -Object $Report -Name 'modelUsed' -Default '')
        summary         = [string](Get-ObjectProperty -Object $Report -Name 'summary' -Default '')
        risks           = [object[]]@(Get-ObjectProperty -Object $Report -Name 'risks' -Default @())
        recommendations = [object[]]@(Get-ObjectProperty -Object $Report -Name 'recommendations' -Default @())
        gameProfile     = (Get-ObjectProperty -Object $Report -Name 'gameProfile' -Default $null)
        findings        = (Get-ObjectProperty -Object $Report -Name 'findings' -Default $null)
    }
    $line = ($entry | ConvertTo-Json -Depth 12 -Compress) + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText((Get-CompatLogPath -ToolDataDir $ToolDataDir), $line, $utf8NoBom)
}

function Save-CompatScanResult {
    param(
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)]$Report,
        [Parameter(Mandatory = $true)][string]$GameFingerprint
    )
    $modId = [string](Get-ObjectProperty -Object $Report -Name 'modId' -Default '')
    if ([string]::IsNullOrWhiteSpace($modId)) { return }
    $mode = [string](Get-ObjectProperty -Object $Report -Name 'targetMode' -Default 'catalog')
    $ver  = [string](Get-ObjectProperty -Object $Report -Name 'targetVersion' -Default '')
    $key = ("$modId|$mode").ToLowerInvariant()

    $localDir = Join-Path $ToolDataDir 'local'
    if (-not (Test-Path -LiteralPath $localDir)) {
        New-Item -ItemType Directory -Path $localDir -Force | Out-Null
    }
    $map = Load-CompatCacheRaw -ToolDataDir $ToolDataDir
    $map[$key] = [ordered]@{
        modId           = $modId
        targetMode      = $mode
        targetVersion   = $ver
        gameFingerprint = $GameFingerprint
        verdict         = [string]$Report.verdict
        originalVerdict = [string](Get-ObjectProperty -Object $Report -Name 'originalVerdict' -Default ([string]$Report.verdict))
        verdictReason   = [string](Get-ObjectProperty -Object $Report -Name 'verdictReason' -Default '')
        scannedAtUtc    = [string]$Report.scannedAtUtc
        report          = $Report
    }
    $out = [ordered]@{
        version = 4
        entries = $map
    }
    Save-JsonFile -Path (Get-CompatCachePath -ToolDataDir $ToolDataDir) -Object $out -Depth 12
}

function Get-ValidCompatCache {
    param(
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)][string]$GameDir,
        [object[]]$InstalledMods = $null,
        [string]$PlayerLogPath = '',
        [nullable[bool]]$GameRunningOverride = $null
    )
    $prof = Get-GameEnvironmentProfile -GameDir $GameDir
    $fp = Get-CompatGameFingerprint -GameProfile $prof
    $path = Get-CompatCachePath -ToolDataDir $ToolDataDir
    $rawObj = Read-JsonFile -Path $path

    # Load runtime health (remembered + current logs) so cached verdicts auto-correct with zero scan/AI calls
    $rtByModId = @{}
    $playerLogChecked = $false
    $playerLogNote = ''
    try {
        $modsList = $InstalledMods
        if ($null -eq $modsList) {
            $cfg = Load-Config
            $inst = Get-InstalledMods -GameDir $GameDir -Config $cfg
            $modsList = @($inst.NommMods) + @($inst.GithubMods) + @($inst.LocalMods)
        }
        $rtRep = Get-RuntimeHealthReport -GameDir $GameDir -InstalledMods @($modsList) -PlayerLogPath $PlayerLogPath -ToolDataDir $ToolDataDir -MonoCecilPath $prof.monoCecilPath -GameProfile $prof -GameRunningOverride $GameRunningOverride
        $rtByModId = $rtRep.byModId
        $playerLogChecked = [bool]$rtRep.playerLogChecked
        $playerLogNote = [string]$rtRep.playerLogNote
    } catch {}

    $valid = [ordered]@{}
    if ($null -ne $rawObj -and [int](Get-ObjectProperty -Object $rawObj -Name 'version' -Default 0) -eq 4) {
        $entries = Get-ObjectProperty -Object $rawObj -Name 'entries'
        if ($null -ne $entries) {
            foreach ($p in $entries.PSObject.Properties) {
                $val = $p.Value
                $entryFp = [string](Get-ObjectProperty -Object $val -Name 'gameFingerprint' -Default '')
                if ($entryFp -ne $fp) { continue }

                $eModId = [string](Get-ObjectProperty -Object $val -Name 'modId' -Default '')
                $eMode  = [string](Get-ObjectProperty -Object $val -Name 'targetMode' -Default 'catalog')
                $eVer   = [string](Get-ObjectProperty -Object $val -Name 'targetVersion' -Default '')
                $eScan  = [string](Get-ObjectProperty -Object $val -Name 'scannedAtUtc' -Default '')
                $rep    = Get-ObjectProperty -Object $val -Name 'report' -Default $null

                $savedOrig = [string](Get-ObjectProperty -Object $val -Name 'originalVerdict' -Default '')
                if ([string]::IsNullOrWhiteSpace($savedOrig) -and $null -ne $rep) {
                    $savedOrig = [string](Get-ObjectProperty -Object $rep -Name 'originalVerdict' -Default '')
                }
                if ([string]::IsNullOrWhiteSpace($savedOrig)) {
                    $savedOrig = [string](Get-ObjectProperty -Object $val -Name 'verdict' -Default 'likely_compatible')
                }

                $rtHealth = $null
                if ($eMode -eq 'installed' -and -not [string]::IsNullOrWhiteSpace($eModId)) {
                    foreach ($rk in $rtByModId.Keys) {
                        if ($rk -ieq $eModId) { $rtHealth = $rtByModId[$rk]; break }
                    }
                }

                $findings = if ($null -ne $rep) { Get-ObjectProperty -Object $rep -Name 'findings' -Default $null } else { $null }
                $resolved = Resolve-FinalCompatVerdict -Findings $findings -RuntimeHealth $rtHealth -OriginalVerdict $savedOrig -TargetMode $eMode
                $contradicts = ($resolved.finalVerdict -ne $resolved.originalVerdict)

                $repOut = $null
                if ($null -ne $rep) {
                    $repOut = [ordered]@{}
                    foreach ($rp in $rep.PSObject.Properties) {
                        $repOut[$rp.Name] = $rp.Value
                    }
                    $repOut['originalVerdict']          = $resolved.originalVerdict
                    $repOut['verdict']                  = $resolved.finalVerdict
                    $repOut['verdictReason']            = $resolved.reason
                    $repOut['summaryContradictsVerdict'] = [bool]$contradicts
                    if ($eMode -eq 'installed') {
                        $repOut['runtimeHealth'] = $rtHealth
                    }
                }

                $valid[$p.Name] = [ordered]@{
                    modId                    = $eModId
                    targetMode               = $eMode
                    targetVersion            = $eVer
                    gameFingerprint          = $entryFp
                    originalVerdict          = $resolved.originalVerdict
                    verdict                  = $resolved.finalVerdict
                    verdictReason            = $resolved.reason
                    summaryContradictsVerdict = [bool]$contradicts
                    scannedAtUtc             = $eScan
                    report                   = $repOut
                }
            }
        }
    }
    return [pscustomobject]@{
        gameFingerprint  = $fp
        playerLogChecked = $playerLogChecked
        playerLogNote    = $playerLogNote
        entries          = $valid
    }
}

function Invoke-ModCompatibilityScan {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)][hashtable]$Request,
        [scriptblock]$OnProgress = $null,
        [string]$PlayerLogPath = '',
        [nullable[bool]]$GameRunningOverride = $null
    )

    $emit = {
        param([string]$Stage, [string]$Message, [int]$Percent)
        if ($null -ne $OnProgress) {
            & $OnProgress $Stage $Message $Percent
        }
    }

    $targetMode = if ($Request.ContainsKey('targetMode') -and -not [string]::IsNullOrWhiteSpace([string]$Request['targetMode'])) { [string]$Request['targetMode'] } else { 'catalog' }
    $modId      = if ($Request.ContainsKey('modId')) { [string]$Request['modId'] } else { '' }
    $displayName = if ($Request.ContainsKey('displayName') -and $Request['displayName']) { [string]$Request['displayName'] } else { $modId }
    $repo       = if ($Request.ContainsKey('repo')) { [string]$Request['repo'] } else { '' }
    $downloadUrl = if ($Request.ContainsKey('downloadUrl')) { [string]$Request['downloadUrl'] } else { '' }
    $targetVersion = if ($Request.ContainsKey('targetVersion')) { [string]$Request['targetVersion'] } else { '' }

    & $emit 'env' 'Reading live Nuclear Option environment...' 10
    $cfg = Load-Config
    $state = Load-State
    $ghToken = Get-GitHubToken
    $aiKey = Get-AiApiKey
    $gameProfile = Get-GameEnvironmentProfile -GameDir $GameDir
    $installedScan = Get-InstalledMods -GameDir $GameDir -Config $cfg
    $allInstalled = @($installedScan.NommMods) + @($installedScan.GithubMods) + @($installedScan.LocalMods)
    $rtReport = Get-RuntimeHealthReport -GameDir $GameDir -InstalledMods $allInstalled -PlayerLogPath $PlayerLogPath -ToolDataDir $ToolDataDir -MonoCecilPath $gameProfile.monoCecilPath -GameProfile $gameProfile -GameRunningOverride $GameRunningOverride
    $modLogHealth = $null
    if (-not [string]::IsNullOrWhiteSpace($modId)) {
        foreach ($rk in $rtReport.byModId.Keys) {
            if ($rk -ieq $modId) { $modLogHealth = $rtReport.byModId[$rk]; break }
        }
    }

    # Locate installed folder if scanning installed mode
    $scanDir = ''
    $tempScanRoot = ''
    $isCustomBuild = ($Request.ContainsKey('isCustomBuild') -and [bool]$Request['isCustomBuild'])
    $hasVersionMismatch = ($Request.ContainsKey('hasVersionMismatch') -and [bool]$Request['hasVersionMismatch'])
    try {
        if ($targetMode -eq 'installed') {
            $instMod = $allInstalled | Where-Object { $_.Id -eq $modId } | Select-Object -First 1
            if ($null -eq $instMod -or [string]::IsNullOrWhiteSpace($instMod.FolderPath) -or -not (Test-Path -LiteralPath $instMod.FolderPath)) {
                throw "Installed mod folder not found for '$modId'."
            }
            $scanDir = $instMod.FolderPath
            if ([bool](Get-ObjectProperty -Object $instMod -Name 'IsCustomBuild' -Default $false)) { $isCustomBuild = $true }
            if ([bool](Get-ObjectProperty -Object $instMod -Name 'HasVersionMismatch' -Default $false)) { $hasVersionMismatch = $true }
            if ([string]::IsNullOrWhiteSpace($repo)) {
                $ghOwner = [string](Get-ObjectProperty -Object $instMod -Name 'GitHubOwner' -Default '')
                $ghRepo  = [string](Get-ObjectProperty -Object $instMod -Name 'GitHubRepoName' -Default '')
                if (-not [string]::IsNullOrWhiteSpace($ghOwner) -and -not [string]::IsNullOrWhiteSpace($ghRepo)) {
                    $repo = "$ghOwner/$ghRepo"
                } else {
                    $repo = [string](Get-ObjectProperty -Object $instMod -Name 'Repo' -Default '')
                }
            }
            if ([string]::IsNullOrWhiteSpace($targetVersion)) {
                $targetVersion = [string](Get-ObjectProperty -Object $instMod -Name 'Version' -Default '')
                if ([string]::IsNullOrWhiteSpace($targetVersion)) {
                    $targetVersion = [string](Get-ObjectProperty -Object $instMod -Name 'InstalledVersion' -Default '')
                }
            }
        } else {
            if ([string]::IsNullOrWhiteSpace($downloadUrl)) {
                throw "No download URL available to scan '$displayName'."
            }
            & $emit 'download' "Downloading $displayName package to temporary folder..." 25
            $scanTmpBase = Join-Path $ToolDataDir 'local\scan-tmp'
            if (-not (Test-Path -LiteralPath $scanTmpBase)) {
                New-Item -ItemType Directory -Path $scanTmpBase -Force | Out-Null
            }
            $tempScanRoot = Join-Path $scanTmpBase ([guid]::NewGuid().ToString('N'))
            $extractDir = Join-Path $tempScanRoot 'extracted'
            New-Item -ItemType Directory -Path $extractDir -Force | Out-Null

            $urlName = 'mod_asset.zip'
            try {
                $uPath = ([System.Uri]$downloadUrl).AbsolutePath
                $leaf = [System.IO.Path]::GetFileName($uPath)
                if (-not [string]::IsNullOrWhiteSpace($leaf)) { $urlName = Get-SafeFileName -Name $leaf }
            } catch {}
            $dlPath = Join-Path $tempScanRoot $urlName
            Invoke-DownloadFile -Url $downloadUrl -DestinationPath $dlPath | Out-Null

            if ([System.IO.Path]::GetExtension($dlPath).ToLowerInvariant() -eq '.zip') {
                [System.IO.Compression.ZipFile]::ExtractToDirectory($dlPath, $extractDir)
            } else {
                Copy-Item -LiteralPath $dlPath -Destination (Join-Path $extractDir $urlName) -Force
            }
            $scanDir = $extractDir
        }

        & $emit 'index' 'Indexing live game assemblies & Harmony patches...' 45
        $liveIndex = Get-LiveAssemblyIndex -GameDir $GameDir -MonoCecilPath $gameProfile.monoCecilPath -InstalledMods $allInstalled

        & $emit 'binary' 'Inspecting mod DLLs, IL reflection, UnityFS bundles & conflicts...' 65
        $reqGameVer = if ($Request.ContainsKey('gameVersion')) { [string]$Request['gameVersion'] } else { '' }
        $reqDeps    = if ($Request.ContainsKey('dependencies')) { @($Request['dependencies']) } else { @() }
        $reqExtends = if ($Request.ContainsKey('extends')) { @($Request['extends']) } else { @() }
        $reqIncomp  = if ($Request.ContainsKey('incompatibilities')) { @($Request['incompatibilities']) } else { @() }
        $bpTargetVer = ''

        # Read local meta.json when scanning an installed mod so gameVersion & Blueprinter extends version are never missing
        $localMetaPath = if (Test-Path -LiteralPath $scanDir -PathType Container) { Join-Path $scanDir 'meta.json' } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($localMetaPath) -and (Test-Path -LiteralPath $localMetaPath)) {
            try {
                $lm = Read-JsonFile -Path $localMetaPath
                $art = Get-ObjectProperty -Object $lm -Name 'artifact' -Default $null
                if ($null -ne $art) {
                    if ([string]::IsNullOrWhiteSpace($reqGameVer)) {
                        $reqGameVer = [string](Get-ObjectProperty -Object $art -Name 'gameVersion' -Default '')
                    }
                    $extObj = Get-ObjectProperty -Object $art -Name 'extends' -Default $null
                    if ($null -ne $extObj) {
                        $extId = [string](Get-ObjectProperty -Object $extObj -Name 'id' -Default '')
                        $extVer = [string](Get-ObjectProperty -Object $extObj -Name 'version' -Default '')
                        if (-not [string]::IsNullOrWhiteSpace($extId) -and @($reqExtends).Count -eq 0) { $reqExtends = @($extId) }
                        if ($extId -eq 'com.nikkorap.blueprinter' -and -not [string]::IsNullOrWhiteSpace($extVer)) { $bpTargetVer = $extVer }
                    }
                    if (@($reqDeps).Count -eq 0) {
                        $artDeps = Get-ObjectProperty -Object $art -Name 'dependencies' -Default $null
                        if ($null -ne $artDeps) { $reqDeps = @($artDeps) }
                    }
                    if (@($reqIncomp).Count -eq 0) {
                        $artInc = Get-ObjectProperty -Object $art -Name 'incompatibilities' -Default $null
                        if ($null -ne $artInc) { $reqIncomp = @($artInc) }
                    }
                }
            } catch {}
        }

        $skipGitHubSignals = ($targetMode -eq 'installed' -and ($isCustomBuild -or $hasVersionMismatch))
        $modMeta = @{
            id                       = $modId
            repo                     = $repo
            gameVersion              = $reqGameVer
            blueprinterTargetVersion = $bpTargetVer
            dependencies             = $reqDeps
            extends                  = $reqExtends
            incompatibilities        = $reqIncomp
            skipGitHubSignals        = [bool]$skipGitHubSignals
        }
        $binScan = Invoke-ModBinaryScan -ScanDir $scanDir -GameProfile $gameProfile -LiveIndex $liveIndex -ModMeta $modMeta -InstalledMods $allInstalled

        if ($skipGitHubSignals) {
            & $emit 'github' 'Skipping official GitHub lookup (custom build / version mismatch)...' 80
            $ghSignals = [pscustomobject]@{
                releaseTag          = ''
                releasePublishedUtc = ''
                releasePredatesGame = $false
                releaseNotes        = ''
                openIssues          = [object[]]@()
                readmeExcerpt       = ''
            }
        } else {
            & $emit 'github' 'Checking GitHub release notes & open issues...' 80
            $ghSignals = Get-ModGitHubSignals -Repo $repo -State $state -Token $ghToken -GameExeLastWriteUtc $gameProfile.gameExeLastWriteUtc
            Save-State -State $state
        }

        $det = Resolve-DeterministicCompatVerdict -BinaryScan $binScan -LogHealth $modLogHealth -GitHubSignals $ghSignals -GameProfile $gameProfile -ModMeta $modMeta -TargetMode $targetMode

        & $emit 'ai' 'Generating compatibility summary...' 90
        $bpMod = $allInstalled | Where-Object { $_.Id -eq 'com.nikkorap.blueprinter' -and (Test-ModIsEnabled $_) } | Select-Object -First 1
        $aiPayload = [ordered]@{
            mod                 = [ordered]@{
                id                 = $modId
                displayName        = $displayName
                repo               = if ($skipGitHubSignals) { '' } else { $repo }
                targetMode         = $targetMode
                targetVersion      = $targetVersion
                gameVersion        = $modMeta.gameVersion
                isCustomBuild      = [bool]$isCustomBuild
                hasVersionMismatch = [bool]$hasVersionMismatch
            }
            gameEnvironment     = [ordered]@{
                gameVersion          = $gameProfile.gameVersion
                unityVersion         = $gameProfile.unityVersion
                bepInExVersion       = $gameProfile.bepInExVersion
                gameExeLastWriteUtc  = $gameProfile.gameExeLastWriteUtc
                blueprinterInstalled = ($null -ne $bpMod)
                blueprinterVersion   = if ($null -ne $bpMod) {
                    $bv = [string](Get-ObjectProperty -Object $bpMod -Name 'Version' -Default '')
                    if ([string]::IsNullOrWhiteSpace($bv)) { [string](Get-ObjectProperty -Object $bpMod -Name 'InstalledVersion' -Default '') } else { $bv }
                } else { '' }
            }
            runtimeHealth       = if ($targetMode -eq 'installed') { $modLogHealth } else { $null }
            deterministic       = [ordered]@{
                verdict                       = $det.verdict
                verdictReason                 = $det.verdictReason
                minAllowedVerdict             = $det.minAllowedVerdict
                maxAllowedVerdict             = $det.maxAllowedVerdict
                missingCodeInStartupOrHarmony = [bool]$det.missingCodeInStartupOrHarmony
                hardFailures                  = [object[]]@($det.hardFailures)
                structuralWarnings            = [object[]]@($det.structuralWarnings)
                softWarnings                  = [object[]]@($det.softWarnings)
                infoNotes                     = [object[]]@($det.infoNotes)
                historicalLogErrors           = [object[]]@($det.historicalLogErrors)
            }
            binarySummary       = [ordered]@{
                monoCecilUsed             = $binScan.monoCecilUsed
                cecilNote                 = $binScan.cecilNote
                dllCount                  = $binScan.dllCount
                unityBundles              = [object[]]@($binScan.unityBundles)
                unresolvedReflectionCount = $binScan.unresolvedReflectionCount
            }
            github              = [ordered]@{
                skippedForCustomBuild = [bool]$skipGitHubSignals
                releaseTag            = $ghSignals.releaseTag
                releasePublishedUtc   = $ghSignals.releasePublishedUtc
                releasePredatesGame   = $ghSignals.releasePredatesGame
                releaseNotes          = $ghSignals.releaseNotes
                openIssues            = [object[]]@($ghSignals.openIssues)
                readmeExcerpt         = $ghSignals.readmeExcerpt
            }
        }

        $aiResult = Invoke-CompatAiAnalysis -Payload $aiPayload -Deterministic $det -Config $cfg -ApiKey $aiKey
        & $emit 'done' 'Compatibility scan complete.' 100

        $finalOrig = [string](Get-ObjectProperty -Object $aiResult -Name 'originalVerdict' -Default $aiResult.verdict)
        $finalReason = [string](Get-ObjectProperty -Object $aiResult -Name 'verdictReason' -Default $det.verdictReason)
        $contradicts = ($aiResult.verdict -ne $finalOrig)

        $finalReport = [pscustomobject]@{
            modId                    = $modId
            displayName              = $displayName
            targetMode               = $targetMode
            targetVersion            = $targetVersion
            scannedAtUtc             = [DateTime]::UtcNow.ToString('o')
            originalVerdict          = $finalOrig
            verdict                  = $aiResult.verdict
            verdictReason            = $finalReason
            summaryContradictsVerdict = [bool]$contradicts
            runtimeHealth            = if ($targetMode -eq 'installed') { $modLogHealth } else { $null }
            confidence               = $aiResult.confidence
            summary                  = $aiResult.summary
            risks                    = [object[]]@($aiResult.risks)
            recommendations          = [object[]]@($aiResult.recommendations)
            aiStatus                 = $aiResult.aiStatus
            aiNote                   = $aiResult.aiNote
            modelUsed                = $aiResult.modelUsed
            gameProfile              = [pscustomobject]@{
                gameVersion    = $gameProfile.gameVersion
                unityVersion   = $gameProfile.unityVersion
                bepInExVersion = $gameProfile.bepInExVersion
                hasMonoCecil   = $gameProfile.hasMonoCecil
            }
            findings                 = [pscustomobject]@{
                hardFailures                  = [object[]]@($det.hardFailures)
                structuralWarnings            = [object[]]@($det.structuralWarnings)
                softWarnings                  = [object[]]@($det.softWarnings)
                infoNotes                     = [object[]]@($det.infoNotes)
                historicalLogErrors           = [object[]]@($det.historicalLogErrors)
                missingTypes                  = [object[]]@($det.missingTypes)
                missingMembers                = [object[]]@($det.missingMembers)
                brokenHarmonyPatches          = [object[]]@($det.brokenHarmonyPatches)
                missingDependencies           = [object[]]@($det.missingDependencies)
                incompatibilities             = [object[]]@($det.incompatibilities)
                missingCodeInStartupOrHarmony = [bool]$det.missingCodeInStartupOrHarmony
                dllCount                      = $binScan.dllCount
                monoCecilUsed                 = $binScan.monoCecilUsed
                cecilNote                     = $binScan.cecilNote
                unityBundles                  = [object[]]@($binScan.unityBundles)
                unresolvedReflectionCount     = $binScan.unresolvedReflectionCount
                openIssuesCount               = @($ghSignals.openIssues).Count
                openIssues                    = [object[]]@($ghSignals.openIssues)
            }
        }
        try {
            $fp = Get-CompatGameFingerprint -GameProfile $gameProfile
            Save-CompatScanResult -ToolDataDir $ToolDataDir -Report $finalReport -GameFingerprint $fp
            Write-CompatScanLog -ToolDataDir $ToolDataDir -Report $finalReport -GameFingerprint $fp
        } catch {}
        return $finalReport
    } finally {
        if (-not [string]::IsNullOrWhiteSpace($tempScanRoot) -and (Test-Path -LiteralPath $tempScanRoot)) {
            Remove-Item -LiteralPath $tempScanRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
