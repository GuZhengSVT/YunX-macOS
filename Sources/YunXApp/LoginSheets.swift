// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import SwiftUI
import WebKit
import YunXCore
import YunXPlatforms

public struct CloudLoginSheet: View {
    @ObservedObject public var model: AppModel
    public let target: CloudLoginTarget
    @Environment(\.dismiss) private var dismiss

    @State private var mode: Int = 0 // 0=自动/网页或密码, 1=手动Cookie/Token
    @State private var webViewRef: WKWebView?
    @State private var guestBaselineCookie: String?
    @State private var guestSnapshotTaken = false
    @State private var autoPollTask: Task<Void, Never>?
    @State private var statusText: String = ""
    @State private var isValidating = false

    // 原生表单输入（迅雷/光鸭/123/优享/蓝奏/GitHub/手动凭据）
    @State private var accountText = ""
    @State private var passwordText = ""
    @State private var phoneText = ""
    @State private var smsCodeText = ""
    @State private var manualTokenText = ""
    @State private var manualSecondaryText = ""
    @State private var xunleiStep: XunleiLoginStep?
    @State private var guangYaChallenge: GuangYaSmsChallenge?

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch target {
            case .github:
                githubLoginBody
            case .cloud(let plat):
                cloudLoginHeader(for: plat)
                Divider()
                cloudLoginContent(for: plat)
            }
        }
        .padding(20)
        .frame(width: webLoginConfig(for: target) != nil && mode == 0 ? 780 : 480,
               height: webLoginConfig(for: target) != nil && mode == 0 ? 600 : nil)
        .onDisappear {
            autoPollTask?.cancel()
            autoPollTask = nil
        }
    }

    // MARK: - GitHub PAT

    private var githubLoginBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PlatformBadge.forShare(.github)
                Text("配置 GitHub Personal Access Token")
                    .font(.headline)
                Spacer()
                Button("取消") { dismiss() }
            }
            Text("配置 Token 可访问私有仓库并将 GitHub API 每小时限额提升至 5000 次。")
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField("ghp_... 或 github_pat_...", text: $manualTokenText)
                .textFieldStyle(.roundedBorder)
            if !statusText.isEmpty {
                Text(statusText).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if model.githubToken != nil {
                    Button("清除已保存 Token", role: .destructive) {
                        try? model.accountStore.setGitHubToken(nil)
                        model.refreshAccounts()
                        dismiss()
                    }
                }
                Spacer()
                Button(isValidating ? "校验中…" : "验证并保存") {
                    Task {
                        isValidating = true
                        let res = await model.resolveService.githubAdapter.validateToken(manualTokenText)
                        isValidating = false
                        switch res {
                        case .valid(let login):
                            try? model.accountStore.setGitHubToken(manualTokenText.trimmingCharacters(in: .whitespacesAndNewlines))
                            model.refreshAccounts()
                            model.showToast("已保存 GitHub Token（@\(login)）")
                            dismiss()
                        case .invalid:
                            statusText = "Token 无效（401 Unauthorized）"
                        case .unknown(let msg):
                            statusText = "校验失败：\(msg)"
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isValidating || manualTokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    // MARK: - Cloud Drives

    private func cloudLoginHeader(for plat: CloudPlatform) -> some View {
        HStack {
            PlatformBadge.forCloud(plat)
            Text("登录 \(plat.displayName)")
                .font(.headline)
            Spacer()
            if webLoginConfig(for: target) != nil {
                Picker("", selection: $mode) {
                    Text("网页 / 快捷登录").tag(0)
                    Text("手动导入凭据").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            Button("取消") { dismiss() }
        }
    }

    @ViewBuilder
    private func cloudLoginContent(for plat: CloudPlatform) -> some View {
        if mode == 1 {
            manualCloudCredentialsForm(for: plat)
        } else {
            switch plat {
            case .xunlei:
                xunleiForm
            case .guangya:
                guangYaForm
            case .ilanzou:
                ilanzouForm
            case .pan123:
                pan123Form
            case .lanzou:
                lanzouForm
            case .quark, .uc, .baidu, .c139, .pan115:
                webLoginPane(for: plat)
            }
        }
    }

    private func webLoginConfig(for target: CloudLoginTarget) -> (url: URL, domain: String)? {
        guard case .cloud(let p) = target else { return nil }
        switch p {
        case .quark: return (URL(string: "https://pan.quark.cn")!, "quark.cn")
        case .uc: return (URL(string: "https://drive.uc.cn")!, "uc.cn")
        case .baidu: return (URL(string: "https://pan.baidu.com")!, "baidu.com")
        case .c139: return (URL(string: "https://yun.139.com")!, "139.com")
        case .pan115: return (URL(string: "https://115.com")!, "115.com")
        default: return nil
        }
    }

    @ViewBuilder
    private func webLoginPane(for plat: CloudPlatform) -> some View {
        if let cfg = webLoginConfig(for: .cloud(plat)) {
            VStack(spacing: 10) {
                LoginWebView(
                    url: cfg.url,
                    userAgent: PlatformHelpers.chromeDesktopUA,
                    onWebViewCreated: { wv in webViewRef = wv },
                    onPageFinished: { _ in
                        startAutoCookieDetector(domain: cfg.domain) { cookieHeader in
                            let creds = CloudAccountCredentials(cookie: cookieHeader)
                            return try await saveValidatedCloud(plat: plat, creds: creds)
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack {
                    if !statusText.isEmpty {
                        Text(statusText).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("完成网页登录后将自动检测 Cookie；也可手动点击右侧保存按钮")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("提取当前 Cookie 并保存") {
                        Task { await extractWebViewCookieNow(domain: cfg.domain, plat: plat) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func startAutoCookieDetector(domain: String, onCandidate: @escaping (String) async throws -> Bool) {
        guard autoPollTask == nil else { return }
        autoPollTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let wv = webViewRef else { return }
            if !guestSnapshotTaken {
                guestBaselineCookie = await LoginWebView.readCookieHeader(from: wv, domainSuffix: domain)
                guestSnapshotTaken = true
            }
            var lastTried = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let wv = webViewRef else { break }
                let cookie = await LoginWebView.readCookieHeader(from: wv, domainSuffix: domain)
                if !cookie.isEmpty && cookie != (guestBaselineCookie ?? "") && cookie != lastTried {
                    lastTried = cookie
                    if (try? await onCandidate(cookie)) == true {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    private func extractWebViewCookieNow(domain: String, plat: CloudPlatform) async {
        guard let wv = webViewRef else { return }
        let cookie = await LoginWebView.readCookieHeader(from: wv, domainSuffix: domain)
        guard !cookie.isEmpty else {
            statusText = "尚未检测到 Cookie，请确认已在网页内完成登录"
            return
        }
        isValidating = true
        defer { isValidating = false }
        do {
            let ok = try await saveValidatedCloud(plat: plat, creds: CloudAccountCredentials(cookie: cookie))
            if !ok { statusText = "Cookie 尚未达到有效登录态，请稍候重试" }
        } catch {
            statusText = error.localizedDescription
        }
    }

    @discardableResult
    private func saveValidatedCloud(plat: CloudPlatform, creds: CloudAccountCredentials) async throws -> Bool {
        guard let adapter = model.resolveService.cloudAdapter(for: plat) else { return false }
        let nick = try await adapter.validateCredentials(creds)
        _ = try model.accountStore.saveCloudAccount(platform: plat, credentials: creds, nickname: nick)
        model.refreshAccounts()
        model.showToast("已登录 \(plat.displayName)（\(nick)）")
        dismiss()
        return true
    }

    private func manualCloudCredentialsForm(for plat: CloudPlatform) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(plat == .c139 ? "请输入 139 网盘 Cookie 或 Authorization 头：" : "请输入有效 Cookie / AccessToken：")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $manualTokenText)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            if plat == .c139 {
                TextField("Authorization 头（可选，自动识别或填入 Bearer ...）", text: $manualSecondaryText)
                    .textFieldStyle(.roundedBorder)
            }
            if !statusText.isEmpty {
                Text(statusText).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(isValidating ? "校验中…" : "验证并保存") {
                    Task {
                        isValidating = true
                        defer { isValidating = false }
                        let clean = VideoHttpHelper.normalizePastedCookie(manualTokenText)
                        let creds: CloudAccountCredentials
                        switch plat {
                        case .xunlei, .pan123, .guangya:
                            creds = CloudAccountCredentials(accessToken: clean)
                        case .ilanzou:
                            creds = CloudAccountCredentials(account: manualSecondaryText, appToken: clean, uuid: ILanzouAdapter.newUuid())
                        case .c139:
                            creds = CloudAccountCredentials(cookie: clean, authorization: manualSecondaryText.trimmingCharacters(in: .whitespacesAndNewlines))
                        default:
                            creds = CloudAccountCredentials(cookie: clean)
                        }
                        do {
                            _ = try await saveValidatedCloud(plat: plat, creds: creds)
                        } catch {
                            statusText = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isValidating || manualTokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var xunleiForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("账号 / 手机号", text: $accountText).textFieldStyle(.roundedBorder)
            SecureField("密码（若仅用短信可留空）", text: $passwordText).textFieldStyle(.roundedBorder)
            HStack {
                TextField("短信验证码", text: $smsCodeText).textFieldStyle(.roundedBorder)
                Button("发送短信") {
                    Task {
                        do {
                            xunleiStep = try await model.resolveService.xunleiAdapter.sendSms(mobile: accountText)
                            statusText = xunleiStep?.message ?? "验证码已发送"
                        } catch { statusText = error.localizedDescription }
                    }
                }
            }
            if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("改用 Token 导入") { mode = 1 }
                Spacer()
                Button("密码 / 短信登录") {
                    Task {
                        do {
                            let step: XunleiLoginStep
                            if let existing = xunleiStep, !smsCodeText.isEmpty {
                                step = try await model.resolveService.xunleiAdapter.smsLogin(
                                    mobile: accountText,
                                    smsCode: smsCodeText,
                                    creditKey: existing.smsCreditKey,
                                    smsToken: existing.smsToken
                                )
                            } else {
                                step = try await model.resolveService.xunleiAdapter.loginWithPassword(username: accountText, password: passwordText)
                            }
                            if step.needSms && smsCodeText.isEmpty {
                                xunleiStep = step
                                statusText = step.message
                            } else {
                                let creds = try await model.resolveService.xunleiAdapter.exchangeToken(
                                    sessionId: step.sessionId,
                                    username: step.nickname,
                                    userId: step.userId
                                )
                                _ = try await saveValidatedCloud(plat: .xunlei, creds: creds)
                            }
                        } catch { statusText = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var guangYaForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("手机号或邮箱", text: $accountText).textFieldStyle(.roundedBorder)
            SecureField("密码（或留空改用短信登录）", text: $passwordText).textFieldStyle(.roundedBorder)
            HStack {
                TextField("短信验证码", text: $smsCodeText).textFieldStyle(.roundedBorder)
                Button("获取验证码") {
                    Task {
                        do {
                            guangYaChallenge = try await model.resolveService.guangYaAdapter.sendSmsCode(phoneNumber: accountText)
                            statusText = "短信已发送"
                        } catch { statusText = error.localizedDescription }
                    }
                }
            }
            if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("手动导入 Token") { mode = 1 }
                Spacer()
                Button("登录") {
                    Task {
                        do {
                            let creds: CloudAccountCredentials
                            if let ch = guangYaChallenge, !smsCodeText.isEmpty {
                                creds = try await model.resolveService.guangYaAdapter.verifyAndSmsLogin(
                                    phoneNumber: accountText,
                                    verificationId: ch.verificationId,
                                    smsCode: smsCodeText,
                                    isUser: ch.isUser
                                )
                            } else {
                                creds = try await model.resolveService.guangYaAdapter.signInWithPassword(username: accountText, password: passwordText)
                            }
                            _ = try await saveValidatedCloud(plat: .guangya, creds: creds)
                        } catch { statusText = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var pan123Form: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("123 云盘手机号或邮箱", text: $accountText).textFieldStyle(.roundedBorder)
            SecureField("密码", text: $passwordText).textFieldStyle(.roundedBorder)
            if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("手动导入 AccessToken") { mode = 1 }
                Spacer()
                Button("登录") {
                    Task {
                        do {
                            let creds = try await model.resolveService.pan123Adapter.passwordLogin(account: accountText, password: passwordText)
                            _ = try await saveValidatedCloud(plat: .pan123, creds: creds)
                        } catch { statusText = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ilanzouForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("蓝奏云优享版账号 / 手机号", text: $accountText).textFieldStyle(.roundedBorder)
            SecureField("密码", text: $passwordText).textFieldStyle(.roundedBorder)
            if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("手动导入 appToken") { mode = 1 }
                Spacer()
                Button("登录") {
                    Task {
                        do {
                            let creds = try await model.resolveService.ilanzouAdapter.login(account: accountText, password: passwordText)
                            _ = try await saveValidatedCloud(plat: .ilanzou, creds: creds)
                        } catch { statusText = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var lanzouForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("蓝奏云用户名 / 手机号", text: $accountText).textFieldStyle(.roundedBorder)
            SecureField("密码", text: $passwordText).textFieldStyle(.roundedBorder)
            if !statusText.isEmpty { Text(statusText).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("手动导入 Cookie") { mode = 1 }
                Spacer()
                Button("登录") {
                    Task {
                        do {
                            let creds = try await model.resolveService.lanzouAdapter.login(account: accountText, password: passwordText)
                            _ = try await saveValidatedCloud(plat: .lanzou, creds: creds)
                        } catch { statusText = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}

public struct VideoLoginSheet: View {
    @ObservedObject public var model: AppModel
    public let platform: VideoPlatform
    @Environment(\.dismiss) private var dismiss

    @State private var webViewRef: WKWebView?
    @State private var guestBaseline: String?
    @State private var baselineCaptured = false
    @State private var pollTask: Task<Void, Never>?
    @State private var pastedCookie: String = ""
    @State private var statusText: String = ""
    @State private var isValidating = false
    @State private var showManualFallback = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                PlatformBadge.forVideo(platform)
                Text("登录 \(platform.displayName)")
                    .font(.headline)
                Spacer()
                if !platform.manualCookieOnly {
                    Button(showManualFallback ? "返回网页登录" : "手动粘贴 Cookie") {
                        showManualFallback.toggle()
                    }
                }
                Button("取消") { dismiss() }
            }

            if platform.manualCookieOnly || showManualFallback {
                manualCookiePane
            } else if let loginURL = platform.loginURL {
                VStack(spacing: 10) {
                    LoginWebView(
                        url: loginURL,
                        userAgent: PlatformHelpers.chromeDesktopUA,
                        viewportWidth: platform.loginViewportWidth,
                        onWebViewCreated: { webViewRef = $0 },
                        onPageFinished: { _ in startAutoDetect() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    HStack {
                        Text(statusText.isEmpty ? "登录后将自动校验登录态；也可点击保存" : statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("保存登录状态") {
                            Task {
                                guard let wv = webViewRef else { return }
                                let cookie = await LoginWebView.readCookieHeader(from: wv, domainSuffix: platform.cookieDomain)
                                await validateAndSave(rawCookie: cookie)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: (platform.manualCookieOnly || showManualFallback) ? 500 : 780,
               height: (platform.manualCookieOnly || showManualFallback) ? nil : 600)
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private var manualCookiePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            if platform == .pixiv {
                Text("由于 Pixiv 登录页接入了 reCAPTCHA Enterprise 风控，内嵌 WebView 无法完成人机校验。请在系统浏览器登录后，粘贴 `k=v` Cookie、整行 `Cookie:` 头、JSON 对象或 EditThisCookie 导出的 JSON 数组：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("粘贴从浏览器复制的 Cookie 文本（支持 k=v、Cookie: 前缀与 JSON 导出格式）：")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $pastedCookie)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))

            if !statusText.isEmpty {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button(isValidating ? "校验中…" : "验证并保存") {
                    Task { await validateAndSave(rawCookie: pastedCookie) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isValidating || pastedCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func startAutoDetect() {
        guard pollTask == nil else { return }
        pollTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let wv = webViewRef else { return }
            if !baselineCaptured {
                guestBaseline = await LoginWebView.readCookieHeader(from: wv, domainSuffix: platform.cookieDomain)
                baselineCaptured = true
            }
            var lastTried = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let wv = webViewRef else { break }
                let cookie = await LoginWebView.readCookieHeader(from: wv, domainSuffix: platform.cookieDomain)
                if !cookie.isEmpty && cookie != (guestBaseline ?? "") && cookie != lastTried {
                    lastTried = cookie
                    if await validateAndSave(rawCookie: cookie, silentFailure: true) {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    @discardableResult
    private func validateAndSave(rawCookie: String, silentFailure: Bool = false) async -> Bool {
        let normalized = VideoHttpHelper.normalizePastedCookie(rawCookie)
        guard !normalized.isEmpty, let adapter = model.resolveService.videoAdapter(for: platform) else {
            if !silentFailure { statusText = "Cookie 不能为空" }
            return false
        }
        isValidating = true
        defer { isValidating = false }
        if let nickname = try? await adapter.validateCookie(normalized) {
            _ = try? model.accountStore.saveVideoAccount(platform: platform, cookie: normalized, nickname: nickname)
            model.refreshAccounts()
            model.showToast("已保存 \(platform.displayName) 账号\(nickname.isEmpty ? "" : "（\(nickname)）")")
            dismiss()
            return true
        }
        if !silentFailure {
            statusText = "Cookie 无效或未登录成功，请检查后重试"
        }
        return false
    }
}
