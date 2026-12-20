# MinioDropLink

[English](README.en.md) · [![Windows build](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml/badge.svg?branch=main)](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml) · [Apache-2.0](LICENSE)

**给 Windows 的轻量 MinIO 拖放工具。** 通过一个 S3 地址上传文件，再用另一个 S3 地址为同一个对象生成下载链接，桶可以保持私有。下载链接使用官方 `mc` 的默认有效期（7 天）。

[下载 Windows x64 版](https://github.com/nnnut-Zhou/minio-drop-link/releases) · **本文适用于 v0.5.0**

## 三步开始

1. 选择 `*-setup.exe` 安装到当前用户（不需要管理员权限），或解压 Windows x64 便携 ZIP 后运行 `MinioDropLink.exe`。便携版请保留同目录的 `mc.exe`。两种都需要 Microsoft Edge WebView2 Runtime，不用更改 PATH。安装包未签名，Windows 可能显示安全提示。
2. 首次启动选择「添加上传模板」。填入上传地址、下载链接地址、访问密钥、秘密密钥、Bucket 和可选对象前缀，保存为一个模板。
3. 拖入文件或点击上传框选择文件。上传按顺序进行，点标题栏的上传图标看进度。已完成记录可单独复制链接；后台不会覆盖剪贴板。

## 两个地址，一份文件

| 字段 | 用途 | 示例 |
| --- | --- | --- |
| 上传地址 | 本机实际上传文件的 S3 API 入口 | `https://storage.example.invalid:9000` |
| 下载链接地址 | 签发下载链接的 S3 API 入口，接收方也必须能访问 | `https://files.example.invalid` |

两个地址都填协议、主机及可选端口，不带 Bucket 或路径，也不是 MinIO Console。生成链接后不能改签名使用的域名、路径或查询串。只在可信且获准的内网使用明文 HTTP；软件不会自动从 HTTPS 降级。

## 常用操作

- **模板和历史：** 首页拖放使用当前模板；安装版的资源管理器右键上传使用预先设定的默认模板（Windows 11 可能需点「显示更多选项」）。首页下方可展开最近记录并进入完整历史；右键有源路径的历史记录可在本机资源管理器中定位。
- **后台和启动：** 转入后台会继续当前队列，双击托盘图标恢复。真正退出会停止任务，重开不续传；历史中已完成的链接仍保留。登录时启动仅安装版支持，默认关闭。安装版和便携版在同一 Windows 账户下共享本地配置，不是隔离的两个实例。
- **存储与安全：** 模板凭据和历史保存在当前 Windows 用户本地，并由 DPAPI 保护。使用最小权限密钥。有效下载链接视同临时访问权限，请勿公开分享给无关人员。

## 校验与构建

下载后将 SHA-256 与随包的 `.sha256` 核对，例如：

```powershell
Get-FileHash .\MinioDropLink-v0.5.0-windows-x64-setup.exe -Algorithm SHA256
```

Windows 源码构建使用 Node.js、Rust、MSVC 构建工具和 Tauri；完整打包还使用 Inno Setup 和 Go。Windows CI 的命令见 [Tauri 工作流](.github/workflows/tauri-windows.yml)。本版使用实底窗口，不包含实验性磨砂。便携版及安装版的官方 `mc` 随包分发，许可证及对应源码见[第三方说明](THIRD-PARTY-NOTICES.md)和 Release。
