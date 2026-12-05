// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import YunXCore

public struct AuthImportSheet: View {
    @ObservedObject public var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: Int = 0 // 0=导入, 1=导出
    @State private var rawContent: String = ""
    @State private var isEncrypted: Bool = false
    @State private var importPassword: String = ""
    @State private var preview: AuthBackupPreview?
    @State private var strategy: AuthImportConflictStrategy = .overwritePrimary
    @State private var parseError: String?

    @State private var exportPassword: String = ""
    @State private var exportEncrypted: Bool = true
    @State private var exportOnlyLoggedIn: Bool = true

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("账号备份导入与导出（.yunx）")
                    .font(.headline)
                Spacer()
                Picker("", selection: $selectedTab) {
                    Text("导入备份").tag(0)
                    Text("导出备份").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                Button("关闭") { dismiss() }
            }

            Divider()

            if selectedTab == 0 {
                importPane
            } else {
                exportPane
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear {
            if let preloaded = model.pendingBackupFileText, !preloaded.isEmpty {
                rawContent = preloaded
                model.pendingBackupFileText = nil
                inspectLoadedContent()
            }
        }
    }

    private var importPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("兼容 Android 版导出的 V1 / V2 加密与明文 .yunx 备份")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("选择 .yunx / .json 文件…") {
                    chooseBackupFile()
                }
                .buttonStyle(.borderedProminent)
            }

            if isEncrypted {
                HStack {
                    SecureField("请输入备份解密口令", text: $importPassword)
                        .textFieldStyle(.roundedBorder)
                    Button("解密预览") {
                        inspectLoadedContent()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let parseError {
                Text(parseError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let prev = preview {
                VStack(alignment: .leading, spacing: 8) {
                    Text("已识别 \(prev.totalRecognizedCount) 项账号（网盘 \(prev.cloudEntries.count) / 视频 \(prev.videoEntries.count)\(prev.githubToken != nil ? " / GitHub Token 1" : "")）")
                        .font(.subheadline.weight(.medium))

                    List {
                        ForEach(prev.cloudEntries) { entry in
                            HStack {
                                PlatformBadge.forCloud(entry.platform)
                                VStack(alignment: .leading) {
                                    Text("\(entry.platform.displayName) - \(entry.nickname.isEmpty ? "未知昵称" : entry.nickname)")
                                    if entry.hasConflict {
                                        Text("与现有账号「\(entry.existingNickname ?? "")」冲突")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                        ForEach(prev.videoEntries) { entry in
                            HStack {
                                PlatformBadge.forVideo(entry.platform)
                                VStack(alignment: .leading) {
                                    Text("\(entry.platform.displayName) - \(entry.nickname.isEmpty ? "Cookie" : entry.nickname)")
                                    if entry.hasConflict {
                                        Text("与现有账号「\(entry.existingNickname ?? "")」冲突")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                        if prev.githubToken != nil {
                            Label("GitHub Personal Access Token\(prev.hasGitHubConflict ? "（将覆盖当前配置）" : "")", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                    .frame(height: 200)

                    Picker("冲突处理策略", selection: $strategy) {
                        ForEach(AuthImportConflictStrategy.allCases, id: \.self) { st in
                            Text(st.title).tag(st)
                        }
                    }

                    HStack {
                        Spacer()
                        Button("确认导入") {
                            do {
                                let res = try model.authBackupManager.applyImport(preview: prev, strategy: strategy)
                                model.refreshAccounts()
                                model.showToast("已导入 \(res.totalImported) 项账号（跳过 \(res.skippedCount) 项）")
                                dismiss()
                            } catch {
                                parseError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else if rawContent.isEmpty {
                ContentUnavailableView("请选择 .yunx 备份文件", systemImage: "doc.badge.gearshape")
                    .frame(height: 180)
            }
        }
    }

    private var exportPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("导出为 V2 加密备份（推荐，使用 PBKDF2 600,000 次迭代 + AES-256-GCM）", isOn: $exportEncrypted)
            Toggle("仅导出已登录平台账号", isOn: $exportOnlyLoggedIn)

            if exportEncrypted {
                SecureField("设置备份口令（至少 4 个字符）", text: $exportPassword)
                    .textFieldStyle(.roundedBorder)
            }

            if let parseError {
                Text(parseError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("选择保存位置并导出…") {
                    exportBackupToFile()
                }
                .buttonStyle(.borderedProminent)
                .disabled(exportEncrypted && exportPassword.count < 4)
            }
        }
    }

    private func chooseBackupFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "yunx") ?? .data, .json, .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            rawContent = try String(contentsOf: url, encoding: .utf8)
            inspectLoadedContent()
        } catch {
            parseError = "读取文件失败：\(error.localizedDescription)"
        }
    }

    private func inspectLoadedContent() {
        parseError = nil
        preview = nil
        isEncrypted = AuthCrypto.isEncrypted(rawContent)
        do {
            preview = try model.authBackupManager.inspectBackup(
                rawContent: rawContent,
                password: importPassword.isEmpty ? nil : importPassword
            )
        } catch YunXError.passcodeRequired {
            parseError = isEncrypted && importPassword.isEmpty ? "该备份已加密，请输入口令后点击解密预览" : nil
        } catch {
            parseError = error.localizedDescription
        }
    }

    private func exportBackupToFile() {
        parseError = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "yunx_accounts_\(Int(Date().timeIntervalSince1970)).yunx"
        panel.allowedContentTypes = [UTType(filenameExtension: "yunx") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let output: String
            if exportEncrypted {
                output = try model.authBackupManager.exportEncrypted(password: exportPassword, onlyLoggedIn: exportOnlyLoggedIn)
            } else {
                output = try model.authBackupManager.exportJson(onlyLoggedIn: exportOnlyLoggedIn)
            }
            try output.write(to: url, atomically: true, encoding: .utf8)
            model.showToast("已导出账号备份到 \(url.lastPathComponent)")
            dismiss()
        } catch {
            parseError = error.localizedDescription
        }
    }
}
