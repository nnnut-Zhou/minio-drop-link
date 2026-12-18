# MinioDropLink

[简体中文](README.md) · [![Windows build](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml/badge.svg?branch=main)](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml) · [Apache-2.0](LICENSE)

**A lightweight Windows drop zone for MinIO.** Upload a file through one S3 endpoint and create a **24-hour download link** for the same object through another. Your bucket can stay private.

[Download the Windows x64 portable preview v0.3.0](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.3.0)

| Light theme | Uploading in dark theme |
| --- | --- |
| ![MinioDropLink in light mode, showing the upload drop zone and selected template](docs/images/v0.3-home-light.png) | ![MinioDropLink in dark mode, showing queued files, upload progress, and transfer speed](docs/images/v0.3-upload-dark.png) |

<sub>Actual Windows renders from v0.3.0 with synthetic files and a sample template.</sub>

## Quick start

1. Download `MinioDropLink-v0.3.0-windows-x64.zip` from the [release page](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.3.0). Extract it and run `MinioDropLink.exe`. Keep `mc.exe` and `MinioDropLink.exe.config` next to it. No installation or PATH changes are needed.
2. Open Settings and enter the **upload endpoint**, **HTTPS endpoint for download links**, access and secret keys, bucket, and optional object prefix. Save these as a named template.
3. Drop files into the window or click the upload icon to browse. If the app is in the foreground, it copies successful links when the batch finishes. In the background it leaves the clipboard alone; use the copy icon on any completed row when you return.

### Two endpoints, one object store

| v0.3.0 setting | What it does | Example |
| --- | --- | --- |
| Internal upload address (`内网上传地址`) | The S3 API endpoint the app uploads to | `https://storage.example.invalid:9000` |
| Public HTTPS address (`外网 HTTPS 地址`) | The endpoint used to sign download links. Link recipients must be able to reach it. | `https://files.example.invalid` |

Enter only the endpoint host and port, not a bucket, object path, or MinIO Console URL. The download endpoint must preserve the signed host, path, and query string; do not replace the host after signing. Only use HTTP uploads on a trusted, authorized private network; the app asks before proceeding.

## Everyday use and limits

- **A failed file does not stop the batch.** If the upload succeeded but link signing failed, retry that row without uploading again. An interrupted upload may leave an object or unfinished parts.
- **Keep the current session in the tray.** Choose the background close behavior and double-click the tray icon to reopen. Right-click **Exit** stops current work. Reopening does not restore jobs or links. v0.3.0 is portable and does not register login startup.
- **Appearance.** The app follows the Windows app theme by default. In Settings, you can fix it to Light or Dark.
- **Credentials and links.** Only templates and preferences are saved; template credentials are protected with Windows DPAPI for the current user. Use least-privilege credentials. Anyone holding a valid signed link can use it until it expires.
- **Scope.** Multiple files are supported; folders, interrupted-upload resume, and STS session credentials are not.

## Verify and build

Compare the downloaded ZIP with the SHA-256 published alongside it:

```powershell
Get-FileHash .\MinioDropLink-v0.3.0-windows-x64.zip -Algorithm SHA256
```

Building requires Windows x64, Visual Studio Build Tools, and the .NET Framework 4.8 Targeting Pack. Running the portable app does not require developer tools. Packaging also requires Go.

```powershell
powershell -NoProfile -File .\scripts\build.ps1 -Test
powershell -NoProfile -File .\scripts\package.ps1
```

Windows CI exercises the app with synthetic data and checks progress from pinned upstream `mc` against a local S3 emulator. It does not validate your live MinIO permissions, proxy, or multi-gigabyte transfers. See [LICENSE](LICENSE) for this project, and [third-party notices](THIRD-PARTY-NOTICES.md) and the corresponding source on the release page for bundled `mc`.
