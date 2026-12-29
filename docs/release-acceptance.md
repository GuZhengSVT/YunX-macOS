# YunX 平台验收矩阵

首发基于 Android `0a651c4`，本次对照 [`ae85eb0`](https://github.com/CYQawa/YunX/compare/efed58f...ae85eb0) 追加微信公众号和多媒体场景，共 10 家网盘和 8 家视频与图集平台。下表列出建议验收场景，真实服务的实测范围以当次记录为准。

早期候选包的实测结果、复现命令和正式分发待验项见[打包与测试记录](packaging-and-testing.md)。

## 覆盖原则

建议为每个平台保留至少一个成功的端到端用例，记录测试日期、样本类别、登录状态和结果。通用验证覆盖下载文件完整性、暂停／继续、断网处理和 Finder 中的文件。第三方服务故障与应用回归分别记录。

首发另需覆盖 Android 已有的个人网盘文件管理。个人网盘的权限、文件或目录类型及单选或多选场景应按每个平台实际提供的操作核对。建议用测试目录验证成功、拒绝和部分失败后的列表状态，涉及删除或覆盖的场景仅用测试文件。 [Android 个人网盘操作](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/screens/CloudDriveScreen.kt#L429)

## 建议验收场景

| 平台 | 首轮验收场景 |
| --- | --- |
| 蓝奏云、蓝奏云优享版 | 各有成功分享用例。以蓝奏云覆盖游客访问、提取码缺失／错误／正确、重复声明及空占位下载参数，以及目录内下载。 |
| 夸克、115、光鸭 | 各有成功分享用例。覆盖登录和各自支持的兜底转存，验证系统生成的临时内容与用户主动转存的内容分别处理。 |
| 迅雷、百度 | 各有成功分享用例。覆盖登录、转存取链、清理时序和最终文件。迅雷增加真实的验证流程。 |
| 123、UC、139 | 核对各自的登录门槛。覆盖 123 登录后取链、UC 游客路径、139 浏览分享目录与按需登录下载。 |
| 小红书、抖音、快手、微博 | 各有成功作品用例。小红书验证多码流去重、分辨率排序、同分辨率区分编码、最高画质与单项下载。图集验证连续滚动、每页 10 张、跨页选择和全局序号。 |
| AcFun、哔哩哔哩 | 覆盖 AcFun 的 HLS 预览与下载。哔哩哔哩覆盖游客普通画质、登录后双轨预览与合轨、多 P 选择和某一 P 失败时的编号及提示。 |
| 微信公众号 | 免登录解析短链和长链。检查横版与方形封面、原图去重、图片消息和内嵌视频，校验媒体直链的 Referer 及历史排除规则。视频号分享页应给出明确说明。 |
| Pixiv | 覆盖公开作品、适用的手动凭证登录模式，以及不支持的作品类型提示。 |

## 个人网盘的差异

10 家均有个人网盘浏览、文件或文件夹下载、适用的预览、多文件上传、新建文件夹、重命名、移动和删除入口。多文件上传使用文件选择器。蓝奏云的批量分享仅处理首项，移动文件夹会返回不支持。蓝奏云优享版的分享入口会返回不支持。其余平台按各自的有效期、提取码和权限选项验证。 [蓝奏云操作](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/viewmodel/LanzouCloudViewModel.kt#L469) · [蓝奏云优享版分享](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/viewmodel/ILanzouCloudViewModel.kt#L465)

## 扩展下载入口

- 手动 HTTP(S) 直链。验证添加、队列、命名和完成文件。用 `.m3u8`／`.m3u` 样本覆盖通用播放列表路径。 [任务分流](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/download/DownloadManager.kt#L1474)

- GitHub。按 Android 支持的链接类型覆盖仓库、Release、目录或文件，验证解析、文件选择与下载。 [GitHub 解析流程](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/viewmodel/ResolveViewModel.kt#L1408)

- 磁力。覆盖 Gopeed 可用状态、暂停、退出后重开与恢复、磁力解析后的文件名及 Finder 中的输出。以可公开分发的测试内容验证。普通直链分别选择 Gopeed 和内置下载器，覆盖同名并发保存及暂停后重启。账号凭据、合轨、镜像和 P2P 等专用任务应保留在内置下载器。 [Android 引擎判断](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/download/DownloadManager.kt#L808)

## Android 账号导入

用测试账号生成 V1／V2 格式样本，分别覆盖多账号、可用和已过期会话、存在或缺失 GitHub Token，以及错误口令和损坏文件。确认解密失败时已有账户状态保持原样。记录样本类型和结果，避免记录凭证。另核对三个冲突选项的结果，即覆盖当前主账号、添加为辅助账号、跳过已有账号。 [Android 加密格式](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/backup/AuthCrypto.kt#L31) · [认证数据字段](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/backup/AuthBackupManager.kt#L233)

## 书签与剪贴板提示

书签以带提取码的分享链接覆盖保存、分类或查找、重开应用后再次解析、修改和删除。剪贴板覆盖窗口获得焦点时提示新识别的链接、用户接受或忽略、关闭提示以及手动粘贴；接受前保持在本地提示阶段。 [Android 书签入口](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/screens/BookmarkScreen.kt#L188) · [Android 剪贴板入口](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/screens/ResolveScreen.kt#L203)

## macOS 界面与辅助功能

在 macOS 14 Apple Silicon 验证窗口缩放、浅色和深色外观、侧边栏切换、文件多选、上下文菜单及设置入口。用键盘完成粘贴解析、选择文件、暂停或继续任务、在 Finder 中显示。使用 VoiceOver 核对关键按钮名称、焦点顺序、下载进度和错误反馈。在较新的受支持版本抽查原生控件和系统外观。 [Apple macOS 设计指南](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/) · [Apple VoiceOver 指南](https://developer.apple.com/design/human-interface-guidelines/voiceover)

分类保存开启后，核对图片、视频及音频各自的目录，确认自定义目录优先、实况配对不拆分。检查「打开」使用实际保存的媒体文件，「打开位置」可以同时选中配对文件。

## DMG 首发验收

从 GitHub Releases 下载候选 arm64 DMG，在 macOS 14 的 Apple Silicon 环境验证签名、Apple 公证、首次打开、目录写入和普通下载、磁力下载的 Finder 输出。另在较新的受支持版本做启动和日常流程回归。最低系统验收同时覆盖 WKWebView 登录、需登录的媒体预览、B 站合轨和 Gopeed 任务恢复。 [Apple 分发打包指南](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

## 临时转存恢复验收

用隔离的云端测试目录覆盖以下场景：已完成的任务在重启后补清、用户删除任务后继续补清、暂停或可重试任务保留临时项、用户主动转存继续保留、账号过期或待清理对象归属不明确时显示可处理提示。另覆盖取链后即可清理的平台、清理成功但回包丢失、对象已经不存在和用户切换账号。每项检查相邻文件和用户目录保持原样。 [Android 清理回调](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/download/DownloadManager.kt#L572) · [用户主动转存](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/repository/QuarkResolveRepository.kt#L194)

## 来源

- [平台名单](https://github.com/CYQawa/YunX/blob/0a651c4/README.md#L66-L104)

- [网盘分享入口](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/network/ShareLinkParser.kt#L32)

- [媒体解析入口](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/network/video/VideoParsers.kt#L34)
