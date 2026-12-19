Untracked disposable Win32 HostBackdropBrush shape probe; no screen capture, no network, no product integration.
Native Windows 11 build 22000+ is the documented Win32 host backdrop gate. A Windows Server build number alone does not prove client acrylic; an interactive desktop with compositor support and system transparency on is the reference.

Use x64 MSVC v143 (VS 2022) with SDK 10.0.26100.0 or a mutually supported newer SDK. No NuGet, Win2D, Windows App SDK, Rust, or WebView2 dependency. On `windows-2025` confirm installed VS via vswhere, then initialize `vcvarsall.bat x64 10.0.26100.0`. From that cmd.exe:
  where cl
  dir "%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt\winrt\Windows.UI.Composition.h"
  cl /nologo /std:c++17 /EHsc /W4 /utf-8 /DUNICODE /D_UNICODE /MT /I"%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" host-backdrop.cpp /Fe:host-backdrop.exe /link /subsystem:console windowsapp.lib CoreMessaging.lib dwmapi.lib d2d1.lib dxguid.lib user32.lib gdi32.lib
  host-backdrop.exe
Run `host-backdrop.exe --redirection` to A/B ordinary redirection versus WS_EX_NOREDIRECTIONBITMAP. Neither is a shipping recommendation. The program starts two own windows: a synthetic background with broad color and sharp bands, then an exact-region interactive squircle. Click the shaped window if necessary and press 1 (opaque), 2 (raw host), 3 (Gaussian host), Space (repaint synthetic source), Esc (close). This is acrylic-like Gaussian blur, not a claim of Microsoft's exact acrylic material recipe. It never captures/reads background pixels into the process.

Acceptance: (1) no unchanged gray/white corner strips over either synthetic source, (2) raw/blur interior visibly follows live synthetic source while opaque does not, and (3) fine stripe contrast is materially lower in blurred than raw. Only actual native screenshots from an approved disposable test environment count; API return codes or successful compilation are not proof. Then separately test Tauri/WebView2 airspace and native hit/input.

Primary references:
https://learn.microsoft.com/windows/apps/desktop/modernize/using-the-visual-layer-with-win32
https://learn.microsoft.com/uwp/api/windows.ui.composition.compositor.createhostbackdropbrush
https://github.com/microsoft/Windows.UI.Composition-Win32-Samples/blob/master/cpp/HelloComposition/HelloComposition/microsoft.ui.composition.effects_impl.h
https://github.com/microsoft/Windows.UI.Composition-Win32-Samples/blob/master/cpp/HelloVectors/HelloVectors_win32.cpp

Disposable GitHub-hosted Windows observer (compile, run, exact synthetic crops; no user Windows session):
  powershell -NoProfile -ExecutionPolicy Bypass -File .\measure-host-backdrop.ps1 -OutputDirectory "$env:RUNNER_TEMP\mdl-host-glass-a"
  python tests/verify_tauri_glass.py "$env:RUNNER_TEMP\mdl-host-glass-a\opaque.csv" "$env:RUNNER_TEMP\mdl-host-glass-a\raw.csv" "$env:RUNNER_TEMP\mdl-host-glass-a\blur.csv"
  # Optional separate run: add -Redirection and a different fresh output directory.
