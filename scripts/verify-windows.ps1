<#
.SYNOPSIS
    Builds, tests, verifies C-ABI exports, and runs static UI audit for aMirror v2 Windows (WinUI 3 ARM64/x64).
    Compatible with both Windows PowerShell 5.1 and PowerShell 7+.
#>
param(
    [ValidateSet("ARM64", "x64")]
    [string]$Platform = "ARM64",
    [ValidateSet("Debug", "Release")]
    [string]$Configuration = "Release",
    [switch]$Native,
    [switch]$SkipCoreBuild,
    [switch]$SkipAudit
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$WinRoot = Join-Path $RepoRoot "apps\windows"
$CoreProj = Join-Path $WinRoot "Amirror.Windows.Core\Amirror.Windows.Core.csproj"
$TestProj = Join-Path $WinRoot "Amirror.Windows.Tests\Amirror.Windows.Tests.csproj"
$AppProj = Join-Path $WinRoot "Amirror.Windows.csproj"
$NugetCache = Join-Path $env:USERPROFILE ".nuget\packages"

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
    "amirror_set_video_callback",
    "amirror_set_status_callback",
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
    "amirror_parse_active_display"
)

$BuiltDll = $null
if (-not $SkipCoreBuild) {
    $Target = if ($Platform -eq "ARM64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
    Write-Host "[verify-windows] Building amirror_core.dll ($Target, static CRT)..."
    $env:RUSTFLAGS = "-C target-feature=+crt-static"
    cargo build --release --target $Target -p amirror-ffi --no-default-features
    if ($LASTEXITCODE -ne 0) { throw "cargo build failed ($LASTEXITCODE)" }
    $BuiltDll = Join-Path $RepoRoot "target\$Target\release\amirror_core.dll"
    if (-not (Test-Path $BuiltDll)) {
        throw "Freshly built amirror_core.dll missing at $BuiltDll"
    }
    $NativeDir = Join-Path $WinRoot "native"
    New-Item -ItemType Directory -Force -Path $NativeDir | Out-Null
    Copy-Item -Force $BuiltDll (Join-Path $NativeDir "amirror_core.dll")
}

$StagedDll = if (-not $SkipCoreBuild) {
    $BuiltDll
} elseif ($env:AMIRROR_CORE_DLL -and (Test-Path $env:AMIRROR_CORE_DLL)) {
    $env:AMIRROR_CORE_DLL
} elseif (Test-Path (Join-Path $WinRoot "native\amirror_core.dll")) {
    Join-Path $WinRoot "native\amirror_core.dll"
} else {
    $null
}

if (-not $StagedDll) {
    throw "[verify-windows] amirror_core.dll is required (run without -SkipCoreBuild, or set AMIRROR_CORE_DLL / stage apps\windows\native\amirror_core.dll)."
}

Write-Host "[verify-windows] Checking PE exports on $StagedDll ..."
    $bytes = [System.IO.File]::ReadAllBytes($StagedDll)
    $peOff = [System.BitConverter]::ToUInt32($bytes, 0x3C)
    if ([System.Text.Encoding]::ASCII.GetString($bytes, $peOff, 4) -ne "PE`0`0") {
        throw "Not a valid PE file: $StagedDll"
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
    Write-Host "[verify-windows] PE machine=0x$($machine.ToString('X4')), exports=$($exports.Count), missing=$($missing.Count)"
    if ($Platform -eq "ARM64" -and $machine -ne 0xAA64) {
        throw "Expected ARM64 PE machine (0xAA64), got 0x$($machine.ToString('X4'))"
    }
    if ($missing.Count -gt 0) {
        throw "Missing required C-ABI exports: $($missing -join ', ')"
    }
    $NativeDir = Join-Path $WinRoot "native"
    New-Item -ItemType Directory -Force -Path $NativeDir | Out-Null
    $TargetCopy = Join-Path $NativeDir "amirror_core.dll"
    if ([System.IO.Path]::GetFullPath($StagedDll) -ne [System.IO.Path]::GetFullPath($TargetCopy)) {
        Copy-Item -Force $StagedDll $TargetCopy
    }
    $env:AMIRROR_CORE_LIB = $TargetCopy

$RestoreSourceArgs = @()
if ($env:AMIRROR_OFFLINE_NUGET -eq "1" -and (Test-Path $NugetCache)) {
    $RestoreSourceArgs = @("--source", $NugetCache)
}

Write-Host "[verify-windows] Building Amirror.Windows.Core ($Configuration)..."
dotnet restore $CoreProj @RestoreSourceArgs
if ($LASTEXITCODE -ne 0) { throw "Core restore failed" }
dotnet build $CoreProj -c $Configuration --no-restore
if ($LASTEXITCODE -ne 0) { throw "Core build failed" }

Write-Host "[verify-windows] Running unit tests (Amirror.Windows.Tests)..."
dotnet restore $TestProj @RestoreSourceArgs
if ($LASTEXITCODE -ne 0) { throw "Tests restore failed" }
dotnet test $TestProj -c $Configuration --no-restore --verbosity normal
if ($LASTEXITCODE -ne 0) { throw "Unit tests failed" }

Write-Host "[verify-windows] Building WinUI 3 app ($Platform / $Configuration)..."
dotnet restore $AppProj "-p:Platform=$Platform" @RestoreSourceArgs
if ($LASTEXITCODE -ne 0) { throw "WinUI restore failed" }
dotnet build $AppProj -c $Configuration "-p:Platform=$Platform" --no-restore
if ($LASTEXITCODE -ne 0) { throw "WinUI build failed" }

if (-not $SkipAudit) {
    $AuditorCandidates = @("$env:USERPROFILE\.gemini\config\plugins\legion-13\skills\windows-ui-ux\scripts\audit_windows.py")
    if ($env:HOME) {
        $AuditorCandidates += (Join-Path $env:HOME ".gemini\config\plugins\legion-13\skills\windows-ui-ux\scripts\audit_windows.py")
    }
    $Auditor = $AuditorCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($Auditor) {
        $PyCmd = Get-Command python3 -ErrorAction SilentlyContinue
        if (-not $PyCmd) { $PyCmd = Get-Command python -ErrorAction SilentlyContinue }
        if ($PyCmd) {
            Write-Host "[verify-windows] Running audit_windows.py..."
            & $PyCmd.Source $Auditor $WinRoot
            if ($LASTEXITCODE -ne 0) { throw "audit_windows.py failed" }
        }
    }
}

Write-Host "[verify-windows] PASS"
