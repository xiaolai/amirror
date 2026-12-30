# `apps/windows` — WinUI 3 ARM64 Native Shell (Phase 4)

Native Windows 11 Fluent 2 desktop shell for `aMirror` v2 targeting `net9.0-windows10.0.26100.0` (`ARM64`, Windows App SDK `1.8.260921001`).

## Layout

- `Amirror.Windows.csproj` — Unpackaged self-contained WinUI 3 ARM64 application (`PerMonitorV2`, `MicaBackdrop`, native `TitleBar`, `NavigationView`, collapsible Inspector panel).
- `Amirror.Windows.Core/` — Platform-agnostic C# interop & domain library (`CoreInterop.cs` consuming Spina `Generated/SpinaKernelBridge.g.cs` + `SpinaDefaults.g.cs`, `AdbDeviceListParser.cs`, `ClipboardPrivacyPolicy.cs`, `CapabilityCatalog.cs`, `NavigationState.cs`).
- `Amirror.Windows.Tests/` — xUnit test suite verifying P/Invoke struct layout, capability honesty invariants, clipboard privacy defaults, device parser, and navigation state.
- `CAPABILITY_MATRIX.md` — Explicit Anti-Toy `SUPPORTED` / `PHASE-2` / `UNSUPPORTED + FAIL-CLOSED` capability declaration.
- `Generated/` — Spina-managed generated contracts (`SpinaDefaults.g.cs`, `SpinaKernelBridge.g.cs`, `SpinaTokens.generated.xaml`, `Strings/*/Resources.resw`). Do not hand-edit.

## Build & Verify

1. Cross-compile `amirror_core.dll` (ARM64 Windows MSVC, `--no-default-features` while Windows `libopus.a` is not bundled):
   ```bash
   env -u CPPFLAGS -u CFLAGS -u LDFLAGS RUSTFLAGS="-C target-feature=+crt-static" PATH="/opt/homebrew/opt/llvm/bin:$PATH" \
     cargo xwin build --release --cross-compiler clang --target aarch64-pc-windows-msvc -p amirror-ffi --no-default-features
   ```
2. Run verification script on Windows ARM64 (builds/stages `amirror_core.dll`, checks PE exports, runs xUnit tests, builds WinUI 3, and audits XAML):
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-windows.ps1 -Platform ARM64
   ```
   When cross-compiling `amirror_core.dll` on macOS first, stage it at `apps\windows\native\amirror_core.dll` (or set `$env:AMIRROR_CORE_DLL`) before running with `-SkipCoreBuild`.
3. Run static Windows UI auditor:
   ```bash
   python3 "$HOME/Legion-13/skills/windows-ui-ux/scripts/audit_windows.py" apps/windows
   ```
