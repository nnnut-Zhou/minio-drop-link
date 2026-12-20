# MinioDropLink

[简体中文](README.md) · [Apache-2.0](LICENSE)

Drag files into this Windows app to upload them to MinIO and create download links through a separate address.

**v0.5.1 · Windows x64:** [Installer](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.5.1/MinioDropLink-v0.5.1-windows-x64-setup.exe) · [Portable ZIP](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.5.1/MinioDropLink-v0.5.1-windows-x64.zip) · [Release notes and SHA-256](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.5.1)

![MinioDropLink v0.5.0: light compact window and dark expanded history (synthetic examples)](docs/images/miniodroplink-v0.5.0-ui.png)

1. Install the app, or extract the portable ZIP and run `MinioDropLink.exe`. Keep `mc.exe` next to it. Both editions require Microsoft Edge WebView2 Runtime.
2. Create a template with the two S3 addresses, your access and secret keys, and the bucket name.
3. Drop a file in and copy its link from the completed row. Links expire after seven days by default.
