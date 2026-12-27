# MinioDropLink · MinIO 文件上传工具

[English](README.en.md) · [Apache-2.0](LICENSE)

轻量级 Windows MinIO 图形客户端。拖拽文件即可上传到 MinIO（S3 对象存储），并生成可分享的预签名下载链接。支持分别配置上传地址和下载链接地址，适合内网上传、通过另一地址分享文件。

## 下载

**v0.7.0 · Windows x64：** [安装版](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.7.0/MinioDropLink-v0.7.0-windows-x64-setup.exe) · [便携版](https://github.com/nnnut-Zhou/minio-drop-link/releases/download/v0.7.0/MinioDropLink-v0.7.0-windows-x64.zip) · [发布说明与 SHA-256](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.7.0)

![MinioDropLink：浅色与暗色迷你窗口（Windows 合成示例）](docs/images/miniodroplink-home-v060.png)

## 快速上手

1. 安装后启动，或解压便携 ZIP，保留同目录的 `mc.exe` 再运行 `MinioDropLink.exe`。两种版本都需要 Microsoft Edge WebView2 Runtime。
2. 添加模板，填写上传和下载链接的 S3 地址、访问密钥、秘密密钥和桶名。
3. 拖入文件，从完成记录右侧复制链接。链接默认有效 7 天；历史记录支持日期范围和每日上传热力图。
