<#
.SYNOPSIS
    Packages aMirror v2 Windows Release build into dist/aMirror-win-x64.zip with PE/CRT/export verification and SHA256SUMS.txt.
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>
param(
    [ValidateSet("x64", "ARM64")]
    [string]$Platform = "x64",
    [ValidateSet("Release")]
    [string]$Configuration = "Release",
    [string]$OutputDir = "",
    [string]$AppOutputDir = "",
    [string]$CoreDllPath = "",
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$WinRoot = Join-Path $RepoRoot "apps\windows"
$AppProj = Join-Path $WinRoot "Amirror.Windows.csproj"
$ArchSlug = if ($Platform -eq "ARM64") { "arm64" } else { "x64" }
$ExpectedMachine = if ($Platform -eq "ARM64") { 0xAA64 } else { 0x8664 }
$ExpectedRid = if ($Platform -eq "ARM64") { "win-arm64" } else { "win-x64" }

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $RepoRoot "dist"
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$OutputDir = (Resolve-Path $OutputDir).Path

$ExpectedExports = @(
    "spina_kernel_abi_version",
    "spina_kernel_open",
    "spina_kernel_dispatch",
    "spina_kernel_snapshot",
    "spina_kernel_poll_effects",
    "spina_kernel_close",
    "spina_buf_free",
    "amirror_media_abi_version",
    "amirror_audio_read",
    "amirror_audio_set_gain",
    "amirror_audio_set_muted",
    "amirror_set_video_callback",
    "amirror_set_status_callback",
    "amirror_set_effect_wakeup",
    "amirror_send_input",
    "amirror_session_start",
    "amirror_session_stop",
    "amirror_session_set_screen_power",
    "amirror_session_start_recording",
    "amirror_session_stop_recording",
    "amirror_session_set_clipboard",
    "amirror_session_set_clipboard_privacy",
    "amirror_session_get_clipboard",
    "amirror_session_inject_text",
    "amirror_session_keyboard_mode",
    "amirror_session_notify_frame_decoded",
    "amirror_session_alloc",
    "amirror_session_release",
    "amirror_parse_active_display",
    "amirror_adb_cancel",
    "amirror_buf_free_parts"
)

if ([string]::IsNullOrWhiteSpace($CoreDllPath)) {
    $TargetTriple = if ($Platform -eq "ARM64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
    $candidates = @(
        (Join-Path $RepoRoot "target\$TargetTriple\release\amirror_core.dll"),
        (Join-Path $WinRoot "native\amirror_core.dll")
    )
    if ($env:AMIRROR_CORE_DLL) {
        $candidates = @($env:AMIRROR_CORE_DLL) + $candidates
    }
    $CoreDllPath = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $CoreDllPath -or -not (Test-Path $CoreDllPath)) {
    throw "amirror_core.dll not found. Pass -CoreDllPath or stage apps\windows\native\amirror_core.dll."
}
$CoreDllPath = (Resolve-Path $CoreDllPath).Path

# Verify PE architecture, static CRT (+crt-static), and all 31 C-ABI exports.
$bytes = [System.IO.File]::ReadAllBytes($CoreDllPath)
$peOff = [System.BitConverter]::ToUInt32($bytes, 0x3C)
if ([System.Text.Encoding]::ASCII.GetString($bytes, $peOff, 4) -ne "PE`0`0") {
    throw "Not a valid PE file: $CoreDllPath"
}
$machine = [System.BitConverter]::ToUInt16($bytes, $peOff + 4)
$numSec = [System.BitConverter]::ToUInt16($bytes, $peOff + 6)
$optSz = [System.BitConverter]::ToUInt16($bytes, $peOff + 20)
$optOff = $peOff + 24
$magic = [System.BitConverter]::ToUInt16($bytes, $optOff)
$ddOff = $optOff + $(if ($magic -eq 0x20B) { 112 } else { 96 })
$expRva = [System.BitConverter]::ToUInt32($bytes, $ddOff)
$secOff = $optOff + $optSz
$sections = @()
for ($i = 0; $i -lt $numSec; $i++) {
    $s = $secOff + ($i * 40)
    $vsz = [System.BitConverter]::ToUInt32($bytes, $s + 8)
    $va = [System.BitConverter]::ToUInt32($bytes, $s + 12)
    $rsz = [System.BitConverter]::ToUInt32($bytes, $s + 16)
    $ra = [System.BitConverter]::ToUInt32($bytes, $s + 20)
    $sections += [PSCustomObject]@{ VA = $va; Size = [Math]::Max($vsz, $rsz); Raw = $ra }
}
function Convert-RvaToOffset([uint32]$rva) {
    foreach ($sec in $sections) {
        if ($rva -ge $sec.VA -and $rva -lt ($sec.VA + $sec.Size)) {
            return [int]($sec.Raw + ($rva - $sec.VA))
        }
    }
    throw "Unmapped RVA: 0x$($rva.ToString('X'))"
}

$eo = Convert-RvaToOffset $expRva
$numNames = [System.BitConverter]::ToUInt32($bytes, $eo + 24)
$namesRva = [System.BitConverter]::ToUInt32($bytes, $eo + 32)
$namesOff = Convert-RvaToOffset $namesRva
$exports = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
for ($i = 0; $i -lt $numNames; $i++) {
    $nameRva = [System.BitConverter]::ToUInt32($bytes, $namesOff + ($i * 4))
    $no = Convert-RvaToOffset $nameRva
    $end = $no
    while ($bytes[$end] -ne 0) { $end++ }
    [void]$exports.Add([System.Text.Encoding]::ASCII.GetString($bytes, $no, $end - $no))
}
$missing = @($ExpectedExports | Where-Object { -not $exports.Contains($_) })

$impRva = [System.BitConverter]::ToUInt32($bytes, $ddOff + 8)
$imports = New-Object 'System.Collections.Generic.List[string]'
if ($impRva -ne 0) {
    $io = Convert-RvaToOffset $impRva
    while ($true) {
        $ot = [System.BitConverter]::ToUInt32($bytes, $io)
        $nr = [System.BitConverter]::ToUInt32($bytes, $io + 12)
        if ($ot -eq 0 -and $nr -eq 0) { break }
        $no = Convert-RvaToOffset $nr
        $end = $no
        while ($bytes[$end] -ne 0) { $end++ }
        $imports.Add([System.Text.Encoding]::ASCII.GetString($bytes, $no, $end - $no))
        $io += 20
    }
}
$forbidden = @("VCRUNTIME140.dll", "VCRUNTIME140_1.dll", "MSVCP140.dll")
$badImports = @($imports | Where-Object { $imp = $_; $forbidden | Where-Object { $_ -ieq $imp } })

Write-Host "[package-windows] PE=0x$($machine.ToString('X4')) exports=$($exports.Count) missing=$($missing.Count) badCrt=$($badImports.Count)"
if ($machine -ne $ExpectedMachine) {
    throw "Expected PE machine 0x$($ExpectedMachine.ToString('X4')) for $Platform, got 0x$($machine.ToString('X4'))"
}
if ($badImports.Count -gt 0) {
    throw "Dynamic CRT imports found (expected +crt-static): $($badImports -join ', ')"
}
if ($missing.Count -gt 0) {
    throw "Missing required exports: $($missing -join ', ')"
}
if ($exports.Count -ne 31) {
    throw "Expected 31 C-ABI exports, got $($exports.Count)"
}

if (-not $SkipBuild) {
    $NativeDir = Join-Path $WinRoot "native"
    New-Item -ItemType Directory -Force -Path $NativeDir | Out-Null
    $NativeDst = Join-Path $NativeDir "amirror_core.dll"
    if ([System.IO.Path]::GetFullPath($CoreDllPath) -ne [System.IO.Path]::GetFullPath($NativeDst)) {
        Copy-Item -Force $CoreDllPath $NativeDst
    }
    Write-Host "[package-windows] Building WinUI 3 $Platform / $Configuration..."
    dotnet build $AppProj -c $Configuration "-p:Platform=$Platform"
    if ($LASTEXITCODE -ne 0) { throw "dotnet build failed ($LASTEXITCODE)" }
}

if ([string]::IsNullOrWhiteSpace($AppOutputDir)) {
    $candidates = @(
        (Join-Path $WinRoot "bin\$Platform\$Configuration\net9.0-windows10.0.26100.0\$ExpectedRid"),
        (Join-Path $WinRoot "bin\$Configuration\net9.0-windows10.0.26100.0\$ExpectedRid")
    )
    $AppOutputDir = $candidates | Where-Object { Test-Path (Join-Path $_ "Amirror.Windows.exe") } | Select-Object -First 1
}
if (-not $AppOutputDir -or -not (Test-Path (Join-Path $AppOutputDir "Amirror.Windows.exe"))) {
    throw "Amirror.Windows.exe not found under expected $Platform/$Configuration output directory."
}

$ZipName = "aMirror-win-$ArchSlug.zip"
$ZipPath = Join-Path $OutputDir $ZipName
$SumsPath = Join-Path $OutputDir "SHA256SUMS.txt"
$StageRoot = Join-Path $OutputDir (".win-stage-" + [Guid]::NewGuid().ToString("N"))
$StagePkg = Join-Path $StageRoot "aMirror-win-$ArchSlug"

try {
    New-Item -ItemType Directory -Force -Path $StagePkg | Out-Null
    Copy-Item -Path (Join-Path $AppOutputDir "*") -Destination $StagePkg -Recurse -Force
    Copy-Item -Force $CoreDllPath (Join-Path $StagePkg "amirror_core.dll")

    if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($StageRoot, $ZipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)

    $Hash = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText($SumsPath, "$Hash  $ZipName`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[package-windows] Packaged $ZipPath ($Hash)"
}
finally {
    if (Test-Path $StageRoot) {
        Remove-Item -Recurse -Force $StageRoot
    }
}
