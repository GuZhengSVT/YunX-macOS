// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (StarSeaApi.kt / StarSeaConstants.kt)

import Foundation
import YunXCore
import YunXEngine

public enum StarSeaResolver {
    public static let apiURL = URL(string: "https://starsea-api.qwq.pics/api/resolve")!
    public static let apiKey = "8bfbe163c670ae500aca5f3b2f060ecc8463e1eb1691ba8d"

    public static func resolveToShareLink(
        command: String,
        passcode: String? = nil,
        httpClient: HTTPClient = .shared
    ) async throws -> String {
        var body: [String: Any] = [
            "clipboard": command,
            "platform": "auto",
            "step": "parse"
        ]
        if let passcode, !passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["passcode"] = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let headers: [String: String] = [
            "X-API-Key": apiKey,
            "Accept": "application/json"
        ]
        let resp = try await httpClient.postJson(apiURL, headers: headers, jsonObject: body)
        if (500...599).contains(resp.statusCode) {
            throw YunXError.network("口令解析服务暂时不可用，请稍后重试")
        }
        guard let obj = try? resp.jsonObject() else {
            throw YunXError.server(code: "HTTP \(resp.statusCode)", message: "口令解析响应异常")
        }
        guard PlatformHelpers.jsonBool(obj["success"]),
              let data = obj["data"] as? [String: Any] else {
            let msg = (obj["msg"] as? String) ?? (obj["message"] as? String) ?? "口令解析失败"
            throw YunXError.server(code: String(resp.statusCode), message: msg)
        }
        let platform = (data["platform"] as? String ?? "").lowercased()
        let pwdId = (data["pwdId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pwdId.isEmpty else {
            throw YunXError.server(code: "PARSE", message: "未解析出有效分享 ID")
        }
        if platform == "uc" {
            return "https://drive.uc.cn/s/\(pwdId)"
        }
        return "https://pan.quark.cn/s/\(pwdId)"
    }
}
