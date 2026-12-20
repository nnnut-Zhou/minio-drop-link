# MinioDropLink 视觉改进和验收

在 Rust + Tauri/WebView2 + React 工作分支完成。保留主窗口一个明确操作，不增加新的依赖、自动更新服务或远程素材。

| 顺序 | 范围 | 验收 |
|---|---|---|
| 1 | 主窗口真实连续圆角 | Windows HWND 使用 24 DIP 的四次超椭圆，不依赖内卡片遮住矩形窗框。首页和设置均对照两个实际合成背景，检查四角外沿像素、原生窗口区域及鼠标命中。窗体 DPI 变化后重算。 |
| 2 | 纸白 / 灰黑 / 紫色及统一组件 | 浅暗都使用中性主体和紫色强调；组件共用间距、字重、描边、聚焦及禁用状态，不借装饰撑满界面。检查首页、列表、设置、菜单、对话框；错误仍用可辨认的语义色。 |
| 3 | 抽屉式下拉 | 从贴近触发器的一侧展开，通过透明度和短位移辅助识别，退出瞬间停止交互；能在窄窗口向上或向下选边，超长菜单独立滚动。检查 Escape、方向键、快速重开、焦点回归及系统减少动态效果。留实际运行帧，不用手绘补过渡。 |
| 4 | 识别与首次使用 | 折角文件和双链环保留到真实 ICO 的所有尺寸，但上传按钮仍使用动作图标。设置中打开关于，展示运行中程序的版本和固定的项目 / 发布页；空模板显示不提交的端点、桶、前缀示例，真实凭据无示例、无预填。 |
| 5 | Windows 回归和边界 | 可执行程序、便携包、覆盖安装与旧模板读取、托盘、自启、mc 上传、UIA 原生键盘和鼠标。Windows Runner 及编程 DPI 不能替代实机混合屏 DPI、Explorer 或实际注销重登。 |

## 参考与取舍

- [Apple 的 continuous corner 概念](https://developer.apple.com/documentation/quartzcore/calayercornercurve/continuous)启发曲率逐渐变化。不是复制 Apple 曲线或拷贝标志。Windows 原生区域遵循 [SetWindowRgn](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-setwindowrgn)；原生区域按设备像素取样，内部 WebView 描边负责柔和视觉边缘。
- Windows 11 22621 起标准系统形状可以尝试系统 [Desktop Acrylic](https://learn.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwm_systembackdrop_type)。首轮 Runner 证实启用这层底材时四个裁剪掉的 HWND 角仍呈灰色，尽管鼠标能穿过；因此自定义形状默认用不透明纸白 / 灰黑，不让底材覆盖窗外，也不使用手绘模糊冒充桌面材质。关闭透明、高对比、远程会话或系统拒绝时也应有不透明背景。两个合成底色只能验证裁形，不能证明 Acrylic。
- [Fluent 2 Motion](https://fluent2.microsoft.design/motion)的短、自然、有目的动效；[Radix Select](https://www.radix-ui.com/primitives/docs/components/select)的锚点、可用高度和键盘思路。实现自身的轻量定位，不引入组件库。依照[使用实际界面验证设计](https://developers.openai.com/blog/designing-delightful-frontends-with-gpt-5-4)，检视打开/关闭和异常状态，不只看静态首页。
- 品牌源文件：`web/brand.svg`。跟踪的 `src-tauri/icons/icon.ico` 用 `python scripts/generate-tauri-brand-icons.py --out-dir <新目录>` 从同一 SVG 生成（需 Inkscape 与 Pillow）；常规构建直接使用通过格式校验的 ICO，不要求安装这两个工具。

便携版和同 Windows 用户的安装版仍共用原有设置文件，不要把“便携”理解为数据隔离。Windows CI 测试旧文件可读，不承诺旧版能回读新版本写过的文件。

## 链接、桶检查与历史

- 过期策略显示 `默认（7 天）`。它不传 `--expire`；同一版本的 MinIO 官方 mc 实测生成 `X-Amz-Expires=604800`。可显式选择 1–7 天，后台按内置 mc 的边界校验。签名的预计最晚到期应与凭据、桶策略或对象寿命分开理解。
- 查看规则是用户主动触发的只读操作；不修改匿名策略，不自动跟随重定向，不把看不见的规则当作不存在。读取 URL 时间可以离线进行。「验证下载」才对相符的原始 HTTPS 地址发起限时 GET，尝试请求一个字节且仅读响应头；403、404 不是签名到期的证据。
- 历史只记录已经生成的链接；当前上传队列继续使用内存，不会重启恢复。完成记录以 Windows CurrentUser DPAPI 分条加密，保存生成时的模板名、文件名、时间和原签名到期；不重复存密钥。最近五条与所有历史是独立视图；日期按本地日历，模板用当时的名称。保存失败不影响已生成链接在当前队列中的复制。记录的手动验证结果只描述当时的访问状况。
