# 云析 macOS 打包与测试记录

## 2026 年 12 月 29 日 · 0.2.1 发布构建

macOS `0.2.1`（构建号 `6`）同步至 Android [v1.3.1 发布后的第 28 个提交](https://github.com/CYQawa/YunX/compare/v1.3.1...ae85eb0) `ae85eb0`。从上次同步的 [`efed58f` 到 `ae85eb0`](https://github.com/CYQawa/YunX/compare/efed58f...ae85eb0) 共 6 个提交，其中 5 个涉及应用功能和修复，另一个更新了 Issue 模板。

发布包 `YunX-0.2.1-macOS-arm64.dmg` 共 32,080,855 字节，SHA-256 为 `f1cdc90e359756e0e9dc2dc9dc82ea8bf13ed2372d2f390765b4a67e3cf460b1`。应用和辅助程序使用 Apple Development 签名，通过构建脚本的严格签名校验。DMG 未签名，未进行 Apple 公证。

### 发布前的功能验证

以下记录来自同日完成的本地同步构建（`0.2.0`，构建号 `5`）。调整版本号和更新检查器的默认版本后重新打包，未重复执行测试。

| Android 参考 | macOS 实现与验证 |
| --- | --- |
| [微信公众号与媒体直链](https://github.com/CYQawa/YunX/commit/4c704dc) | 文章封面、正文、图片消息、内嵌视频和媒体直链。模拟响应覆盖去重、格式、空白页、Referer 和历史排除。使用上游单测中的一篇公开文章匿名实测，识别到标题、作者、时间及 31 条不同的原图地址，未下载图片。 |
| [B 站多 P](https://github.com/CYQawa/YunX/commit/c674100) | 逐 P 取流，按分 P 回退到单文件。模拟部分失败、全部失败和原始页码命名。本地双路 HTTP 服务提供合成 H.264 与 AAC，验证播放器能取得两条轨道和独立请求头。 |
| [小红书多码流](https://github.com/CYQawa/YunX/commit/01db22a) | 两种笔记页面均验证了多分辨率、多编码、同编码多档、重复地址、缺失分辨率和命名。渲染最小主窗口检查画质选择、播放与下载入口。 |
| [媒体保存和打开](https://github.com/CYQawa/YunX/commit/6670cff) | macOS 按用户选择分到「图片」「影片」「音乐」目录，默认保留原下载目录。验证自定义目录、同名避让、实况配对和图片后缀修正。点击「打开」交给系统默认应用，保留 Finder 定位。 |
| [蓝奏云变量读取](https://github.com/CYQawa/YunX/commit/ae85eb0) | 完整匹配变量名，读取最后一个非空值。模拟重复声明并验证下载请求使用正确的 sign。 |

其他差异包括图集连续滚动、长文件名换行、结果页内嵌播放、菜单栏速度、下载时阻止自动睡眠、整文件 SHA-256 诊断，以及普通 HTTP(S) 任务可选择 Gopeed。Android 的媒体库和通知栏分别使用 macOS 用户目录、默认应用和菜单栏实现。没有自动导入 Apple「照片」。

- `swift test --build-system native` 执行 70 项，全部通过。WebKit 测试期间系统输出了通讯录服务 XPC 连接警告，9 项网页登录测试均通过。
- Go 辅助模块 `go test ./...` 编译通过，无独立 Go 测试。只读挂载镜像后指定包内辅助程序，3 项 Gopeed 集成测试通过，覆盖磁力任务、HTTP 暂停重启、并发同名下载和请求头。
- 主程序和辅助程序均为 arm64，使用 Apple Development 签名。严格签名校验、镜像校验及挂载后应用包逐文件比对通过。未进行 Apple 公证，未发布。
- 本地镜像 `build/YunX-0.2.0-ae85eb0-macOS-arm64.dmg` 共 32,096,054 字节，SHA-256 为 `b790329b65d693988fab230cb06d6043d112a103c6f68174c1c5f1d65e9ee73e`。

本次没有使用真实登录账号验证第三方取流和下载，未在 macOS 14 真机验证睡眠行为、默认媒体应用打开或系统通知。

## 2026 年 12 月 26 日 · 0.2.0 发布构建

版本 `0.2.0`，构建号 `5`。Android 参照提交为 [`efed58f`](https://github.com/CYQawa/YunX/commit/efed58f)。本次使用 macOS 27.3.1、Xcode 27.3、Swift 6.4.4 和 Go 1.27.5。

| 检查 | 结果 |
| --- | --- |
| Swift XCTest | 55 项全部通过。覆盖网页登录（含七平台可拉伸窗口、网页缩放与百度登录面板自动唤起）、百度网盘目录浏览与文件操作、旧版数据库升级、历史保留及收藏去重、GitHub 镜像、口令服务错误、抖音页面脚本、B 站语言路径、实况图配对和回滚、路径与日志处理、并发落盘、暂停及重启。 |
| 网页登录 | 在 SwiftUI 窗口中加载隔离的 WKWebView，用模拟的 HttpOnly Cookie 验证首次登录、跨域字段选择、百度分步写入、手动重试、窗口隔离和关闭取消。五家网盘用模拟服务响应验证成功和失败时的保存行为。 |
| 真实网页 | 在未登录的百度、夸克、UC、139、115 和哔哩哔哩页面点击保存，均能看到缺少的字段。小红书游客页返回 HTTP 200，修复后自动检测继续等待登录，手动保存也会拒绝游客会话。 |
| 百度网盘 | 使用模拟网络响应验证登录、取链失败后的临时转存清理、P2P 关闭上传、节点下载、错误分片回退 CDN、保留已下载区间和完成后移除任务快照。 |
| macOS 界面 | 用内存数据库和测试凭据存储渲染主窗口与快捷面板。独立测试窗口验证了分类、搜索、收藏、键盘多选及筛选时的选区变化。 |
| Gopeed | `go test ./...` 编译通过，Go 模块没有独立测试文件。从只读挂载的 DMG 指定辅助程序路径，重新运行 Swift 集成测试通过。 |
| 安装包 | `build/YunX-0.2.0-macOS-arm64.dmg`，31,938,450 字节，SHA-256 为 `ae77e694ed6ead23807e25edc8fd2bc5fd13c7580ba046f485013fdb421dd1be`。镜像校验通过。 |
| 签名 | 应用与辅助程序均为 arm64，使用 Apple Development 签名并通过严格嵌套校验。DMG 未签名，未提交 Apple 公证。 |

本次没有用真实第三方账号、百度公网节点或 iQOO 手机相册验收，也未实测系统通知授权及点击唤起、macOS 14 真机和 Gatekeeper 分发。下方早期候选包的记录仅适用于当时的构建。

## 2026 年 12 月 5 日早期候选包

本节、自动化回归和 DMG 冒烟测试记录的是发布版本号确定前的构建。

| 项目 | 结果 |
| --- | --- |
| 版本 | `1.0.0`，构建号 `1` |
| 产物 | `build/YunX.app` 与 `build/YunX-macOS-arm64.dmg` |
| DMG 大小 | `31,073,769` 字节 |
| DMG SHA-256 | `fdfbedcfda3ca0273cc9bbb6ca84c2481c25a822bbe1692ff2796b8a05807116` |
| 实测环境 | Apple Silicon，macOS `27.2.1`，Xcode `27.2`，Swift `6.4.2`，Go `1.27.4` |
| 架构及最低部署版本 | 两个可执行文件均为 `arm64`。主程序部署目标为 macOS `14.0`，Gopeed 辅助程序 Mach-O 最低版本为 `13.0`。应用整体要求 macOS `14.0` 或更高版本。 |
| 签名和公证 | `.app` 及辅助程序使用 Apple Development 签名并通过 `codesign` 校验。DMG 未签名，无公证票据，应用未通过 Gatekeeper 分发评估。 |

## 自动化回归

Swift XCTest 共执行 **27 项**，全部通过。

| 测试组 | 数量 | 覆盖 |
| --- | ---: | --- |
| `AuthBackupTests` | 2 | 合成的 V1／V2 账号备份、错误口令和损坏文件、多账号与 GitHub Token、导入失败时保留现有账号。 |
| `CoreParsersAndSigningTests` | 6 | 链接解析、签名测试向量、分享有效期、命名与下载策略。 |
| `GopeedHelperIntegrationTests` | 1 | 本机接口鉴权、BT 配置、磁力任务创建和删除，以及辅助进程重启后的本地 HTTP 任务与文件完整性。使用 `.app` 中的已签名辅助程序单独重跑也通过。 |
| `LocalHttpDownloadTests` | 5 | Range 分片及文件完整性、单流回退、直链过期、重启恢复、HLS 请求策略、上传 Content-Type。 |
| `PlatformMockTests` | 9 | 网盘、视频与图集、GitHub、口令和更新检查的模拟请求与响应。 |
| `PoliciesAndMediaTests` | 4 | DASH 合轨、音轨提取、实况照片封装、MPEG-TS 音频以及临时转存恢复。 |

辅助程序目录下的 `go test ./...` 构建通过，该 Go 模块目前没有独立测试文件。

## DMG 冒烟测试

- `hdiutil verify` 校验通过。以只读方式挂载镜像，核对 `Applications` 链接、图标、两份许可证和 `Info.plist`。将应用复制到临时目录后，主程序与辅助程序通过嵌套签名校验，应用成功打开主窗口。
- 从「新建下载任务」下载本机 HTTP 文本样本。队列显示「已完成」，输出和源文件逐字节一致，「打开位置」在 Finder 选中文件。
- 从「新建下载任务」下载由本机 BitTorrent 对端提供的 4 MiB 磁力样本。队列显示「已完成」，输出与源文件逐字节一致，Finder 显示对应的磁力下载文件。
- 下载另一个 24 MiB 的限速磁力样本，在队列显示 3.3 MB 时暂停并退出。重新打开应用后，队列仍显示「已暂停」及原进度。点击「继续」后从已保留的进度完成，输出与源文件逐字节一致。
- 通过设置确认随包的 Gopeed 辅助程序显示「已就绪」，并打开 `.yunx` 导入界面核对入口。

## 重跑本地检查

在项目根目录执行以下命令。构建日志中的 SwiftPM `native` 和 `hdiutil` 弃用提示在本次环境中未影响产物生成。

```bash
bash scripts/build_gopeed_helper.sh
swift test --build-system native
bash scripts/build_app.sh
bash scripts/package_dmg.sh

app="$PWD/build/YunX.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
dmg="$PWD/build/YunX-$version-macOS-arm64.dmg"
hdiutil verify "$dmg"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict --verbose=2 "$app"
lipo -archs "$app/Contents/MacOS/YunXApp"
lipo -archs "$app/Contents/Helpers/YunXGopeedHelper"
shasum -a 256 "$dmg"

YUNX_GOPEED_HELPER_PATH="$app/Contents/Helpers/YunXGopeedHelper" \
  swift test --build-system native --filter GopeedHelperIntegrationTests
```

每次更新源码后先运行 `build_app.sh`。`package_dmg.sh` 在 `build/YunX.app` 已存在时会直接使用当前应用包。

## 正式分发

在持有有效 `Developer ID Application` 签名身份、且钥匙串已配置 `notarytool` 公证凭据的机器上重新构建。将示例中的签名身份和配置名替换为实际值。公证提交使用最终分发的 DMG。 [Apple 打包指南](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) · [Apple 公证指南](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

```bash
identity='Developer ID Application: YOUR NAME (TEAMID)'
profile='YOUR_NOTARY_PROFILE'
CODESIGN_IDENTITY="$identity" NOTARY_PROFILE= bash scripts/build_app.sh
CODESIGN_IDENTITY="$identity" NOTARY_PROFILE="$profile" bash scripts/package_dmg.sh

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PWD/build/YunX.app/Contents/Info.plist")"
dmg="$PWD/build/YunX-$version-macOS-arm64.dmg"
codesign --verify --verbose=2 "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature -vv "$dmg"
shasum -a 256 "$dmg"
```

正式发布仍需在干净的 macOS 14 Apple Silicon 环境用分发 DMG 验证 Gatekeeper、首次启动、升级、下载与恢复，并补测键盘与 VoiceOver。真实平台验收使用公开样本或专用测试账号，覆盖登录、网盘读写、受保护预览和远端临时转存清理。本次适配器回归使用模拟响应，17 个平台的现场结果需逐项登记。 [首发平台验收矩阵](release-acceptance.md)

拟发布的 DMG 应与对应源码、构建脚本、上游署名和第三方许可一并交付。生成正式 DMG 后重新记录大小和 SHA-256。
