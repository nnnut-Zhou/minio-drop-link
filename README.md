# MinioDropLink

[English](README.en.md) · [![Windows build](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml/badge.svg?branch=main)](https://github.com/nnnut-Zhou/minio-drop-link/actions/workflows/windows-smoke.yml) · [Apache-2.0](LICENSE)

**给 Windows 的轻量 MinIO 拖放工具。** 通过一个 S3 地址上传文件，用另一个 S3 地址为同一对象签出 **24 小时下载链接**。桶可以保持私有。

[下载 Windows x64 便携预览版 v0.3.0](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.3.0)

| 浅色主界面 | 暗色上传中 |
| --- | --- |
| ![Windows 上浅色主题的上传入口和目标模板](docs/images/v0.3-home-light.png) | ![Windows 上暗色主题的任务列表、上传进度和传输速度](docs/images/v0.3-upload-dark.png) |

<sub>v0.3.0 Windows 实际渲染截图，使用合成文件和示例模板。</sub>

## 三步开始

1. 从 [Release](https://github.com/nnnut-Zhou/minio-drop-link/releases/tag/v0.3.0) 下载 `MinioDropLink-v0.3.0-windows-x64.zip`，解压后运行 `MinioDropLink.exe`。把随包的 `mc.exe` 和 `MinioDropLink.exe.config` 留在同一目录。不需要安装或修改 PATH。
2. 打开设置，填写**上传地址**、**下载链接使用的 HTTPS 地址**、访问密钥、Bucket 和可选对象前缀，命名后保存模板。用下表核对两种地址。
3. 拖入文件，或点击上传图标选择文件。前台完成后会复制成功链接；后台不动剪贴板，返回窗口可点击文件行末的复制图标。

### 两个地址，指向同一套存储

| v0.3.0 字段 | 用途 | 示例 |
| --- | --- | --- |
| 内网上传地址 | 本机实际上传文件的 S3 API 入口 | `https://storage.example.invalid:9000` |
| 外网 HTTPS 地址 | 生成下载链接时签名用的 S3 API 入口，接收方也要能访问它 | `https://files.example.invalid` |

两个地址都只填域名和端口，不带 Bucket 或路径，也不是 MinIO Console。下载端点需保留签名请求的域名、路径和查询串；生成链接后不能再替换域名。上传使用 HTTP 时，软件会先确认；只应在可信且获准的内网这么用。

## 日常使用与边界

- **失败不挡住其他文件。** 文件已上传但签名失败时，可点击该行重试签名，不会重新上传。上传结果未确认时不要假设远端什么都没留下。
- **后台处理。** 将关闭行为设为「转入后台」可继续本次任务，双击托盘图标回到窗口。右键托盘「退出」会停止任务；重开不会恢复队列或链接。v0.3.0 是便携版，不注册登录启动。
- **外观。** 默认跟随 Windows 的应用模式，可在「设置 → 外观」固定为浅色或暗色。
- **保护凭据和链接。** 仅模板和偏好持久化，凭据由当前 Windows 用户的 DPAPI 保护。使用最小权限密钥；能拿到有效链接的人可在有效期内下载。
- **适用范围。** 支持选择多个文件，不处理目录、不做断点续传，也暂不支持 STS 会话凭据。

## 校验与开发

用发布页配套的 `.sha256` 对照下载文件的 SHA-256：

```powershell
Get-FileHash .\MinioDropLink-v0.3.0-windows-x64.zip -Algorithm SHA256
```

构建需要 Windows x64、Visual Studio Build Tools 和 .NET Framework 4.8 Targeting Pack；运行便携包无需开发工具。打包另需 Go。

```powershell
powershell -NoProfile -File .\scripts\build.ps1 -Test
powershell -NoProfile -File .\scripts\package.ps1
```

Windows CI 用合成数据验证窗口和队列，并使用固定版官方 `mc` 连本地模拟 S3 测试上传进度。未替你的真实 MinIO 验证权限、代理或大文件。项目许可见 [LICENSE](LICENSE)；打包的 `mc` 按其自身许可分发，见[第三方说明](THIRD-PARTY-NOTICES.md)和 Release 中的对应源码。
