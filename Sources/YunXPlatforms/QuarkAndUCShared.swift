// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (QuarkUpload.kt & Quark/UC cookie helpers)

import Foundation
import YunXCore
import YunXEngine

public enum QuarkUCUploadShared {
    public static let ossUserAgent = "aliyun-sdk-js/6.6.1 Chrome 98.0.4758.80 on Windows 10 64-bit"

    public static func upload(
        apiBase: String,
        productParam: String,
        origin: String,
        referer: String,
        apiUserAgent: String,
        cookie: String,
        parentId: String,
        file: UploadSource,
        io: UploadIo,
        httpClient: HTTPClient
    ) async throws {
        guard file.size > 0 else {
            throw YunXError.invalidArgument("不支持上传 0 字节空文件")
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        let md5Hex = try io.digest(.md5)
        let sha1Hex = try io.digest(.sha1)

        // 1. upload/pre
        let preURL = URL(string: "\(apiBase)/1/clouddrive/file/upload/pre?pr=\(productParam)&fr=pc")!
        let preBody: [String: Any] = [
            "ccp_hash_update": true,
            "dir_name": "",
            "file_name": file.name,
            "format_type": file.mimeType,
            "pdir_fid": parentId,
            "size": file.size,
            "l_created_at": nowMs,
            "l_updated_at": nowMs,
            "same_path_reuse": false
        ]
        let baseHeaders: [String: String] = [
            "Cookie": cookie,
            "User-Agent": apiUserAgent,
            "Origin": origin,
            "Referer": referer,
            "Accept": "application/json, text/plain, */*"
        ]
        let preResp = try await httpClient.postJson(preURL, headers: baseHeaders, jsonObject: preBody)
        let preObj = try preResp.jsonObject()
        guard let preData = preObj["data"] as? [String: Any],
              PlatformHelpers.jsonInt(preObj["status"]) == 200 || PlatformHelpers.jsonInt(preObj["code"]) == 0 else {
            let msg = (preObj["message"] as? String) ?? "初始化上传失败"
            throw YunXError.server(code: PlatformHelpers.jsonString(preObj["code"]), message: msg)
        }

        let taskId = PlatformHelpers.jsonString(preData["task_id"])
        let bucket = PlatformHelpers.jsonString(preData["bucket"])
        let objKey = PlatformHelpers.jsonString(preData["obj_key"])
        let uploadId = PlatformHelpers.jsonString(preData["upload_id"])
        let uploadUrl = PlatformHelpers.jsonString(preData["upload_url"])
        let authInfo = PlatformHelpers.jsonString(preData["auth_info"])
        let metadata = preData["metadata"] as? [String: Any]
        let partSize = max(Int64(1024 * 1024), PlatformHelpers.jsonInt64(metadata?["part_size"]) > 0 ? PlatformHelpers.jsonInt64(metadata?["part_size"]) : 8 * 1024 * 1024)

        let callbackRaw: String
        if let cbObj = preData["callback"] {
            let cbData = try JSONSerialization.data(withJSONObject: cbObj)
            callbackRaw = String(data: cbData, encoding: .utf8) ?? "{}"
        } else {
            callbackRaw = "{}"
        }

        // 2. update/hash 秒传探测
        let hashURL = URL(string: "\(apiBase)/1/clouddrive/file/update/hash?pr=\(productParam)&fr=pc")!
        let hashResp = try await httpClient.postJson(hashURL, headers: baseHeaders, jsonObject: [
            "md5": md5Hex,
            "sha1": sha1Hex,
            "task_id": taskId
        ])
        let hashObj = try hashResp.jsonObject()
        if let hashData = hashObj["data"] as? [String: Any], PlatformHelpers.jsonBool(hashData["finish"]) {
            io.progress(.finishing, sent: file.size)
            return
        }

        // 3. 分片直传阿里云 OSS（向平台服务端索取每片 auth_key）
        guard let parsedUploadHost = URL(string: uploadUrl)?.host else {
            throw YunXError.server(code: "UPLOAD", message: "上传地址缺失")
        }
        let bucketHost = parsedUploadHost.hasPrefix("\(bucket).") ? parsedUploadHost : "\(bucket).\(parsedUploadHost)"
        let escapedObjPath = UploadSigning.escapeObjectKeyPath(objKey)

        func requestAuthKey(meta: String) async throws -> String {
            let authURL = URL(string: "\(apiBase)/1/clouddrive/file/upload/auth?pr=\(productParam)&fr=pc")!
            let r = try await httpClient.postJson(authURL, headers: baseHeaders, jsonObject: [
                "auth_info": authInfo,
                "auth_meta": meta,
                "task_id": taskId
            ])
            let obj = try r.jsonObject()
            guard let d = obj["data"] as? [String: Any],
                  let key = d["auth_key"] as? String, !key.isEmpty else {
                throw YunXError.server(code: "AUTH", message: (obj["message"] as? String) ?? "获取上传签名失败")
            }
            return key
        }

        var etags = [String]()
        var offset: Int64 = 0
        var partNum = 1
        while offset < file.size {
            try io.checkAlive()
            let stop = min(file.size, offset + partSize)
            let dateStr = UploadSigning.httpDate()
            let authMeta = "PUT\n\n\(file.mimeType)\n\(dateStr)\nx-oss-date:\(dateStr)\nx-oss-user-agent:\(ossUserAgent)\n/\(bucket)/\(objKey)?partNumber=\(partNum)&uploadId=\(uploadId)"
            let authKey = try await requestAuthKey(meta: authMeta)

            let partURL = "https://\(bucketHost)/\(escapedObjPath)?partNumber=\(partNum)&uploadId=\(uploadId)"
            let partResp = try await io.sendSlice(
                url: partURL,
                method: "PUT",
                headers: [
                    "Authorization": authKey,
                    "Referer": referer,
                    "User-Agent": apiUserAgent,
                    "x-oss-date": dateStr,
                    "x-oss-user-agent": ossUserAgent
                ],
                contentType: file.mimeType,
                start: offset,
                end: stop,
                retries: 1
            )
            guard partResp.isSuccessful else {
                throw YunXError.server(code: "OSS \(partResp.code)", message: "OSS 分片上传失败 (HTTP \(partResp.code))")
            }
            let etag = partResp.header("ETag")
            guard !etag.isEmpty else {
                throw YunXError.server(code: "OSS", message: "OSS 分片缺少 ETag")
            }
            etags.append(etag)
            offset = stop
            partNum += 1
        }

        // 4. 完成 OSS 分片合并
        io.progress(.finishing, sent: file.size)
        let completeXml = UploadSigning.completeXml(etags: etags)
        let contentMd5 = HashAndCipher.md5Data(Data(completeXml.utf8)).base64EncodedString()
        let callbackB64 = Data(callbackRaw.utf8).base64EncodedString()
        let completeDate = UploadSigning.httpDate()
        let completeMeta = "POST\n\(contentMd5)\napplication/xml\n\(completeDate)\nx-oss-callback:\(callbackB64)\nx-oss-date:\(completeDate)\nx-oss-user-agent:\(ossUserAgent)\n/\(bucket)/\(objKey)?uploadId=\(uploadId)"
        let completeAuth = try await requestAuthKey(meta: completeMeta)

        let completeURL = "https://\(bucketHost)/\(escapedObjPath)?uploadId=\(uploadId)"
        let mergeResp = try await io.sendText(
            url: completeURL,
            method: "POST",
            headers: [
                "Authorization": completeAuth,
                "Content-MD5": contentMd5,
                "x-oss-callback": callbackB64,
                "x-oss-date": completeDate,
                "x-oss-user-agent": ossUserAgent,
                "Referer": referer,
                "User-Agent": apiUserAgent
            ],
            contentType: "application/xml",
            body: completeXml
        )
        guard mergeResp.isSuccessful && !UploadSigning.xmlError(mergeResp.body) else {
            throw YunXError.server(code: "OSS \(mergeResp.code)", message: "OSS 合并分片失败")
        }

        // 5. upload/finish
        let finishURL = URL(string: "\(apiBase)/1/clouddrive/file/upload/finish?pr=\(productParam)&fr=pc")!
        _ = try await httpClient.postJson(finishURL, headers: baseHeaders, jsonObject: [
            "obj_key": objKey,
            "task_id": taskId
        ])
    }
}
