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

function Read-TextFileShared {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxBytes = 2097152
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $fs = $null
    $sr = $null
    try {
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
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

function Get-InstalledModLogHealth {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [object[]]$InstalledMods = @()
    )

    $result = @{}
    $logPath = Join-Path $GameDir 'BepInEx\LogOutput.log'
    $raw = Read-TextFileShared -Path $logPath -MaxBytes 2097152
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $result
    }

    # Build lookup tokens per installed mod (id, last dot-segment, display name, DLL stems)
    $modMatchers = New-Object 'System.Collections.Generic.List[object]'
    foreach ($m in @($InstalledMods | Where-Object { $_ })) {
        $id = [string](Get-ObjectProperty -Object $m -Name 'Id' -Default '')
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        $tokens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $null = $tokens.Add($id)
        if ($id.Contains('.')) {
            $tail = $id.Split('.')[-1]
            if ($tail.Length -ge 3) { $null = $tokens.Add($tail) }
        }
        $disp = [string](Get-ObjectProperty -Object $m -Name 'DisplayName' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($disp) -and $disp.Length -ge 3) {
            $null = $tokens.Add($disp)
        }
        $folder = [string](Get-ObjectProperty -Object $m -Name 'FolderPath' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($folder) -and (Test-Path -LiteralPath $folder)) {
            $dlls = @(Get-ChildItem -LiteralPath $folder -Filter '*.dll' -File -ErrorAction SilentlyContinue)
            foreach ($d in $dlls) {
                if ($d.BaseName.Length -ge 3) { $null = $tokens.Add($d.BaseName) }
            }
        }
        $modMatchers.Add([pscustomobject]@{
            Id     = $id
            Tokens = @($tokens)
        })
    }

    $lines = $raw -split "`r?`n"
    $criticalPattern = '(TypeLoadException|MissingMethodException|MissingFieldException|MissingMemberException|HarmonyException|Could not load|FileNotFoundException|MethodAccessException|FieldAccessException)'

    # Pre-compute normalized (alphanumeric-only) tokens for fuzzy matching BepInEx & Blueprinter load lines
    $normMatchers = New-Object 'System.Collections.Generic.List[object]'
    foreach ($matcher in $modMatchers) {
        $nToks = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($tok in $matcher.Tokens) {
            $nt = ($tok -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
            if ($nt.Length -ge 4) { $null = $nToks.Add($nt) }
            # Also add individual meaningful words (len >= 5) from DisplayName/ID
            foreach ($w in ($tok -split '[^A-Za-z0-9]+')) {
                if ($w.Length -ge 5 -and $w -notin @('plugin', 'addon', 'nuclear', 'option', 'super', 'custom')) {
                    $null = $nToks.Add($w.ToLowerInvariant())
                }
            }
        }
        $normMatchers.Add([pscustomobject]@{ Id = $matcher.Id; Tokens = $matcher.Tokens; NormTokens = @($nToks) })
    }

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }

        $isLoadLine = ($line -match '^\[Info\s*:\s*BepInEx\]\s+Loading\s+\[([^\]]+)\]') -or
                      ($line -match '^\[Info\s*:\s*Blueprinter\]\s+\[(?:BundleRegistry|BundleCache)\]\s+(?:Loaded|Cache hit)\s+(.+)$')
        $isErrorLine = $line -match '^\[(?:Error|Fatal)\s*:\s*([^\]]+)\]'
        $isCritical  = $line -match $criticalPattern
        if (-not $isLoadLine -and -not $isErrorLine -and -not $isCritical) { continue }

        if ($isLoadLine) {
            $loadedName = $Matches[1].Trim()
            $loadedNorm = ($loadedName -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
            foreach ($matcher in $normMatchers) {
                $hit = $false
                foreach ($tok in $matcher.Tokens) {
                    if ($tok.Length -ge 4 -and $loadedName.IndexOf($tok, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        $hit = $true; break
                    }
                }
                if (-not $hit) {
                    foreach ($nt in $matcher.NormTokens) {
                        if ($loadedNorm.Contains($nt)) { $hit = $true; break }
                    }
                }
                if ($hit) {
                    if (-not $result.ContainsKey($matcher.Id)) {
                        $result[$matcher.Id] = [ordered]@{
                            modId            = $matcher.Id
                            loadedInLog      = $true
                            hasRuntimeErrors = $false
                            errorCount       = 0
                            criticalCount    = 0
                            snippets         = (New-Object 'System.Collections.Generic.List[string]')
                        }
                    } else {
                        $result[$matcher.Id].loadedInLog = $true
                    }
                }
            }
            continue
        }

        # Include 1-2 following stack-trace lines for context
        $block = $line
        for ($j = 1; $j -le 2; $j++) {
            if (($i + $j) -lt $lines.Count -and $lines[$i + $j] -match '^\s+(at |--->|System\.)') {
                $block += "`n" + $lines[$i + $j]
            } else {
                break
            }
        }

        $sourceTag = ''
        if ($isErrorLine) {
            $sourceTag = $Matches[1].Trim()
        }

        foreach ($matcher in $modMatchers) {
            $matched = $false
            foreach ($tok in $matcher.Tokens) {
                if ($sourceTag -eq $tok) {
                    $matched = $true
                    break
                }
                if ($tok.Length -ge 4 -and $block.IndexOf($tok, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $matched = $true
                    break
                }
            }
            if ($matched) {
                if (-not $result.ContainsKey($matcher.Id)) {
                    $result[$matcher.Id] = [ordered]@{
                        modId            = $matcher.Id
                        loadedInLog      = $false
                        hasRuntimeErrors = $true
                        errorCount       = 0
                        criticalCount    = 0
                        snippets         = (New-Object 'System.Collections.Generic.List[string]')
                    }
                }
                $entry = $result[$matcher.Id]
                $entry.hasRuntimeErrors = $true
                $entry.errorCount++
                if ($isCritical) { $entry.criticalCount++ }
                $snippet = $block.Trim()
                if ($snippet.Length -gt 260) { $snippet = $snippet.Substring(0, 260) + '...' }
                if ($entry.snippets.Count -lt 5 -and -not $entry.snippets.Contains($snippet)) {
                    $entry.snippets.Add($snippet)
                }
            }
        }
    }

    # Convert snippet Lists to plain arrays for clean PS 5.1 JSON serialization
    $final = @{}
    foreach ($k in $result.Keys) {
        $e = $result[$k]
        $final[$k] = [pscustomobject]@{
            modId            = $e.modId
            loadedInLog      = [bool]($e.loadedInLog)
            hasRuntimeErrors = [bool]$e.hasRuntimeErrors
            errorCount       = [int]$e.errorCount
            criticalCount    = [int]$e.criticalCount
            snippets         = @($e.snippets.ToArray())
        }
    }
    return $final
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
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)
    $ms = New-Object System.IO.MemoryStream(,$bytes)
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

                # 3a. TypeReferences against indexed game/plugin assemblies
                foreach ($tr in $mainMod.GetTypeReferences()) {
                    $scopeName = if ($null -ne $tr.Scope) { $tr.Scope.Name } else { '' }
                    if ($scopeName -and $indexedAsmSet.Contains($scopeName)) {
                        if (-not $LiveIndex.types.Contains($tr.FullName)) {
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
                                $item = "$dllName -> missing method $($dt.FullName)::$($mr.Name)()"
                                if (-not $missingMembers.Contains($item)) { $missingMembers.Add($item) }
                            }
                        } elseif ($mr -is [Mono.Cecil.FieldReference]) {
                            if (-not (Test-MemberInLiveIndex -LiveIndex $LiveIndex -TypeFullName $dt.FullName -MemberKind 'F' -MemberName $mr.Name)) {
                                $item = "$dllName -> missing field $($dt.FullName)::$($mr.Name)"
                                if (-not $missingMembers.Contains($item)) { $missingMembers.Add($item) }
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
        missingDependencies       = @($missingDependencies.ToArray())
        incompatibilities         = @($incompatibilities.ToArray())
        harmonyOverlaps           = @($harmonyOverlaps.ToArray())
        sameAuthorHarmonyOverlaps = @($sameAuthorHarmonyOverlaps.ToArray())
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

    foreach ($x in @($BinaryScan.missingTypes))         { if ($x) { $hardFailures.Add($x) } }
    foreach ($x in @($BinaryScan.missingMembers))       { if ($x) { $hardFailures.Add($x) } }
    foreach ($x in @($BinaryScan.brokenHarmonyPatches)) { if ($x) { $hardFailures.Add($x) } }
    foreach ($x in @($BinaryScan.missingDependencies))  { if ($x) { $hardFailures.Add($x) } }
    foreach ($x in @($BinaryScan.incompatibilities))    { if ($x) { $hardFailures.Add($x) } }

    # LogOutput.log errors: hard failure ONLY when scanning the currently installed files; historical context for pending updates
    if ($null -ne $LogHealth -and $LogHealth.hasRuntimeErrors) {
        $snips = @($LogHealth.snippets | Where-Object { $_ })
        if ($TargetMode -eq 'installed') {
            if ($LogHealth.criticalCount -gt 0) {
                $hardFailures.Add("Last game launch logged $($LogHealth.criticalCount) critical exception(s) for this mod: $($snips | Select-Object -First 1)")
            } else {
                $structuralWarnings.Add("Last game launch logged $($LogHealth.errorCount) error(s) for this mod: $($snips | Select-Object -First 1)")
            }
        } else {
            foreach ($s in $snips) { $historicalLogErrors.Add($s) }
        }
    }

    # Structural warnings (floor at caution — unless mod is already installed and loaded cleanly with 0 errors in LogOutput.log)
    $loadedCleanly = ($TargetMode -eq 'installed' -and $null -ne $LogHealth -and [bool](Get-ObjectProperty -Object $LogHealth -Name 'loadedInLog' -Default $false) -and -not $LogHealth.hasRuntimeErrors)
    if ($loadedCleanly) {
        $infoNotes.Add('Verified loaded cleanly with 0 errors in your last BepInEx\LogOutput.log session.')
    }
    foreach ($x in @($BinaryScan.unityMismatches))          { if ($x) { $structuralWarnings.Add($x) } }
    foreach ($x in @($BinaryScan.missingReflectionTargets)) { if ($x) { $structuralWarnings.Add($x) } }
    foreach ($x in @($BinaryScan.transpilers)) {
        if ($x) {
            if ($loadedCleanly) { $infoNotes.Add("Uses IL HarmonyTranspiler (loaded cleanly in last session): $x") }
            else { $softWarnings.Add("Uses IL HarmonyTranspiler (may need re-testing after future game patches): $x") }
        }
    }
    foreach ($x in @($BinaryScan.harmonyOverlaps)) {
        if ($x) {
            if ($loadedCleanly) { $infoNotes.Add("$x (loaded cleanly together in last session)") }
            else { $structuralWarnings.Add($x) }
        }
    }
    $sameAuth = Get-ObjectProperty -Object $BinaryScan -Name 'sameAuthorHarmonyOverlaps' -Default @()
    foreach ($x in @($sameAuth))                            { if ($x) { $infoNotes.Add($x) } }

    # Soft contextual signals (AI weighs these alongside README, GitHub release notes, release date & open issues)
    # Note: meta.json gameVersion/Blueprinter version can be stale after GitHub updates, so NEVER hard-lock them to caution!
    $modGameVer = if ($ModMeta.ContainsKey('gameVersion') -and $ModMeta['gameVersion']) { [string]$ModMeta['gameVersion'] } else { '' }
    $liveGameVer = [string]$GameProfile.gameVersion
    $mLive = [regex]::Match($liveGameVer, '^([0-9]+)\.([0-9]+)')
    $mMod  = [regex]::Match($modGameVer, '^([0-9]+)\.([0-9]+)')
    if ($mLive.Success -and $mMod.Success -and -not $loadedCleanly) {
        $cmp = Compare-ModVersion -VersionA $modGameVer -VersionB $liveGameVer
        if ($cmp -lt 0) {
            $softWarnings.Add("meta.json lists Nuclear Option $modGameVer while your game is $liveGameVer (note: meta.json can be stale after GitHub updates — verify against README and release notes).")
        }
    }
    $bpTargetVer = if ($ModMeta.ContainsKey('blueprinterTargetVersion') -and $ModMeta['blueprinterTargetVersion']) { [string]$ModMeta['blueprinterTargetVersion'] } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($bpTargetVer) -and -not $loadedCleanly) {
        if ((Compare-ModVersion -VersionA $bpTargetVer -VersionB '2.2.0') -lt 0) {
            $softWarnings.Add("meta.json lists Blueprinter $bpTargetVer (Nuclear Option 0.35 uses Blueprinter 2.2.0+; verify against README/release notes in case meta.json is stale).")
        }
    }
    if ($null -ne $GitHubSignals -and $GitHubSignals.releasePredatesGame -and -not $loadedCleanly) {
        $softWarnings.Add("Latest GitHub release ($($GitHubSignals.releasePublishedUtc)) predates your current NuclearOption.exe update ($($GameProfile.gameExeLastWriteUtc)).")
    }

    $minAllowed = 'likely_compatible'
    $verdict = 'likely_compatible'
    if ($hardFailures.Count -gt 0) {
        $minAllowed = 'likely_broken'
        $verdict = 'likely_broken'
    } elseif ($structuralWarnings.Count -gt 0) {
        $minAllowed = 'caution'
        $verdict = 'caution'
    } elseif ($softWarnings.Count -gt 0) {
        $minAllowed = 'likely_compatible'
        $verdict = 'caution'
    }

    $summary = switch ($verdict) {
        'likely_broken'     { "Found $($hardFailures.Count) critical compatibility issue(s) against your current Nuclear Option install. Installing or running this version is likely to fail or crash." }
        'caution'           {
            if ($structuralWarnings.Count -gt 0) {
                "No missing game methods detected, but found $($structuralWarnings.Count) structural risk(s) (such as Unity bundle version mismatch, Harmony transpiler, or mod patch overlap). Back up before using."
            } else {
                "Binary checks passed cleanly, though the mod metadata or release date is older than your current game update."
            }
        }
        'likely_compatible' { "All binary, Harmony, Unity bundle, and dependency checks passed against your current Nuclear Option install." }
    }

    return [pscustomobject]@{
        verdict             = $verdict
        minAllowedVerdict   = $minAllowed
        hardFailures        = [object[]]@($hardFailures.ToArray())
        structuralWarnings  = [object[]]@($structuralWarnings.ToArray())
        softWarnings        = [object[]]@($softWarnings.ToArray())
        infoNotes           = [object[]]@($infoNotes.ToArray())
        historicalLogErrors = [object[]]@($historicalLogErrors.ToArray())
        defaultSummary      = $summary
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
        return [pscustomobject]@{
            verdict         = $Deterministic.verdict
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
- Never contradict hard binary failures (missing game types/methods, broken Harmony patches, missing required dependencies).
- If GitHub issues or release notes report breakage on the user's current game version, elevate verdict to "caution" or "likely_broken".
- Unity 2022.3 LTS AssetBundles (.nobp / .bundle) are backward-compatible with Nuclear Option's Unity 6000.3 engine and do NOT by themselves indicate breakage.
- Do NOT warn that Blueprinter might be missing if gameEnvironment.blueprinterInstalled is true.
- IMPORTANT: meta.json gameVersion / Blueprinter version is often stale when a mod is updated from GitHub! Always trust the README, GitHub release notes, and releasePublishedUtc date over meta.json when they disagree.
  * If README or release notes explicitly state support for the user's game version (e.g. 0.35) OR the mod loaded cleanly in LogOutput.log with 0 errors and has zero hard/structural failures, return "likely_compatible".
  * If the mod targets an older minor game version (e.g. 0.34.x), its GitHub release predates NuclearOption.exe, neither README nor release notes mention support for the current game version (0.35), AND it has NOT loaded cleanly in LogOutput.log, return "caution" (or "likely_broken" if issues confirm breakage).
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

            # Enforce severity floor: Final = max(minAllowedVerdict, aiVerdict)
            $minRank = Get-VerdictRank -Verdict $Deterministic.minAllowedVerdict
            $aiRank  = Get-VerdictRank -Verdict $aiVerdict
            $finalVerdict = if ($aiRank -lt $minRank) { $Deterministic.minAllowedVerdict } else { $aiVerdict }

            $aiConf = [string](Get-ObjectProperty -Object $aiParsed -Name 'confidence' -Default 'medium')
            if ($aiConf -notin @('high', 'medium', 'low')) { $aiConf = 'medium' }
            $aiSummary = [string](Get-ObjectProperty -Object $aiParsed -Name 'summary' -Default $Deterministic.defaultSummary)
            $aiRisks = @((Get-ObjectProperty -Object $aiParsed -Name 'risks' -Default @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $aiRecs  = @((Get-ObjectProperty -Object $aiParsed -Name 'recommendations' -Default @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })

            return [pscustomobject]@{
                verdict         = $finalVerdict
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

    return [pscustomobject]@{
        verdict         = $Deterministic.verdict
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
    $obj = Read-JsonFile -Path $path
    $map = @{}
    if ($null -ne $obj) {
        $entries = Get-ObjectProperty -Object $obj -Name 'entries'
        if ($null -ne $entries) {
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
        [Parameter(Mandatory = $true)][string]$GameDir
    )
    $prof = Get-GameEnvironmentProfile -GameDir $GameDir
    $fp = Get-CompatGameFingerprint -GameProfile $prof
    $path = Get-CompatCachePath -ToolDataDir $ToolDataDir
    $rawObj = Read-JsonFile -Path $path
    $valid = [ordered]@{}
    if ($null -ne $rawObj -and [int](Get-ObjectProperty -Object $rawObj -Name 'version' -Default 0) -eq 4) {
        $entries = Get-ObjectProperty -Object $rawObj -Name 'entries'
        if ($null -ne $entries) {
            foreach ($p in $entries.PSObject.Properties) {
                $entryFp = [string](Get-ObjectProperty -Object $p.Value -Name 'gameFingerprint' -Default '')
                if ($entryFp -eq $fp) {
                    $valid[$p.Name] = $p.Value
                }
            }
        }
    }
    return [pscustomobject]@{
        gameFingerprint = $fp
        entries         = $valid
    }
}

function Invoke-ModCompatibilityScan {
    param(
        [Parameter(Mandatory = $true)][string]$GameDir,
        [Parameter(Mandatory = $true)][string]$ToolDataDir,
        [Parameter(Mandatory = $true)][hashtable]$Request,
        [scriptblock]$OnProgress = $null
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
    $logHealthMap = Get-InstalledModLogHealth -GameDir $GameDir -InstalledMods $allInstalled
    $modLogHealth = if (-not [string]::IsNullOrWhiteSpace($modId) -and $logHealthMap.ContainsKey($modId)) { $logHealthMap[$modId] } else { $null }

    # Locate installed folder if scanning installed mode
    $scanDir = ''
    $tempScanRoot = ''
    try {
        if ($targetMode -eq 'installed') {
            $instMod = $allInstalled | Where-Object { $_.Id -eq $modId } | Select-Object -First 1
            if ($null -eq $instMod -or [string]::IsNullOrWhiteSpace($instMod.FolderPath) -or -not (Test-Path -LiteralPath $instMod.FolderPath)) {
                throw "Installed mod folder not found for '$modId'."
            }
            $scanDir = $instMod.FolderPath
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

        $modMeta = @{
            id                       = $modId
            repo                     = $repo
            gameVersion              = $reqGameVer
            blueprinterTargetVersion = $bpTargetVer
            dependencies             = $reqDeps
            extends                  = $reqExtends
            incompatibilities        = $reqIncomp
        }
        $binScan = Invoke-ModBinaryScan -ScanDir $scanDir -GameProfile $gameProfile -LiveIndex $liveIndex -ModMeta $modMeta -InstalledMods $allInstalled

        & $emit 'github' 'Checking GitHub release notes & open issues...' 80
        $ghSignals = Get-ModGitHubSignals -Repo $repo -State $state -Token $ghToken -GameExeLastWriteUtc $gameProfile.gameExeLastWriteUtc
        Save-State -State $state

        $det = Resolve-DeterministicCompatVerdict -BinaryScan $binScan -LogHealth $modLogHealth -GitHubSignals $ghSignals -GameProfile $gameProfile -ModMeta $modMeta -TargetMode $targetMode

        & $emit 'ai' 'Generating compatibility summary...' 90
        $bpMod = $allInstalled | Where-Object { $_.Id -eq 'com.nikkorap.blueprinter' -and (Test-ModIsEnabled $_) } | Select-Object -First 1
        $aiPayload = [ordered]@{
            mod                 = [ordered]@{
                id            = $modId
                displayName   = $displayName
                repo          = $repo
                targetMode    = $targetMode
                targetVersion = $targetVersion
                gameVersion   = $modMeta.gameVersion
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
            deterministic       = [ordered]@{
                verdict             = $det.verdict
                minAllowedVerdict   = $det.minAllowedVerdict
                hardFailures        = [object[]]@($det.hardFailures)
                structuralWarnings  = [object[]]@($det.structuralWarnings)
                softWarnings        = [object[]]@($det.softWarnings)
                infoNotes           = [object[]]@($det.infoNotes)
                historicalLogErrors = [object[]]@($det.historicalLogErrors)
            }
            binarySummary       = [ordered]@{
                monoCecilUsed             = $binScan.monoCecilUsed
                cecilNote                 = $binScan.cecilNote
                dllCount                  = $binScan.dllCount
                unityBundles              = [object[]]@($binScan.unityBundles)
                unresolvedReflectionCount = $binScan.unresolvedReflectionCount
            }
            github              = [ordered]@{
                releaseTag          = $ghSignals.releaseTag
                releasePublishedUtc = $ghSignals.releasePublishedUtc
                releasePredatesGame = $ghSignals.releasePredatesGame
                releaseNotes        = $ghSignals.releaseNotes
                openIssues          = [object[]]@($ghSignals.openIssues)
                readmeExcerpt       = $ghSignals.readmeExcerpt
            }
        }

        $aiResult = Invoke-CompatAiAnalysis -Payload $aiPayload -Deterministic $det -Config $cfg -ApiKey $aiKey
        & $emit 'done' 'Compatibility scan complete.' 100

        $finalReport = [pscustomobject]@{
            modId               = $modId
            displayName         = $displayName
            targetMode          = $targetMode
            targetVersion       = $targetVersion
            scannedAtUtc        = [DateTime]::UtcNow.ToString('o')
            verdict             = $aiResult.verdict
            confidence          = $aiResult.confidence
            summary             = $aiResult.summary
            risks               = [object[]]@($aiResult.risks)
            recommendations     = [object[]]@($aiResult.recommendations)
            aiStatus            = $aiResult.aiStatus
            aiNote              = $aiResult.aiNote
            modelUsed           = $aiResult.modelUsed
            gameProfile         = [pscustomobject]@{
                gameVersion    = $gameProfile.gameVersion
                unityVersion   = $gameProfile.unityVersion
                bepInExVersion = $gameProfile.bepInExVersion
                hasMonoCecil   = $gameProfile.hasMonoCecil
            }
            findings            = [pscustomobject]@{
                hardFailures              = [object[]]@($det.hardFailures)
                structuralWarnings        = [object[]]@($det.structuralWarnings)
                softWarnings              = [object[]]@($det.softWarnings)
                infoNotes                 = [object[]]@($det.infoNotes)
                historicalLogErrors       = [object[]]@($det.historicalLogErrors)
                dllCount                  = $binScan.dllCount
                monoCecilUsed             = $binScan.monoCecilUsed
                cecilNote                 = $binScan.cecilNote
                unityBundles              = [object[]]@($binScan.unityBundles)
                unresolvedReflectionCount = $binScan.unresolvedReflectionCount
                openIssuesCount           = @($ghSignals.openIssues).Count
                openIssues                = [object[]]@($ghSignals.openIssues)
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
