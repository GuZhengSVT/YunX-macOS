# YunX 原生 macOS 移植规划

本规划已于 2026 年 12 月 5 日获确认。

将 YunX 从 Android 移植为原生 macOS 应用。以 `CYQawa/YunX` 的现有行为为参考，在 `GuZhengSVT/YunX-macOS` 中交付覆盖 Android 主要功能的首个版本。

## 已确认范围

- 原生 macOS 应用。界面和交互以 Apple 的 macOS Human Interface Guidelines 为设计与验收依据。参考 Finder 的文件浏览和批量操作、Safari 的下载反馈、系统设置的分组方式。使用 macOS 原生控件、菜单、快捷键和系统外观，并保留 YunX 自己的视觉标识。 [Apple macOS 设计指南](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/)

- 首版覆盖 Android 主要功能，目标是让用户能在 Mac 上完成原本依赖 Android 版的主要任务。

- 17 个平台全部纳入首发验收。网盘包括夸克、UC、迅雷、百度、139、123、115、光鸭、蓝奏云及蓝奏云优享版。视频和图集包括抖音、快手、微博、AcFun、哔哩哔哩、小红书及 Pixiv。

- 首版按平台移植 Android 已有的个人网盘文件管理。以用户登录后可在 Android 界面执行的操作为基线，覆盖各平台已有的浏览、预览或下载、上传、移动、重命名、分享、删除和批量操作。验收按平台和操作组合执行。 [Android 个人网盘入口](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/screens/DriveScreen.kt#L570)

- 所有已讨论的扩展下载入口纳入首版。包括手动 HTTP(S) 直链、Android 的 GitHub 链接解析与下载、通用 HLS 播放列表（`.m3u8`／`.m3u`）及磁力。哔哩哔哩的 DASH 音视频分轨按平台流程验收。

- 首版支持单向导入 Android 的加密 `.yunx` 认证备份。用户在 Mac 选择文件并输入备份口令，导入可识别的网盘、视频账号和已包含的 GitHub Token。凭证过期时提示重新登录。 [Android 认证备份实现](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/backup/AuthBackupManager.kt#L233)

- 首版保留书签与剪贴板链接提示。书签保存分享链接与已有提取码，支持管理和重新解析。YunX 窗口获得焦点时可提示粘贴新识别的链接，由用户确认后解析，提示可关闭。 [Android 书签行为](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/ui/screens/BookmarkScreen.kt#L188)

## Android 行为基线

上游主要流程是识别分享链接和提取码，按需登录，浏览分享目录或预览视频、图片、音频与文本，再下载到本地并管理任务。已按 Android 提交 `0a651c4` 核对 17 个平台的解析入口。平台实时可用性需在实施阶段验证。 [Android 功能与使用说明](https://github.com/CYQawa/YunX/blob/0a651c4/README.md#L42-L117)

建议先在代表性平台走通账号接入、分享解析、浏览或预览、下载与恢复，再覆盖所有平台。每家至少留一个成功用例，按平台实际能力补充验证登录、提取码、分轨合成或临时转存清理。

[YunX 首发平台验收矩阵](release-acceptance.md)

## 首发分发

首版面向 macOS 14 Sonoma 及以上的 Apple Silicon Mac（`arm64`），通过 GitHub Releases 发布 DMG。正式包使用 Developer ID 签名并完成 Apple 公证。实施前确认签名身份与 macOS 14 测试环境可用。 [Apple 分发打包指南](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

发布验收以下载后的 DMG 为准。在干净的目标 macOS 环境中装入应用、完成首次启动、选择下载目录，分别完成一个普通下载和一个磁力下载，然后从 Finder 打开文件。

## 下载架构

原生界面使用同一条任务队列。网盘或视频适配器解析链接并返回下载类型、平台凭证引用、必要请求头及有效期等信息。普通文件、HLS、DASH 合轨和临时转存由应用的下载层协调。 [Android 任务模型](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/db/DownloadTaskEntity.kt#L27) · [Android 媒体分流](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/download/DownloadManager.kt#L1466)

首版由 Gopeed 专门处理磁力，普通 HTTP(S)、HLS、DASH 合轨和平台专用下载由 YunX 处理。用户共用同一个任务队列。Gopeed 接收磁力地址、任务选项与目标路径，向队列回传任务 ID、进度和错误。进程还是 C 接口的方式留到首轮签名样机验证。 [Gopeed 桌面接口](https://github.com/GopeedLab/gopeed/blob/v2.0.0/bind/desktop/main.go) · [Gopeed GPL-3.0 许可](https://github.com/GopeedLab/gopeed/blob/v2.0.0/LICENSE)

[YunX 原生 macOS 技术设计草案](technical-design.md)

## 上游复用与许可

macOS 项目沿用 AGPL-3.0，选择性将 Android 的解析、请求兼容和测试逻辑移植到 Swift。每个复用模块记录上游提交、原作者、修改范围及可复现样本。发布 DMG 时提供对应源码和构建材料，随包 Gopeed 的来源、许可证及再分发材料按 GPL-3.0 核对。 [Android LICENSE](https://github.com/CYQawa/YunX/blob/0a651c4/LICENSE#L196) · [Gopeed LICENSE](https://github.com/GopeedLab/gopeed/blob/v2.0.0/LICENSE)

## 临时转存的恢复和清理

对于需要保留远端临时项才能继续下载的任务，重启后只自动补清归属明确、已完成或用户主动删除任务的 YunX 临时项。暂停、中断和可重试任务继续保留所需文件。由用户主动转存的内容长期保留。归属、账号或任务状态不明确时显示待核对。保留独立清理记录，下载成功和清理结果分别呈现。

## 实施阶段

先固定上游版本和验收样本，再建立原生应用、账号导入、持久队列和恢复。用蓝奏云及夸克验证两条完整流程，同期在 macOS 14 验证媒体和签名包内的磁力。通过后分组补齐全部平台，最后执行全量回归与 DMG 发布验收。

[YunX macOS 实施阶段与发布门槛](implementation-milestones.md)

## 实施前核验与设计建议

- 在首轮验证中确定 Gopeed 使用随包辅助进程还是 C 接口，并实测 macOS 14 的登录、媒体、恢复和临时转存。

- 正式分发前核对 17 个平台的当前行为、测试账号及样本、Developer ID 签名身份和最低系统环境。

- 建议以 YunX-macOS 作为工作名称，标注 Android 上游来源，采用自制或具有明确授权的桌面素材。
