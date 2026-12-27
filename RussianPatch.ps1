[CmdletBinding()]
param(
    [ValidateSet('Check','Install','Restore')]
    [string]$Mode = 'Check'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Utf8 = New-Object System.Text.UTF8Encoding($false, $true)
$Root = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GitHubDesktop'
$App = Join-Path $Root 'app-4.0.1\resources\app'
$Backup = Join-Path $Root 'ru-backup-4.0.1-v0.1.0'
$Names = @('main.js', 'renderer.js')
$Manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'patch-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
function Hash-Bytes([byte[]]$Data) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Data)).Replace('-','') }
    finally { $sha.Dispose() }
}
function Hash-File([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}
function Require-Stopped {
    if (Get-Process -Name 'GitHubDesktop' -ErrorAction SilentlyContinue) {
        throw 'Close GitHub Desktop completely and retry. No process will be stopped automatically.'
    }
}
function Build-Patched([string]$Path, $Spec) {
    [byte[]]$raw = [IO.File]::ReadAllBytes($Path)
    if ((Hash-Bytes $raw) -ne $Spec.originalSha256) { throw "Original SHA256 mismatch: $Path" }
    $source = $Utf8.GetString($raw)
    $builder = New-Object Text.StringBuilder
    $cursor = 0
    foreach ($operation in $Spec.operations) {
        $offset = [int]$operation.offset
        $old = [string]$operation.old
        if ($offset -lt $cursor -or $offset -gt ($source.Length - $old.Length)) { throw "Invalid operation offset: $offset" }
        if (-not [string]::Equals($source.Substring($offset,$old.Length),$old,[StringComparison]::Ordinal)) {
            throw "Unexpected source at offset $offset"
        }
        [void]$builder.Append($source.Substring($cursor,$offset-$cursor))
        [void]$builder.Append([string]$operation.new)
        $cursor = $offset + $old.Length
    }
    [void]$builder.Append($source.Substring($cursor))
    [byte[]]$output = $Utf8.GetBytes($builder.ToString())
    if ((Hash-Bytes $output) -ne $Spec.patchedSha256) { throw "Patched SHA256 mismatch: $Path" }
    return ,$output
}
function Verify-Backup {
    foreach ($name in $Names) {
        $path = Join-Path $Backup $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Backup missing: $path" }
        if ((Hash-File $path) -ne $Specs[$name].originalSha256) { throw "Backup hash mismatch: $path" }
    }
}
if ($Manifest.version -ne '4.0.1' -or $Manifest.patchVersion -ne '0.1.0' -or @($Manifest.files).Count -ne 2) {
    throw 'Unexpected manifest version or file count.'
}
$Specs = @{}
foreach ($entry in $Manifest.files) {
    if ($Names -cnotcontains [string]$entry.name -or $Specs.ContainsKey([string]$entry.name)) { throw 'Unexpected manifest file name.' }
    $Specs[[string]$entry.name] = $entry
}
if (-not (Test-Path -LiteralPath (Join-Path $App 'package.json') -PathType Leaf)) { throw 'GitHub Desktop 4.0.1 not found.' }
$Package = Get-Content -LiteralPath (Join-Path $App 'package.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ($Package.version -ne '4.0.1' -or $Package.name -ne 'desktop') { throw 'Unsupported package version.' }
$State = @{}
$Prepared = @{}
foreach ($name in $Names) {
    $path = Join-Path $App $name
    $spec = $Specs[$name]
    $currentHash = Hash-File $path
    if ($currentHash -eq $spec.originalSha256) {
        $State[$name] = 'Original'
        if ($Mode -ne 'Restore') { $Prepared[$name] = Build-Patched $path $spec }
    } elseif ($currentHash -eq $spec.patchedSha256) {
        $State[$name] = 'Patched'
    } else {
        throw "Unknown SHA256 for $name. Refusing to modify any files."
    }
    Write-Host "$name : $($State[$name])"
}
if ($Mode -eq 'Check') {
    if ($State['main.js'] -eq 'Original' -and $State['renderer.js'] -eq 'Original') {
        Write-Host 'CHECK OK - both original and prepared patched hashes match. No files written.'
    } elseif ($State['main.js'] -eq 'Patched' -and $State['renderer.js'] -eq 'Patched') {
        Write-Host 'CHECK OK - patch already present. No files written.'
    } else {
        Write-Warning 'Mixed state. Restore before reinstalling.'
    }
    return
}
Require-Stopped
if ($Mode -eq 'Install') {
    if ($State['main.js'] -ne 'Original' -or $State['renderer.js'] -ne 'Original') {
        throw 'Both files must be original. Use Restore if the patch is already present.'
    }
    if (-not (Test-Path -LiteralPath $Backup)) {
        [void](New-Item -ItemType Directory -Path $Backup)
        foreach ($name in $Names) {
            Copy-Item -LiteralPath (Join-Path $App $name) -Destination (Join-Path $Backup $name)
        }
    }
    Verify-Backup
} else {
    Verify-Backup
    foreach ($name in $Names) {
        $Prepared[$name] = [IO.File]::ReadAllBytes((Join-Path $Backup $name))
    }
}
# Stage both output files alongside the originals and verify before replacing either.
$Stage = @{}
$ReplaceBackups = @{}
$Replaced = New-Object 'System.Collections.Generic.List[string]'
try {
    foreach ($name in $Names) {
        $path = Join-Path $App $name
        $temp = Join-Path $App ('.ru-stage-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $Stage[$name] = $temp
        [IO.File]::WriteAllBytes($temp,[byte[]]$Prepared[$name])
        $expected = if ($Mode -eq 'Install') { $Specs[$name].patchedSha256 } else { $Specs[$name].originalSha256 }
        if ((Hash-File $temp) -ne $expected) { throw "Staging verification failed: $name" }
    }
    Require-Stopped
    foreach ($name in $Names) {
        $path = Join-Path $App $name
        $expectedOld = if ($State[$name] -eq 'Original') { $Specs[$name].originalSha256 } else { $Specs[$name].patchedSha256 }
        if ((Hash-File $path) -ne $expectedOld) { throw "File changed during preparation: $name" }
        Require-Stopped
        # The original is separately backed up and validated before replacement.
        # Move-Item is not used to overwrite an existing file.
        $replaceBackup = Join-Path $App ('.ru-replace-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $ReplaceBackups[$name] = $replaceBackup
        [IO.File]::Replace($Stage[$name],$path,$replaceBackup)
        $Replaced.Add($name)
        $expected = if ($Mode -eq 'Install') { $Specs[$name].patchedSha256 } else { $Specs[$name].originalSha256 }
        if ((Hash-File $path) -ne $expected) { throw "Final verification failed: $name" }
    }
} catch {
    $failure = $_
    # Return replaced files to their verified originals; never touch other files.
    foreach ($name in $Replaced) {
        try {
            Copy-Item -LiteralPath (Join-Path $Backup $name) -Destination (Join-Path $App $name) -Force
            if ((Hash-File (Join-Path $App $name)) -ne $Specs[$name].originalSha256) { throw 'Rollback hash mismatch.' }
        } catch { Write-Warning "Automatic rollback failed for $name. Keep backup: $Backup. Details: $_" }
    }
    throw $failure
} finally {
    foreach ($temp in @($Stage.Values) + @($ReplaceBackups.Values)) {
        if (Test-Path -LiteralPath $temp -PathType Leaf) { Remove-Item -LiteralPath $temp -Force }
    }
}
Write-Host "$Mode OK. Backup: $Backup"
Write-Host 'Start GitHub Desktop manually from the Start menu.'
