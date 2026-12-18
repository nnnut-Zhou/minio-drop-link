# MinioDropLink

Windows x64 小工具：从内网往 MinIO 上传文件，再用外网 S3 域名为同一个对象生成 **24 小时下载链接**。桶保持私有。

## 使用

1. 从发布包解压到普通文件夹，保留 `MinioDropLink.exe`、`MinioDropLink.exe.config` 和随包的 `mc.exe` 在一起。无需安装，不依赖 PATH，不在运行时下载工具。
2. 填写内网上传地址（如 `https://storage.lan:9000`）、外网 HTTPS 签名地址（如 `https://files.example.com`）、访问密钥、秘密密钥、Bucket 和可选前缀。地址必须是同一套存储的两个 S3 API 入口，不是 MinIO Console，也不带 Bucket 或路径。可以保存设置。
3. 拖入一个或多个文件，或“选文件”后点“开始上传”。上传成功才签名并复制；多文件会把本批成功链接按行复制。签名失败可选中已上传文件点“仅重新签名”，不用再传。

外网 S3 入口需要能从本机访问，并保留签名请求的域名、路径和查询串。用同一套最小权限密钥：内网上传需要对象写入和正常的 multipart 操作（大文件），外网签名需要读/查询目标对象和定位桶。没有通过 TLS 的内网 HTTP 只在可信且获准的网络里使用；公网上必须 HTTPS，并验证证书。知道有效链接的人即可下载，不要公开转发。工具不会调整桶权限。

文件直接交给原版 `mc.exe`，不整文件读入界面进程；同名文件也会放到随机 ID 子目录，例如 `reports/2a…/日报.zip`。取消不会删除服务端文件，也不承诺跨进程断点续传；中途取消有可能留下未完成的 multipart 分片，由管理员的生命周期规则处理。把同一文件重新拖入会生成新对象。首版限文件，不递归上传目录；不支持 STS 会话凭据或含冒号的秘密密钥。

凭据在当前 Windows 账号的设置中以 DPAPI 保护，不放命令行或日志；仅通过子进程环境交给 `mc.exe`。签名链接只留在本次窗口和剪贴板。上游 `mc` 会写临时分享记录，工具为每步使用只有当前账号可访问的独立临时目录并清理；异常退出后重新启动会尝试清理遗留目录。上传列表和仅重签操作不跨重启保存。

## 开发、测试与打包

构建需要 Windows x64、Visual Studio Build Tools（Roslyn）和 .NET Framework 4.8 Targeting Pack。运行发布包只用系统 .NET Framework 4.8/4.8.1，不需开发工具。

```powershell
powershell -NoProfile -File .\scripts\build.ps1 -Test
```

测试运行假的本地 `mc.exe`，不访问网络：检查 Windows 参数往返、Unicode 文件名、内外 alias、同对象签名、错误链接拦截、取消、临时目录清理和 DPAPI。并编译真实 WinForms 入口。真实 MinIO 的权限、反向代理和大文件仍要在获准环境验收。

```powershell
powershell -NoProfile -File .\scripts\package.ps1
```

打包另外需要 Go（与上游 `go.mod` 相容），只在构建机联网：下载官方固定版本的 `mc.exe` 并匹配固定 SHA-256，再打包同一提交的上游及 Go 依赖源码。发布时把应用 ZIP、对应源码 ZIP 和各自 SHA-256 一起提供；请勿只重新分发 `mc.exe` 或只发应用 ZIP。参见 [第三方说明](THIRD-PARTY-NOTICES.md)。
