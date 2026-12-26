# MinioDropLink · MinIO Upload Client for Windows

[简体中文](README.md) · [Apache-2.0](LICENSE)

A lightweight Windows GUI client for MinIO (S3 object storage). Drag and drop files to upload them and generate shareable presigned download links. Separate upload and download-link endpoints support uploading over an internal network and sharing through another address. The app interface is in Simplified Chinese.

## Download

**v0.5.2 · Windows x64:** [Installer](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.5.2/MinioDropLink-v0.5.2-windows-x64-setup.exe) · [Portable ZIP](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.5.2/MinioDropLink-v0.5.2-windows-x64.zip) · [Release notes and SHA-256](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.5.2)

![MinioDropLink v0.5.0: light compact window and dark expanded history (synthetic examples)](docs/images/miniodroplink-v0.5.0-ui.png)

## Quick start

1. Install the app, or extract the portable ZIP and run `MinioDropLink.exe`. Keep `mc.exe` next to it. Both editions require Microsoft Edge WebView2 Runtime.
2. Create a template with the two S3 addresses, your access and secret keys, and the bucket name.
3. Drop a file in and copy its link from the completed row. Links expire after seven days by default.
