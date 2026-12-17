#requires -Version 5.1
[CmdletBinding()]
param(
    [string] $Version = $env:MARMENNILL_VERSION,
    [string] $FromArchive,
    [string] $InstallDir = $env:MARMENNILL_INSTALL_DIR,
    [switch] $NoPathUpdate
)

$ErrorActionPreference = 'Stop'
if (!$InstallDir) {
    $InstallDir = Join-Path $env:LOCALAPPDATA 'Programs\marmennill\bin'
}
$InstallDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDir)
$InstallDir = [IO.Directory]::CreateDirectory($InstallDir).FullName
$temp = Join-Path $InstallDir ([IO.Path]::GetRandomFileName())
$null = [IO.Directory]::CreateDirectory($temp)
$exe = Join-Path $temp 'marmennill.exe'
$destination = Join-Path $InstallDir 'marmennill.exe'

try {
    if (!$FromArchive) {
        $arch = $env:PROCESSOR_ARCHITEW6432
        if (!$arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
        if ($arch -ne 'AMD64') {
            throw "No Windows release for $arch. See https://github.com/marmenlind/marmennill#build-from-source"
        }
        $base = $env:MARMENNILL_RELEASE_BASE_URL
        if (!$base) { $base = 'https://github.com/marmenlind/marmennill/releases' }
        $path = 'latest/download'
        if ($Version -and $Version -ne 'latest') {
            if ($Version -notmatch '^v?[0-9][0-9A-Za-z.+-]*$') { throw "Invalid release version $Version" }
            $path = 'download/v' + ($Version -replace '^v', '')
        }
        $url = $base.TrimEnd('/') + "/$path/marmennill-x86_64-pc-windows-msvc.zip"
        $FromArchive = Join-Path $temp 'release.zip'
        Write-Host "Downloading $url"
        $protocol = [Net.ServicePointManager]::SecurityProtocol
        try {
            if ($PSVersionTable.PSVersion.Major -eq 5) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            }
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $FromArchive
        } finally {
            [Net.ServicePointManager]::SecurityProtocol = $protocol
        }
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $extractedDlls = @()
    $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $FromArchive).ProviderPath)
    try {
        $entries = @($zip.Entries | Where-Object { $_.Name -eq 'marmennill.exe' -and !$_.FullName.EndsWith('/') })
        if ($entries.Count -ne 1) { throw 'Expected one marmennill.exe in the ZIP archive.' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $exe)

        $dllEntries = @($zip.Entries | Where-Object { $_.Name -match '^[A-Za-z0-9._-]+\.dll$' -and !$_.FullName.EndsWith('/') })
        $seenDlls = @{}
        foreach ($dll in $dllEntries) {
            $key = $dll.Name.ToLowerInvariant()
            if ($seenDlls.ContainsKey($key)) { throw "Duplicate DLL entry $($dll.Name) in the ZIP archive." }
            $seenDlls[$key] = $true
            [IO.Compression.ZipFileExtensions]::ExtractToFile($dll, (Join-Path $temp $dll.Name))
            $extractedDlls += $dll.Name
        }
    } finally {
        $zip.Dispose()
    }

    $savedPath = $env:Path
    try {
        $env:Path = Join-Path $env:SystemRoot 'System32'
        $installed = & $exe --version
        $checkCode = $LASTEXITCODE
    } finally {
        $env:Path = $savedPath
    }
    if ($checkCode -ne 0) { throw 'The new executable failed its version check.' }
    $replaced = [System.Collections.Generic.List[object]]::new()
    $added = [System.Collections.Generic.List[string]]::new()
    try {
        foreach ($dllName in $extractedDlls) {
            $dllSource = Join-Path $temp $dllName
            $dllDest = Join-Path $InstallDir $dllName
            if ([IO.File]::Exists($dllDest)) {
                $backup = Join-Path $temp "previous-$dllName"
                [IO.File]::Replace($dllSource, $dllDest, $backup)
                $replaced.Add(@($dllDest, $backup))
            } else {
                [IO.File]::Move($dllSource, $dllDest)
                $added.Add($dllDest)
            }
        }
        if ([IO.File]::Exists($destination)) {
            $exeBackup = Join-Path $temp 'previous.exe'
            [IO.File]::Replace($exe, $destination, $exeBackup)
            $replaced.Add(@($destination, $exeBackup))
        } else {
            [IO.File]::Move($exe, $destination)
            $added.Add($destination)
        }
    } catch {
        for ($i = $added.Count - 1; $i -ge 0; $i--) {
            if ([IO.File]::Exists($added[$i])) {
                try { [IO.File]::Delete($added[$i]) } catch {}
            }
        }
        for ($i = $replaced.Count - 1; $i -ge 0; $i--) {
            $destPath, $backupPath = $replaced[$i]
            if ([IO.File]::Exists($backupPath)) {
                try {
                    if ([IO.File]::Exists($destPath)) {
                        [IO.File]::Replace($backupPath, $destPath, [NullString]::Value)
                    } else {
                        [IO.File]::Move($backupPath, $destPath)
                    }
                } catch {}
            }
        }
        throw
    }
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}

function Test-MarmennillPath([string] $Value) {
    foreach ($entry in $Value.Split(';')) {
        $expanded = [Environment]::ExpandEnvironmentVariables($entry.Trim().Trim('"'))
        if ($expanded.TrimEnd('\') -eq $InstallDir.TrimEnd('\')) { return $true }
    }
    return $false
}

Write-Host "Installed Marmennill $installed in $InstallDir"
if (!$NoPathUpdate) {
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (!(Test-MarmennillPath $userPath)) {
        $updated = if ($userPath) { $userPath.TrimEnd(';') + ";$InstallDir" } else { $InstallDir }
        [Environment]::SetEnvironmentVariable('Path', $updated, 'User')
        Write-Host 'Restart your editor to pick up the new PATH.'
    }
    if (!(Test-MarmennillPath $env:Path)) { $env:Path += ";$InstallDir" }
}
Write-Host 'Open a Crystal project and run marmennill --doctor .'
