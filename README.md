# 云析 YunX for macOS

云析是 [YunX Android](https://github.com/CYQawa/YunX) 的原生 macOS 移植版。它可以解析网盘分享、视频和图集，管理已登录的个人网盘，并把直链、HLS 和磁力任务统一加入下载队列。

## 安装

需要 Apple Silicon Mac 和 macOS 14 Sonoma 或更高版本。打开 `YunX-0.1.0-macOS-arm64.dmg`，把 `YunX.app` 拖入「应用程序」，再从「应用程序」打开。DMG 内含磁力下载所需的 Gopeed 辅助程序。0.1.0 使用 Apple Development 签名，尚未经过 Apple 公证。 [GitHub Releases](https://github.com/GuZhengSVT/YunX-macOS/releases)

## 使用

| 操作 | 入口 |
| --- | --- |
| 解析网盘分享、口令、视频、图集或 GitHub 链接 | 在「链接解析」中粘贴原始链接或分享文案。需要时补填提取码，然后点「立即解析」。 |
| 登录并管理个人网盘 | 在「网盘与账号」中选择平台和账号。浏览、下载、上传、移动与分享等操作以平台和账号实际权限为准。 |
| 下载 HTTP(S) 直链、HLS 或磁力 | 按 `⌘D` 打开手动下载，填写链接并加入队列。在「下载管理」中暂停、继续或打开已完成文件的位置。 |
| 更改下载目录 | 打开「设置 → 下载与引擎」。默认目录为 `~/Downloads/YunX`。 |
| 导入 Android `.yunx` 账号备份 | 按 `⇧⌘I`，选择「导入备份」和文件。加密备份需要原口令。确认账号和冲突处理方式后导入。支持 V1、V2 加密和明文格式。 |
| 重新解析已保存的分享 | 解析后将链接加入「收藏夹」，下次可以从收藏夹打开。剪贴板识别可在「设置 → 界面与行为」关闭。 |

## 平台与限制

- 网盘适配包括夸克、UC、迅雷、百度、139、123、115、光鸭、蓝奏云及蓝奏云优享版。
- 视频与图集适配包括抖音、快手、微博、AcFun、哔哩哔哩、小红书和 Pixiv。部分资源需要登录。Pixiv Ugoira 动图当前不支持。
- 通用 HLS 使用 HTTPS，当前支持非加密且不使用字节范围分片的播放列表。
- [首发平台验收矩阵](docs/release-acceptance.md)列出了各平台的真实服务验收场景。[打包与测试记录](docs/packaging-and-testing.md)列出了本次实际完成的检查。

## 从源码构建

在 Apple Silicon Mac 上准备带 Swift 6 的 Xcode 工具链和 Go 1.27 或更新版本。在项目根目录执行以下命令。

```bash
bash scripts/build_gopeed_helper.sh
swift test --build-system native
bash scripts/build_app.sh
bash scripts/package_dmg.sh
```

应用与磁盘镜像位于 `build/YunX.app` 和 `build/YunX-0.1.0-macOS-arm64.dmg`。签名、公证及验收命令见[打包与测试记录](docs/packaging-and-testing.md)。

## 上游与许可证

macOS 项目沿用 [AGPL-3.0](LICENSE)。Swift 移植参考 CYQawa 与贡献者的 Android 版提交 [`0a651c4`](https://github.com/CYQawa/YunX/commit/0a651c4)，各移植模块的文件头记录对应的上游实现。macOS 图标直接使用该版本的 [Android 默认启动图标](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/res/drawable/icon.png)生成。

`YunXGopeedHelper` 是独立的磁力辅助进程，包装代码位于 [Helper/YunXGopeedHelper](Helper/YunXGopeedHelper/)，通过本机回环接口与应用通信。它使用 GopeedLab 与贡献者的 [Gopeed 源码提交 `80049500b272`](https://github.com/GopeedLab/gopeed/tree/80049500b27232b39574ff95db58e17186cfaec4)。模块版本和依赖校验值见 [go.mod](Helper/YunXGopeedHelper/go.mod) 与 [go.sum](Helper/YunXGopeedHelper/go.sum)。[Gopeed GPL-3.0 许可证](licenses/GPL-3.0-gopeed.txt)与项目许可证一同放入应用包的 `Contents/Resources/Licenses`。
