# 云析 macOS 打包与测试记录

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
