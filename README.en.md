# MinioDropLink

[简体中文](README.md) · [![Windows build](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml/badge.svg?branch=main)](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml) · [Apache-2.0](LICENSE)

**A lightweight Windows drop zone for MinIO.** Upload through one S3 endpoint and create a download link for the same object through another, without making your bucket public. Links use the upstream `mc` default expiry (seven days).

[Windows x64 downloads](https://github.com/nnnut-Zhou/minio-drop-link/releases) · **This guide covers v0.5.0**

## Quick start

1. Install for your Windows user using `*-setup.exe` (no administrator rights required), or extract the portable ZIP and run `MinioDropLink.exe`. Keep `mc.exe` beside the portable app. Both require Microsoft Edge WebView2 Runtime and leave PATH alone. The unsigned installer may trigger a Windows security prompt.
2. On first launch, add a template. Enter the upload and download link addresses, access and secret keys, bucket, and optional object prefix, then save the named template.
3. Drop files into the app or click the upload area to select them. Uploads run in order; use the title-bar upload icon to see progress. Copy links from completed rows. Background transfers do not change your clipboard.

## Two endpoints, one object

| Setting | Purpose | Example |
| --- | --- | --- |
| Upload address | The S3 API endpoint your computer uploads to | `https://storage.example.invalid:9000` |
| Download link address | The S3 API endpoint used in links; recipients must be able to reach it | `https://files.example.invalid` |

Enter the scheme, host, and optional port only, not a bucket, path, or MinIO Console URL. Do not change the signed host, path, or query string. Use plain HTTP only on a trusted, authorized private network. The app does not downgrade HTTPS to HTTP.

## Everyday use

- **Templates and history:** Drag-and-drop uses the current template; the installed File Explorer action uses the explicitly selected default template (on Windows 11, look under **Show more options** if needed). Expand recent records to reach full history. A history row with a known source can locate the original file in File Explorer.
- **Tray and sign-in:** Background mode continues the current queue. Exiting stops the queue; restarting does not resume it. Completed links remain in history. Launch at sign-in is optional and available in the installed edition only. Installed and portable copies share local settings under the same Windows account; they are not separate instances.
- **Privacy:** Store least-privilege credentials. Template credentials and history are protected locally by Windows DPAPI for the current user. Treat an active signed link like a temporary access credential.

## Verify and build

Compare the package with the companion SHA-256 file:

```powershell
Get-FileHash .\MinioDropLink-v0.5.0-windows-x64-setup.exe -Algorithm SHA256
```

Source builds use Node.js, Rust, MSVC build tools and Tauri on Windows; complete packaging also uses Inno Setup and Go. See the [Tauri workflow](.github/workflows/tauri-windows.yml). This version uses an opaque window without experimental frosted glass. See the [third-party notices](THIRD-PARTY-NOTICES.md) and corresponding source on the release page for bundled `mc`.
