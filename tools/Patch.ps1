param(
    [ValidateSet('Install','Restore')][string]$Action,
    [string]$GameDir,
    [string]$SettingsPath
)
$ErrorActionPreference = 'Stop'
if (!$Action) { throw 'Specify Install or Restore.' }
$gameName = "Jets'n'Guns 2"
if (!$GameDir) {
    $libraries = @()
    $steam = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ($steam) {
        $libraries += $steam
        $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
        if ([IO.File]::Exists($vdf)) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '(?m)^\s*"path"\s+"([^"]+)"')) {
                $libraries += $m.Groups[1].Value.Replace('\\','\')
            }
        }
    }
    $libraries += Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Steam'
    foreach ($library in $libraries) {
        $candidate = Join-Path $library ("steamapps\common\" + $gameName)
        if ([IO.File]::Exists((Join-Path $candidate 'JnG2.exe'))) { $GameDir = $candidate; break }
    }
}
if (!$GameDir) { throw 'Game not found. Specify -GameDir.' }
$GameDir = (Get-Item -LiteralPath $GameDir).FullName.TrimEnd('\')
if (!$SettingsPath) { $SettingsPath = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'jng2\game.ini' }
$SettingsPath = [IO.Path]::GetFullPath($SettingsPath)
$archiveConfig = Join-Path $GameDir 'content.txt'
$journal = Join-Path $GameDir '.JetsNGuns2KR'
$statePath = Join-Path $journal 'state.json'
$backupPath = Join-Path $journal 'content.txt.original'
$utf8 = [Text.UTF8Encoding]::new($false)
$oneByte = [Text.Encoding]::GetEncoding(28591)
$allowed = '^(?:text_ko\.txt|ui/font/conthrax(?:_nb)?\.fnt|ui/font/conthrax(?:_nb)?_ko_[0-9]+\.png)$'
$directories = @('content','content/ui','content/ui/font')
$langLine = [regex]'(?im)^([ \t]*lang[ \t]*=[ \t]*)([a-z][a-z0-9_-]*)(?=[ \t]*(?://[^\r\n]*)?\r?$)'
function Get-Digest([byte[]]$Bytes) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($hash.ComputeHash($Bytes)).Replace('-','') } finally { $hash.Dispose() }
}
function Get-FileDigest([string]$File) {
    if ([IO.Directory]::Exists($File)) { throw "Expected a regular file: $File" }
    if (![IO.File]::Exists($File)) { return '' }
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $File).Hash
}
function Assert-PlainPath([string]$File) {
    if (Test-Path -LiteralPath $File) {
        $item = Get-Item -Force -LiteralPath $File
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            if ($File -eq $SettingsPath -and !$item.PSIsContainer -and !$item.LinkType -and !$item.Target) { return }
            throw "Cannot modify a link or junction: $File"
        }
    }
}
function Write-Atomic([string]$File, [byte[]]$Bytes, [string]$Prior) {
    $temporary = $File + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllBytes($temporary,$Bytes)
        if ((Get-FileDigest $File) -ne $Prior) { throw "File changed during operation: $File" }
        if ($Prior) { [IO.File]::Replace($temporary,$File,$temporary + '.old'); [IO.File]::Delete($temporary + '.old') }
        else { [IO.File]::Move($temporary,$File) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}
function Get-EnabledConfig([byte[]]$Bytes) {
    $txt = $oneByte.GetString($Bytes)
    $line = [regex]'(?im)^([ \t]*)(?:(//)[ \t]*)?(dir[ \t]*=[ \t]*content[ \t]*(?://[^\r\n]*)?)(?=\r?$)'
    $found = $line.Matches($txt)
    if ($found.Count -ne 1) { throw 'Expected exactly one dir = content setting in content.txt.' }
    if (![regex]::IsMatch($txt,'(?im)^[ \t]*zip[ \t]*=[ \t]*content\.zip[ \t]*(?:\/\/[^\r\n]*)?\r?$')) {
        throw 'content.txt must load the original content.zip.'
    }
    $m = $found[0].Groups[2]
    if (!$m.Success) { return ,$Bytes }
    return ,$oneByte.GetBytes($txt.Remove($m.Index,$m.Length))
}
function Get-Language {
    if (![IO.File]::Exists($SettingsPath)) { return }
    $raw = [IO.File]::ReadAllBytes($SettingsPath)
    $txt = $oneByte.GetString($raw)
    $matchesFound = $langLine.Matches($txt)
    if ($matchesFound.Count -gt 1) { throw "Ambiguous language setting: $SettingsPath" }
    if ($matchesFound.Count -eq 1) {
        return [pscustomobject]@{ Code=$matchesFound[0].Groups[2].Value; Text=$txt; Slot=$matchesFound[0].Groups[2]; Digest=(Get-Digest $raw) }
    }
}
function Set-Language([string]$From, [string]$To) {
    if (!$From -or !$To -or $From -ceq $To) { return }
    $actual = Get-Language
    if (!$actual -or $actual.Code -ine $From) { return }
    $txt = $actual.Text.Remove($actual.Slot.Index,$actual.Slot.Length).Insert($actual.Slot.Index,$To)
    Write-Atomic $SettingsPath $oneByte.GetBytes($txt) $actual.Digest
}
$mutexKey = Get-Digest $utf8.GetBytes($GameDir.ToLowerInvariant())
$guard = [Threading.Mutex]::new($false,('Local\JetsNGuns2KR-' + $mutexKey))
$locked = $false
try {
    try { $locked = $guard.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw 'Another patch operation is running.' }
    foreach ($path in @($GameDir,$archiveConfig,$journal,$statePath,$backupPath,$SettingsPath)) { Assert-PlainPath $path }
    $exe = Join-Path $GameDir 'JnG2.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Game executable missing: $exe" }
    if (Get-Process JnG2 -ErrorAction SilentlyContinue | Where-Object { !$_.Path -or $_.Path -eq $exe }) {
        throw 'Close the game before installing or restoring.'
    }
    foreach ($folder in $directories) { Assert-PlainPath (Join-Path $GameDir $folder) }
    if ($Action -eq 'Install') {
        if ((Get-FileDigest $exe) -ne '639A40F3D8AA9A6CB9B0656B736BA51D2FC2A4E42ECC6C460FF72A1F6C7A3762') {
            throw 'Unsupported executable. This patch targets Steam build 6594133.'
        }
        $payload = Join-Path $PSScriptRoot 'content'
        if ($payload -eq (Join-Path $GameDir 'content')) { throw 'Unpack the patch outside the game folder.' }
        $pack = @{}
        foreach ($file in Get-ChildItem -LiteralPath $payload -File -Recurse) {
            $relative = $file.FullName.Substring($payload.Length+1).Replace('\','/')
            if ($relative -cnotmatch $allowed) { throw "Unexpected patch file: $relative" }
            $pack[$relative] = $file.FullName
        }
        foreach ($name in 'text_ko.txt','ui/font/conthrax.fnt','ui/font/conthrax_nb.fnt') {
            if (!$pack.ContainsKey($name)) { throw "Incomplete patch package: $name" }
        }
        foreach ($name in 'conthrax','conthrax_nb') {
            $pattern = 'ui/font/' + $name + '_ko_*.png'
            if (!($pack.Keys -like $pattern)) { throw "Missing Korean font atlas: $name" }
        }
    }
    if (![IO.Directory]::Exists($journal)) {
        if ($Action -eq 'Restore') { Write-Host 'Patch already removed.'; return }
        $original = [IO.File]::ReadAllBytes($archiveConfig)
        $enabled = Get-EnabledConfig $original
        $files = @(foreach ($relative in $pack.Keys | Sort-Object) {
            $path = Join-Path $GameDir ('content/' + $relative)
            Assert-PlainPath $path
            $before = Get-FileDigest $path
            $after = Get-FileDigest $pack[$relative]
            if ($before -and $before -ne $after) { throw "Existing mod file conflicts: $path" }
            [ordered]@{ Path=$relative; Original=$before; Applied=$after }
        })
        $priorLang = Get-Language
        $state = [ordered]@{
            Version=1; Game=$GameDir; Settings=$SettingsPath; Language=[string]$priorLang.Code
            Original=(Get-Digest $original); Enabled=(Get-Digest $enabled); Files=$files
            CreatedDirs=@($directories | Where-Object { ![IO.Directory]::Exists((Join-Path $GameDir $_)) })
        }
        $pending = $journal + '.' + [guid]::NewGuid().ToString('N')
        [void][IO.Directory]::CreateDirectory($pending)
        try {
            [IO.File]::WriteAllBytes((Join-Path $pending 'content.txt.original'),$original)
            [IO.File]::WriteAllText((Join-Path $pending 'state.json'),($state | ConvertTo-Json -Depth 5),$utf8)
            [IO.Directory]::Move($pending,$journal)
        } finally {
            if ([IO.Directory]::Exists($pending)) {
                foreach ($name in 'content.txt.original','state.json') { [IO.File]::Delete((Join-Path $pending $name)) }
                [IO.Directory]::Delete($pending)
            }
        }
    }
    if (Get-ChildItem -LiteralPath $journal -Force | Where-Object { $_.Name -notin @('state.json','content.txt.original') }) {
        throw "Unexpected files in the patch journal. Inspect before proceeding: $journal"
    }
    if (![IO.File]::Exists($statePath)) { throw "Patch journal is incomplete: $journal" }
    $state = [IO.File]::ReadAllText($statePath,$utf8) | ConvertFrom-Json
    if ($state.Version -ne 1 -or $state.Game -ne $GameDir -or $state.Settings -ne $SettingsPath) { throw 'Patch journal does not match this game and profile.' }
    if ($state.Language -and $state.Language -notmatch '^[a-zA-Z][a-zA-Z0-9_-]*$') { throw 'Invalid language in patch journal.' }
    if (@($state.Files).Count -eq 0) { throw 'Empty patch journal.' }
    foreach ($dir in $state.CreatedDirs) { if ($dir -notin $directories) { throw 'Unexpected path in patch journal.' } }
    $original = [IO.File]::ReadAllBytes($backupPath)
    $enabled = Get-EnabledConfig $original
    if ((Get-Digest $original) -ne $state.Original -or (Get-Digest $enabled) -ne $state.Enabled) { throw 'Original configuration backup has changed.' }
    $currentConfig = Get-FileDigest $archiveConfig
    if ($currentConfig -notin @($state.Original,$state.Enabled)) { throw 'content.txt has been edited. Resolve the conflict before proceeding.' }
    if ($Action -eq 'Install' -and $pack.Count -ne @($state.Files).Count) { throw 'Restore the previous patch before installing a different package.' }
    $seen = @{}
    foreach ($file in $state.Files) {
        if ($file.Path -cnotmatch $allowed -or $seen.ContainsKey($file.Path) -or $file.Applied -notmatch '^[A-F0-9]{64}$' -or ($file.Original -and $file.Original -ne $file.Applied)) { throw 'Invalid entry in patch journal.' }
        $seen[$file.Path] = $true
        $path = Join-Path $GameDir ('content/' + $file.Path)
        Assert-PlainPath $path
        $current = Get-FileDigest $path
        if ($current -notin @($file.Original,$file.Applied)) { throw "Modified game file: $path" }
        if ($Action -eq 'Install' -and (!$pack.ContainsKey($file.Path) -or (Get-FileDigest $pack[$file.Path]) -ne $file.Applied)) { throw 'Restore the previous patch before installing a different package.' }
    }
    if ($Action -eq 'Install') {
        foreach ($dir in $directories) { [void][IO.Directory]::CreateDirectory((Join-Path $GameDir $dir)) }
        foreach ($file in $state.Files) {
            $path = Join-Path $GameDir ('content/' + $file.Path)
            if ((Get-FileDigest $path) -ne $file.Applied) {
                $bytes = [IO.File]::ReadAllBytes($pack[$file.Path])
                if ((Get-Digest $bytes) -ne $file.Applied) { throw "Package changed: $($file.Path)" }
                Write-Atomic $path $bytes $file.Original
            }
        }
        if ($currentConfig -ne $state.Enabled) { Write-Atomic $archiveConfig $enabled $state.Original }
        Set-Language $state.Language 'ko'
        Write-Host 'Installed. Select Korean in the in-game console (F11) with: lang ko'
    } else {
        Set-Language 'ko' $state.Language
        if ($currentConfig -ne $state.Original) { Write-Atomic $archiveConfig $original $state.Enabled }
        foreach ($file in $state.Files) {
            $path = Join-Path $GameDir ('content/' + $file.Path)
            if (!$file.Original -and [IO.File]::Exists($path)) {
                if ((Get-FileDigest $path) -ne $file.Applied) { throw "Modified game file: $path" }
                [IO.File]::Delete($path)
            }
        }
        foreach ($dir in $state.CreatedDirs | Sort-Object Length -Descending) {
            $path = Join-Path $GameDir $dir
            if ([IO.Directory]::Exists($path) -and ![IO.Directory]::GetFileSystemEntries($path).Length) { [IO.Directory]::Delete($path) }
        }
        $retired = $journal + '.' + [guid]::NewGuid().ToString('N')
        [IO.Directory]::Move($journal,$retired)
        foreach ($name in 'state.json','content.txt.original') { [IO.File]::Delete((Join-Path $retired $name)) }
        if (![IO.Directory]::GetFileSystemEntries($retired).Length) { [IO.Directory]::Delete($retired) }
        Write-Host 'Original configuration restored. Patch files removed.'
    }
} finally {
    if ($locked) { $guard.ReleaseMutex() }
    $guard.Dispose()
}
