# 第三方组件说明

MinioDropLink 是独立 Windows 程序，通过进程调用没有修改的 MinIO Client (`mc.exe`)。本项目的 Apache-2.0 不替代 `mc.exe` 的许可。

- MinIO Client (`mc`)：MinIO 作者，GNU Affero General Public License v3，随包 `MC-LICENSE.txt`。
- 官方固定发行版：[RELEASE.2025-08-13T08-35-41Z](https://github.com/minio/mc/releases/tag/RELEASE.2025-08-13T08-35-41Z)
- 官方 Windows AMD64 可执行文件的 SHA-256：`c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157`
- 对应源码提交：[7394ce0dd2a80935aded936b09fa12cbb3cb8096](https://github.com/minio/mc/tree/7394ce0dd2a80935aded936b09fa12cbb3cb8096)
- 配套源码文件：`mc-RELEASE.2025-08-13T08-35-41Z-corresponding-source.zip`，由构建脚本生成，包含上游源码、构建脚本、Go 依赖源码和上游许可。分发便携二进制包时，请从相同发布位置免费提供该文件和校验值；缺少对应源码时不要发布打包产物。

本项目不跟踪 `mc.exe`、凭据、构建产物或打包产物。MC_HOST 解析及 `share download` JSON 行为针对上述固定版本实现。


## GitHub 项目链接图标

仅项目主页入口使用 [GitHub Octicons 的 Mark GitHub](https://github.com/primer/octicons/blob/main/icons/mark-github-16.svg)，遵循 [MIT 许可证](https://github.com/primer/octicons/blob/main/LICENSE)。

MIT License

Copyright (c) 2026 GitHub Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:
The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.
THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
