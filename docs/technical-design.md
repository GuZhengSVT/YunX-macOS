# YunX 原生 macOS 技术设计草案

本页用受保护的夸克分享和磁力任务说明候选设计。已确定的边界是 YunX 协调普通和媒体下载，Gopeed 专用于磁力。下列框架、存储和引擎接入方式是待验证的方案。

## macOS 界面与交互

以 Apple 的 macOS HIG 作为设计依据。候选主窗口使用原生侧边栏、工具栏和内容区，按解析、个人网盘、下载、书签组织入口。将上下文相关的操作放在内容对应的工具栏与菜单，系统提供的行为交由原生控件处理。界面使用 YunX 自己的标识与布局细节。 [macOS 设计](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/) · [侧边栏](https://developer.apple.com/design/human-interface-guidelines/sidebars) · [工具栏](https://developer.apple.com/design/human-interface-guidelines/toolbars)

| 场景 | Apple 软件参考 | YunX 的建议做法 |
| --- | --- | --- |
| 网盘文件 | [Finder](https://support.apple.com/guide/mac-help/organize-your-files-in-the-finder-mchle9f0a1b2/mac) | 用文件表格、路径和可选预览区承载目录；支持多选、排序、上下文菜单和批量操作。 |
| 下载任务 | [Safari 下载](https://support.apple.com/en-mt/guide/safari/sfri40598/mac) | 每项显示文件名、进度和可读状态，按状态显示暂停、继续、重试或在 Finder 中显示；YunX 提供独立的下载队列页面。 |
| 软件设置 | [系统设置](https://support.apple.com/en-in/guide/mac-help/mh15217/mac) | 按通用、账号、下载等任务分组；通过应用菜单和标准快捷键打开设置。 |

优先采用 SwiftUI 与 AppKit 原生控件、语义色、系统字体和适用的 SF Symbols。macOS 14 使用系统支持的控件与外观。支持系统浅色和深色、窗口调整、键盘导航和 VoiceOver。任务状态使用可阅读文字，重要按钮提供可访问名称。 [macOS 设计](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/) · [VoiceOver](https://developer.apple.com/design/human-interface-guidelines/voiceover)

实施阶段先审阅一组低保真窗口与交互流程，覆盖粘贴解析、个人网盘多选、下载队列和设置。验收时用真实键鼠操作和 VoiceOver 走通主要步骤，并在最低系统上检查布局与外观。

## 受保护分享的处理流程

| 环节 | 建议负责组件 | 传递给下一环节的数据 |
| --- | --- | --- |
| 用户导入账号、粘贴链接 | SwiftUI／AppKit 窗口和输入入口 | 平台、账号引用、链接与提取码 |
| 验证身份、浏览目录、解析下载 | 平台适配器；适用时用 WKWebView 登录 | 稳定的资源引用、类型、分轨信息、受来源约束的请求信息、续期方法和临时转存所有权 |
| 预览并加入队列 | 原生预览界面和 YunX 下载队列 | 同一套按资源和来源生效的访问规则、任务 ID、目标目录 |
| 下载、合轨、恢复和清理 | YunX 的 HTTP／媒体执行器、持久化队列与平台适配器 | Range 分片状态、完成文件、具体错误和待清理状态 |

用户改用磁力链接时，队列将磁力地址、任务选项与目标路径交给 Gopeed，再核对返回的引擎任务 ID 和进度。首轮验证对比随包的签名辅助进程与 Gopeed 的 C 接口，关注引擎异常重启、包装签名、持久任务和本地通信方式。 [Gopeed 桌面接口](https://github.com/GopeedLab/gopeed/blob/v2.0.0/bind/desktop/main.go)

## 状态与失败恢复

候选方案是 Keychain 存账号凭证，SQLite 存任务、引擎映射和临时写入记录，临时目录保存分片。受保护媒体的预览和下载共同使用来源限制。直链失效向适配器重新解析，下载执行器核对 Range 回包和磁盘状态后再续写。 [Android 任务状态](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/db/DownloadTaskEntity.kt#L27) · [Android HLS 请求策略](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/download/HlsRequestPolicy.kt#L24)

远端临时操作采用持久记录。发起转存前登记平台、账号与操作标识，取得远端 ID 后关联任务及其预览或下载使用者。恢复时按原平台和账号核对确切对象、使用状态与可清理资格。清理状态需能在任务行被删除后继续跟踪。

夸克、光鸭和 115 的部分回退取链需要保留临时对象到任务结束。百度和迅雷的独立直链路径采用取链后清理，并只对已确认归属的具体对象生效。清理失败或响应不明确时按原因重试或提示核对，已确认不存在可视为完成。 [夸克回退](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/repository/QuarkResolveRepository.kt#L119) · [百度取链](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/repository/BaiduResolveRepository.kt#L117) · [迅雷取链](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/repository/XunleiResolveRepository.kt#L213)

Android `.yunx` 的外层加密有 V1 和 V2，内部数据版本独立。当前格式按网盘平台导出一个账号槽位，可包含多个符合条件的视频账号和一个 GitHub Token。草案建议导入时显示冲突及需重新登录的账号，错误口令或损坏文件通过纯本地测试样本验证。 [Android 备份格式](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/backup/AuthCrypto.kt#L31) · [Android 导出实现](https://github.com/CYQawa/YunX/blob/0a651c4/app/src/main/kotlin/com/yunx/app/data/backup/AuthBackupManager.kt#L94)

书签复用原始分享链接和提取码，打开时交给现有解析路径重新取资源。剪贴板提示在窗口获得焦点且功能开启时处理新内容，用户确认后复用同一个解析入口。候选界面允许忽略本次提示或关闭该选项。

## 开工后的首轮验证建议

- 一条受保护的夸克分享完成登录、解析、可用预览及下载，中途退出后重开，验证输出完整性。

- 两代 `.yunx` 合成样本完成导入，以旧账号和错误口令场景验证数据处理。

- 一条经授权的磁力样本在签名测试包中暂停、重开、从同一任务恢复，并写入选择的目录。

- 首轮结果用于选择 Gopeed 的接入方式，并在 macOS 14 Apple Silicon 验证登录、下载、媒体处理和恢复，再按首发验收矩阵扩大平台覆盖。

## 上游代码的移植策略

macOS 仓库按 AGPL-3.0 选择性移植 Kotlin 中的平台规则。实现原生 Swift 界面、会话和传输层时，用上游可重现的输入输出建立对照。维护复用来源和修改记录，并固定 Gopeed 源码版本，发布时同步对应源码与材料。 [Android LICENSE](https://github.com/CYQawa/YunX/blob/0a651c4/LICENSE#L196) · [Gopeed LICENSE](https://github.com/GopeedLab/gopeed/blob/v2.0.0/LICENSE)

## 发布边界与实施核验

发布目标为 macOS 14 及以上 Apple Silicon 的签名公证 DMG。在最低版本上核对 SDK 可用性、媒体输出和下载重启恢复。桌面素材采用原创或可确认授权的资源为建议方案，上游署名和许可证随分发材料审核。 [Xcode 部署目标](https://developer.apple.com/xcode/system-requirements/)
