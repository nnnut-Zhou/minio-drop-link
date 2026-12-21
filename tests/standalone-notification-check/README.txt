MinioDropLink · Windows 系统通知自检（独立，不安装）

用途：在你已经用通知预览、但没有看到通知的那台 Windows 10/11 x64 上，读取本机的应用通知身份和 WinRT 状态。不运行软件、不重新上传。请保留当时正在测试的预览安装件；如果已换回正式版，先告诉我们，不用重装。

1. 完整解压，双击 MinioDropLink-NotificationCheck.exe。默认只读；不会发通知或改通知设置。
2. 将窗口中 install、shortcut、notifier、setting 和 app_history 等状态回传。不必发截图、Windows 用户名、文件名、路径、链接或密钥。
3. 这个版本不会提交任何测试通知；状态仅帮助区分 Windows 识别、设置和应用回调问题。

工具不联网、不读取 MinioDropLink 的配置、历史、上传记录、剪贴板或凭据。不需要管理员；不修改注册表或系统策略。如果设备安全策略拦截，不要关闭安全防护。

Windows 10 的通知中心用 Win+A 或任务栏通知图标打开。自检只查询本应用是否有历史，不读取旧通知的标题或正文。
