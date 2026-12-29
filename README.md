# 云析 YunX for macOS

云析是 [YunX Android](https://github.com/CYQawa/YunX) 的原生 macOS 移植版。它可以解析网盘分享、视频和图集，管理已登录的个人网盘，并把直链、HLS 和磁力任务统一加入下载队列。

**Android 同步进度**　macOS [v0.2.1](https://github.com/GuZhengSVT/YunX-macOS/releases/tag/v0.2.1) 已同步至 Android [v1.3.1](https://github.com/CYQawa/YunX/releases/tag/v1.3.1) 发布后的 `master` 提交 [`ae85eb0`](https://github.com/CYQawa/YunX/commit/ae85eb0354f12835edeb3ed219dff316bfadeb43)，比该发布标签多 [28 个提交](https://github.com/CYQawa/YunX/compare/v1.3.1...ae85eb0)。本次新增微信公众号解析、B 站多 P 和小红书画质选择，并修复新版蓝奏云分享页解析。

## 安装

需要 Apple Silicon Mac 和 macOS 14 Sonoma 或更高版本。打开下载的 arm64 DMG，把 `YunX.app` 拖入「应用程序」，再从「应用程序」打开。DMG 内含 Gopeed 辅助程序，用于磁力下载，也可用于普通 HTTP(S) 直链。各版本的下载、签名及公证状态见发布说明。 [GitHub Releases](https://github.com/GuZhengSVT/YunX-macOS/releases)

## 使用

| 操作 | 入口 |
| --- | --- |
| 解析网盘分享、口令、视频、图集或 GitHub 链接 | 在「链接解析」中粘贴原始链接或分享文案。需要时补填提取码，然后点「立即解析」。 |
| 菜单栏快捷解析 | 点菜单栏的云朵下载图标，粘贴链接即可解析。可以直接下载单项，或在主窗口继续浏览目录、预览和批量下载。 |
| 解析微信公众号文章 | 粘贴文章分享链接，查看可下载的封面、正文图片和内嵌视频。也支持微信图片、视频和视频号签名直链。 |
| 切换分 P 或画质 | 在结果页选择 B 站分 P 或小红书清晰度，点播放按钮预览。可下载当前项，或点「多选」勾选要下载的项目。 |
| 调整图集与文件名显示 | 在「设置 → 界面与行为」切换连续滚动或每页 10 张，也可以让长文件名显示最多 3 行。 |
| 查找解析历史 | 按 `⌘5`，按来源筛选或搜索标题、作者、平台和链接。双击再次解析，点击书签按钮收藏。按住 ⌘ 或 ⇧ 多选后可批量删除。 |
| 登录并管理个人网盘 | 在「网盘与账号」中选择平台和账号。用内嵌网页登录时，云析会自动验证并保存登录状态。也可点击窗口右下角的保存按钮，查看缺少的登录信息或立即重试。 |
| 下载 HTTP(S) 直链、HLS 或磁力 | 按 `⌘D` 打开手动下载，填写链接并加入队列。在「下载管理」中暂停、继续、用默认应用打开已下载的媒体，或在 Finder 中显示。 |
| 更改下载目录 | 打开「设置 → 下载与引擎」。默认目录为 `~/Downloads/YunX`。可选按类型分到「图片」「影片」「音乐」中的 YunX 文件夹。自定义目录优先。 |
| 切换直链下载引擎 | 在「设置 → 下载与引擎」选择内置下载器或 Gopeed。默认使用内置下载器，已交给 Gopeed 的任务沿用原引擎续传。 |
| 导入 Android `.yunx` 账号备份 | 按 `⇧⌘I`，选择「导入备份」和文件。加密备份需要原口令。确认账号和冲突处理方式后导入。支持 V1、V2 加密和明文格式。 |
| 重新解析已保存的分享 | 解析后将链接加入「收藏夹」，下次可以从收藏夹打开。剪贴板识别可在「设置 → 界面与行为」关闭。 |
| 后台下载通知 | 在「设置 → 界面与行为」打开通知并授予系统权限。点击完成或失败通知会回到「下载管理」。还可设置在菜单栏显示下载总速度，或在下载期间阻止 Mac 自动睡眠。 |

解析历史默认保存在本机，最多保留 200 条成功解析的网盘分享、视频、图集和 GitHub 资源。同一资源再次解析后会更新原记录。历史包含分享提取码，不保存下载请求头、网盘会话或媒体直链。可在「设置 → 界面与行为」关闭记录，在「解析历史」清空已有记录。清空历史不会移除收藏和下载。

## 平台与限制

- 网盘适配包括夸克、UC、迅雷、百度、139、123、115、光鸭、蓝奏云及蓝奏云优享版。
- 夸克、UC、百度、139、115、哔哩哔哩和小红书共用网页登录流程。每次打开登录窗口都会创建独立的临时会话，关闭窗口后不会保留未保存的网页登录信息。验证成功的凭据存入 macOS 钥匙串。
- 百度网盘登录需要 BDUSS 和网盘域的 STOKEN。旧账号缺少其中一项时请重新登录。下载默认走 HTTPS CDN，可在「设置 → 下载与引擎」开启实验性 P2P，预览和复制链接始终使用 HTTPS。应用确认关闭上传后才尝试连接节点，未覆盖或校验失败的分片回退 CDN。节点发现使用 HTTP，节点可见 IP 和资源标识，分片校验不能保证节点可信。
- 视频与图集适配包括抖音、快手、微博、AcFun、哔哩哔哩、小红书、Pixiv 和微信公众号。部分资源需要登录。Pixiv Ugoira 动图当前不支持。
- 公众号免登录，文章短链和含 `__biz` 的长链均可识别。微信视频号分享页无法提供视频直链。已有的签名直链可能过期，不会写入解析历史。文章解析只提取页面公开提供的媒体。
- B 站多 P 逐项取流，跳过失败的分 P 并保留原始编号。小红书按分辨率从高到低排列，同分辨率会标明编码。结果页播放器默认不自动播放。
- 需要账号请求头、代理、限速、多源、GitHub 镜像回退、百度 P2P、HLS 或媒体后处理的任务使用内置下载器。诊断模式下可以在合并分片时记录整文件 SHA-256。
- 实况图默认导出为单文件 Motion Photo。在「设置 → 下载与引擎」可切换为 iQOO Neo9S Pro+ 的同名 JPG 和 MP4 配对格式，供导入相应安卓相册使用。两种格式都不保证在 Apple「照片」中显示为实况照片。
- 通用 HLS 使用 HTTPS，当前支持非加密且不使用字节范围分片的播放列表。
- [平台验收矩阵](docs/release-acceptance.md)列出了各平台的真实服务验收场景。[打包与测试记录](docs/packaging-and-testing.md)列出了本次实际完成的检查。

## 从源码构建

在 Apple Silicon Mac 上准备带 Swift 6 的 Xcode 工具链和 Go 1.27 或更新版本。在项目根目录执行以下命令。

```bash
bash scripts/build_gopeed_helper.sh
swift test --build-system native
bash scripts/build_app.sh
bash scripts/package_dmg.sh
```

应用与磁盘镜像位于 `build/YunX.app` 和 `build/YunX-<版本>-macOS-arm64.dmg`。签名、公证及验收命令见[打包与测试记录](docs/packaging-and-testing.md)。

## 上游与许可证

macOS 项目沿用 [AGPL-3.0](LICENSE)。初版移植基于 CYQawa 与贡献者的 Android 版 [`0a651c4`](https://github.com/CYQawa/YunX/commit/0a651c4)。macOS 0.2.0 [同步至 `efed58f`](https://github.com/CYQawa/YunX/compare/0a651c4...efed58f)，0.2.1 [同步至 `ae85eb0`](https://github.com/CYQawa/YunX/compare/efed58f...ae85eb0)。macOS 图标由 [Android 默认启动图标](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/res/drawable/icon.png)生成。

`YunXGopeedHelper` 是独立的下载辅助进程，包装代码位于 [Helper/YunXGopeedHelper](Helper/YunXGopeedHelper/)，通过本机回环接口与应用通信。它使用 GopeedLab 与贡献者的 [Gopeed 源码提交 `80049500b272`](https://github.com/GopeedLab/gopeed/tree/80049500b27232b39574ff95db58e17186cfaec4)。模块版本和依赖校验值见 [go.mod](Helper/YunXGopeedHelper/go.mod) 与 [go.sum](Helper/YunXGopeedHelper/go.sum)。[Gopeed GPL-3.0 许可证](licenses/GPL-3.0-gopeed.txt)与项目许可证一同放入应用包的 `Contents/Resources/Licenses`。
