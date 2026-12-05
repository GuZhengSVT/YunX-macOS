// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (UploadSource.kt / UploadIo.kt / UploadRunner.kt)

import CryptoKit
import Foundation
import UniformTypeIdentifiers
import YunXCore

public enum UploadPhase: String, Sendable {
    case preparing
    case uploading
    case finishing

    public var displayText: String {
        switch self {
        case .preparing: return "准备校验"
        case .uploading: return "正在上传"
        case .finishing: return "确认文件"
        }
    }
}

public struct UploadProgress: Equatable, Sendable {
    public let index: Int
    public let total: Int
    public let fileName: String
    public let phase: UploadPhase
    public let sentBytes: Int64
    public let totalBytes: Int64
    public let cancelling: Bool

    public init(
        index: Int,
        total: Int,
        fileName: String,
        phase: UploadPhase,
        sentBytes: Int64,
        totalBytes: Int64,
        cancelling: Bool = false
    ) {
        self.index = index
        self.total = total
        self.fileName = fileName
        self.phase = phase
        self.sentBytes = sentBytes
        self.totalBytes = totalBytes
        self.cancelling = cancelling
    }
}

public struct UploadOutcome: Equatable, Sendable {
    public let uploaded: Int
    public let total: Int
    public let cancelled: Bool
    public let errorMessage: String?
}

public struct UploadSource: Sendable {
    public let url: URL
    public let name: String
    public let size: Int64
    public let mimeType: String

    public init(url: URL, name: String? = nil, mimeType: String? = nil) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        self.url = url
        self.name = name ?? url.lastPathComponent
        self.size = fileSize
        if let mimeType {
            self.mimeType = Self.sanitizeMime(mimeType)
        } else {
            let ext = url.pathExtension
            let guessed = UTType(filenameExtension: ext)?.preferredMIMEType
            self.mimeType = Self.sanitizeMime(guessed ?? "application/octet-stream")
        }
    }

    public static func sanitizeMime(_ raw: String) -> String {
        let base = raw.split(separator: ";", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if base.range(of: #"^[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+$"#, options: .regularExpression) != nil {
            return base
        }
        return "application/octet-stream"
    }

    public func readSlice(start: Int64, end: Int64) throws -> Data {
        let length = max(0, end - start)
        guard length > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        var result = Data()
        result.reserveCapacity(Int(length))
        var remaining = length
        while remaining > 0 {
            let chunkCount = Int(min(64 * 1024, remaining))
            guard let chunk = try handle.read(upToCount: chunkCount), !chunk.isEmpty else { break }
            result.append(chunk)
            remaining -= Int64(chunk.count)
        }
        guard Int64(result.count) == length else {
            throw YunXError.network("读取上传文件片段长度不足")
        }
        return result
    }
}

public struct UploadResponse: Sendable {
    public let code: Int
    public let headers: [String: String]
    public let body: String

    public var isSuccessful: Bool { (200...299).contains(code) }

    public func header(_ name: String) -> String {
        for (k, v) in headers where k.caseInsensitiveCompare(name) == .orderedSame {
            return v
        }
        return ""
    }

    public func jsonObject() -> [String: Any]? {
        guard let data = body.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

public enum DigestAlgorithm: Sendable {
    case md5
    case sha1
    case sha256
}

public final class UploadIo: @unchecked Sendable {
    public static let ioBufferSize = 64 * 1024
    public static let minPartSize: Int64 = 8 * 1024 * 1024 // 8 MiB

    public let file: UploadSource
    private let httpClient: HTTPClient
    private let onProgress: @Sendable (UploadPhase, Int64) -> Void

    private struct State {
        var cancelled = false
        var inFlightTasks: [Int: URLSessionTask] = [:]
    }
    private let state = LockedBox(State())

    public var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    public init(
        file: UploadSource,
        httpClient: HTTPClient = .shared,
        onProgress: @escaping @Sendable (UploadPhase, Int64) -> Void
    ) {
        self.file = file
        self.httpClient = httpClient
        self.onProgress = onProgress
    }

    public func cancel() {
        let tasks = state.withLock { st -> [URLSessionTask] in
            st.cancelled = true
            let all = Array(st.inFlightTasks.values)
            st.inFlightTasks.removeAll()
            return all
        }
        tasks.forEach { $0.cancel() }
    }

    public func checkAlive() throws {
        if isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }

    public func progress(_ phase: UploadPhase, sent: Int64 = 0) {
        let clamped = min(max(0, sent), file.size)
        onProgress(phase, clamped)
    }

    public func digest(_ alg: DigestAlgorithm, start: Int64 = 0, end: Int64? = nil) throws -> String {
        let raw = try digestBytes(alg, start: start, end: end)
        return HashAndCipher.hexLower(raw)
    }

    public func digestBytes(_ alg: DigestAlgorithm, start: Int64 = 0, end: Int64? = nil) throws -> Data {
        let actualEnd = end ?? file.size
        let expectedLen = max(0, actualEnd - start)
        let handle = try FileHandle(forReadingFrom: file.url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))

        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()

        var remaining = expectedLen
        var totalRead: Int64 = 0
        while remaining > 0 {
            try checkAlive()
            let count = Int(min(Int64(Self.ioBufferSize), remaining))
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
            switch alg {
            case .md5: md5.update(data: chunk)
            case .sha1: sha1.update(data: chunk)
            case .sha256: sha256.update(data: chunk)
            }
            totalRead += Int64(chunk.count)
            remaining -= Int64(chunk.count)
            progress(.preparing, sent: start + totalRead)
        }
        guard totalRead == expectedLen else {
            throw YunXError.network("读取上传文件校验片段不完整")
        }
        switch alg {
        case .md5: return Data(md5.finalize())
        case .sha1: return Data(sha1.finalize())
        case .sha256: return Data(sha256.finalize())
        }
    }

    public func sendText(
        url urlString: String,
        method: String = "POST",
        headers: [String: String] = [:],
        contentType: String = "application/xml",
        body: String = "",
        retries: Int = 0
    ) async throws -> UploadResponse {
        guard let url = URL(string: urlString) else {
            throw YunXError.invalidArgument("无效上传地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = Data(body.utf8)
        return try await executeWithRetries(req, retries: retries)
    }

    public func sendSlice(
        url urlString: String,
        method: String = "PUT",
        headers: [String: String] = [:],
        contentType: String? = nil,
        start: Int64 = 0,
        end: Int64? = nil,
        retries: Int = 0
    ) async throws -> UploadResponse {
        guard let url = URL(string: urlString) else {
            throw YunXError.invalidArgument("无效上传地址")
        }
        let actualEnd = end ?? file.size
        let slice = try file.readSlice(start: start, end: actualEnd)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(contentType ?? file.mimeType, forHTTPHeaderField: "Content-Type")
        req.setValue(String(slice.count), forHTTPHeaderField: "Content-Length")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = slice

        let resp = try await executeWithRetries(req, retries: retries)
        progress(.uploading, sent: actualEnd)
        return resp
    }

    public func sendMultipart(
        url urlString: String,
        headers: [String: String] = [:],
        fields: [(String, String)] = [],
        fieldName: String = "file",
        fileName: String? = nil,
        start: Int64 = 0,
        end: Int64? = nil,
        retries: Int = 0
    ) async throws -> UploadResponse {
        guard let url = URL(string: urlString) else {
            throw YunXError.invalidArgument("无效上传地址")
        }
        let actualEnd = end ?? file.size
        let boundary = "----YunXUpload\(UInt64(Date().timeIntervalSince1970 * 1_000_000))"
        let actualFileName = (fileName ?? file.name)
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")

        var prefix = Data()
        for (k, v) in fields {
            prefix.append(Data("--\(boundary)\r\n".utf8))
            prefix.append(Data("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n".utf8))
            prefix.append(Data("\(v)\r\n".utf8))
        }
        prefix.append(Data("--\(boundary)\r\n".utf8))
        prefix.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(actualFileName)\"\r\n".utf8))
        prefix.append(Data("Content-Type: \(file.mimeType)\r\n\r\n".utf8))

        let suffix = Data("\r\n--\(boundary)--\r\n".utf8)
        let slice = try file.readSlice(start: start, end: actualEnd)

        var payload = Data()
        payload.reserveCapacity(prefix.count + slice.count + suffix.count)
        payload.append(prefix)
        payload.append(slice)
        payload.append(suffix)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(String(payload.count), forHTTPHeaderField: "Content-Length")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = payload

        let resp = try await executeWithRetries(req, retries: retries)
        progress(.uploading, sent: actualEnd)
        return resp
    }

    private func executeWithRetries(_ req: URLRequest, retries: Int) async throws -> UploadResponse {
        var attempt = 0
        while true {
            try checkAlive()
            do {
                let resp = try await httpClient.execute(req, allowRedirects: true) { task in
                    self.state.withLock { $0.inFlightTasks[task.taskIdentifier] = task }
                }
                return UploadResponse(code: resp.statusCode, headers: resp.headers, body: resp.text)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if isCancelled { throw CancellationError() }
                if attempt >= retries { throw error }
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(500 * attempt) * 1_000_000)
            }
        }
    }

    public func ossMultipart(
        endpoint: String,
        bucket: String,
        objectKey: String,
        accessKey: String,
        secretKey: String,
        securityToken: String = ""
    ) async throws {
        var base = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.hasPrefix("http://") && !base.hasPrefix("https://") {
            base = "https://\(base)"
        }
        let schemeEnd = base.range(of: "://")!.upperBound
        let rest = String(base[schemeEnd...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let host = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rest
        let finalHost = host.hasPrefix("\(bucket).") ? host : "\(bucket).\(host)"
        let origin = String(base[..<schemeEnd]) + finalHost
        let escapedPath = "/" + UploadSigning.escapeObjectKeyPath(objectKey)

        func ossRequest(
            method: String,
            parameters: [String: String] = [:],
            body: String? = nil,
            start: Int64? = nil,
            end: Int64? = nil
        ) async throws -> UploadResponse {
            let date = UploadSigning.httpDate()
            let ct = start == nil ? "application/xml" : file.mimeType
            let sortedKeys = parameters.keys.sorted()
            let canonicalQuery = sortedKeys.map { k -> String in
                let v = parameters[k] ?? ""
                return v.isEmpty ? UploadSigning.escapeRFC3986(k) : "\(UploadSigning.escapeRFC3986(k))=\(UploadSigning.escapeRFC3986(v))"
            }.joined(separator: "&")
            let canonicalRes = "/\(bucket)/\(objectKey)" + (canonicalQuery.isEmpty ? "" : "?\(canonicalQuery)")
            let auth = UploadSigning.ossV1Authorization(
                accessKey: accessKey,
                secretKey: secretKey,
                method: method,
                contentType: ct,
                date: date,
                canonicalResource: canonicalRes,
                securityToken: securityToken
            )
            var hdrs: [String: String] = [
                "Date": date,
                "Authorization": auth
            ]
            if !securityToken.isEmpty {
                hdrs["x-oss-security-token"] = securityToken
            }
            let query = canonicalQuery.isEmpty ? "" : "?\(canonicalQuery)"
            let fullURL = origin + escapedPath + query
            if let start {
                return try await sendSlice(url: fullURL, method: method, headers: hdrs, contentType: ct, start: start, end: end ?? file.size, retries: 1)
            } else {
                return try await sendText(url: fullURL, method: method, headers: hdrs, contentType: ct, body: body ?? "", retries: 0)
            }
        }

        let partSize = max(Self.minPartSize, (file.size + 8999) / 9000)
        if file.size <= partSize {
            let resp = try await ossRequest(method: "PUT", start: 0, end: file.size)
            guard resp.isSuccessful && !UploadSigning.xmlError(resp.body) else {
                throw YunXError.server(code: "OSS \(resp.code)", message: "OSS 单文件上传失败 (HTTP \(resp.code))")
            }
            return
        }

        let initResp = try await ossRequest(method: "POST", parameters: ["uploads": ""])
        guard initResp.isSuccessful && !UploadSigning.xmlError(initResp.body) else {
            throw YunXError.server(code: "OSS \(initResp.code)", message: "创建分片上传失败 (HTTP \(initResp.code))")
        }
        let uploadId = UploadSigning.xmlValue(initResp.body, tag: "UploadId")
        guard !uploadId.isEmpty else {
            throw YunXError.server(code: "OSS", message: "未返回 UploadId")
        }

        var completed = false
        do {
            var etags = [String]()
            var offset: Int64 = 0
            while offset < file.size {
                let stop = min(file.size, offset + partSize)
                let partResp = try await ossRequest(
                    method: "PUT",
                    parameters: ["partNumber": String(etags.count + 1), "uploadId": uploadId],
                    start: offset,
                    end: stop
                )
                guard partResp.isSuccessful else {
                    throw YunXError.server(code: "OSS \(partResp.code)", message: "OSS 分片上传失败 (HTTP \(partResp.code))")
                }
                let etag = partResp.header("ETag")
                guard !etag.isEmpty else {
                    throw YunXError.server(code: "OSS", message: "OSS 分片响应缺少 ETag")
                }
                etags.append(etag)
                offset = stop
            }
            progress(.finishing, sent: file.size)
            let mergeResp = try await ossRequest(
                method: "POST",
                parameters: ["uploadId": uploadId],
                body: UploadSigning.completeXml(etags: etags)
            )
            guard mergeResp.isSuccessful && !UploadSigning.xmlError(mergeResp.body) else {
                throw YunXError.server(code: "OSS \(mergeResp.code)", message: "OSS 合并分片失败")
            }
            completed = true
        } catch {
            if !completed && !isCancelled {
                _ = try? await ossRequest(method: "DELETE", parameters: ["uploadId": uploadId])
            }
            throw error
        }
    }

    public func s3Multipart(
        endpoint: String,
        bucket: String,
        objectKey: String,
        accessKey: String,
        secretKey: String,
        region: String,
        securityToken: String = "",
        pathStyle: Bool = false
    ) async throws {
        var base = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.hasPrefix("http://") && !base.hasPrefix("https://") {
            base = "https://\(base)"
        }
        let schemeEnd = base.range(of: "://")!.upperBound
        let rest = String(base[schemeEnd...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let host = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rest
        let finalHost = (pathStyle || host.hasPrefix("\(bucket).")) ? host : "\(bucket).\(host)"
        let origin = String(base[..<schemeEnd]) + finalHost
        let escapedKey = UploadSigning.escapeObjectKeyPath(objectKey)
        let path = pathStyle ? "/\(bucket)/\(escapedKey)" : "/\(escapedKey)"

        func s3Request(
            method: String,
            parameters: [String: String] = [:],
            body: String? = nil,
            start: Int64? = nil,
            end: Int64? = nil
        ) async throws -> UploadResponse {
            let contentHash: String
            if let start {
                contentHash = try digest(.sha256, start: start, end: end ?? file.size)
            } else {
                contentHash = HashAndCipher.sha256Hex(body ?? "")
            }
            let signed = UploadSigning.awsS3V4Headers(
                method: method,
                host: finalHost,
                path: path,
                parameters: parameters,
                contentHash: contentHash,
                accessKey: accessKey,
                secretKey: secretKey,
                region: region,
                securityToken: securityToken
            )
            let query = signed.canonicalQuery.isEmpty ? "" : "?\(signed.canonicalQuery)"
            let fullURL = origin + path + query
            if let start {
                return try await sendSlice(url: fullURL, method: method, headers: signed.headers, contentType: file.mimeType, start: start, end: end ?? file.size, retries: 1)
            } else {
                return try await sendText(url: fullURL, method: method, headers: signed.headers, contentType: "application/xml", body: body ?? "", retries: 0)
            }
        }

        let partSize = max(Self.minPartSize, (file.size + 8999) / 9000)
        if file.size <= partSize {
            let resp = try await s3Request(method: "PUT", start: 0, end: file.size)
            guard resp.isSuccessful && !UploadSigning.xmlError(resp.body) else {
                throw YunXError.server(code: "S3 \(resp.code)", message: "S3 单文件上传失败 (HTTP \(resp.code))")
            }
            return
        }

        let initResp = try await s3Request(method: "POST", parameters: ["uploads": ""])
        guard initResp.isSuccessful && !UploadSigning.xmlError(initResp.body) else {
            throw YunXError.server(code: "S3 \(initResp.code)", message: "S3 初始化分片上传失败 (HTTP \(initResp.code))")
        }
        let uploadId = UploadSigning.xmlValue(initResp.body, tag: "UploadId")
        guard !uploadId.isEmpty else {
            throw YunXError.server(code: "S3", message: "未返回 UploadId")
        }

        var completed = false
        do {
            var etags = [String]()
            var offset: Int64 = 0
            while offset < file.size {
                let stop = min(file.size, offset + partSize)
                let partResp = try await s3Request(
                    method: "PUT",
                    parameters: ["partNumber": String(etags.count + 1), "uploadId": uploadId],
                    start: offset,
                    end: stop
                )
                guard partResp.isSuccessful else {
                    throw YunXError.server(code: "S3 \(partResp.code)", message: "S3 分片上传失败 (HTTP \(partResp.code))")
                }
                let etag = partResp.header("ETag")
                guard !etag.isEmpty else {
                    throw YunXError.server(code: "S3", message: "S3 分片响应缺少 ETag")
                }
                etags.append(etag)
                offset = stop
            }
            progress(.finishing, sent: file.size)
            let mergeResp = try await s3Request(
                method: "POST",
                parameters: ["uploadId": uploadId],
                body: UploadSigning.completeXml(etags: etags)
            )
            guard mergeResp.isSuccessful && !UploadSigning.xmlError(mergeResp.body) else {
                throw YunXError.server(code: "S3 \(mergeResp.code)", message: "S3 合并分片失败")
            }
            completed = true
        } catch {
            if !completed && !isCancelled {
                _ = try? await s3Request(method: "DELETE", parameters: ["uploadId": uploadId])
            }
            throw error
        }
    }
}

public final class UploadRunner: @unchecked Sendable {
    private static let progressIntervalSec: TimeInterval = 0.12

    private struct State {
        var activeIo: UploadIo?
        var cancelRequested = false
    }
    private let state = LockedBox(State())
    private let httpClient: HTTPClient

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func cancel() {
        let io = state.withLock { st -> UploadIo? in
            st.cancelRequested = true
            return st.activeIo
        }
        io?.cancel()
    }

    public func run(
        files: [UploadSource],
        onProgress: @escaping @Sendable (UploadProgress) -> Void,
        uploadSingle: @escaping @Sendable (UploadSource, UploadIo) async throws -> Void
    ) async -> UploadOutcome {
        state.withLock { $0.cancelRequested = false }

        var uploaded = 0
        for (index, file) in files.enumerated() {
            let wasCancelled = state.withLock { $0.cancelRequested }
            if wasCancelled || Task.isCancelled {
                return UploadOutcome(uploaded: uploaded, total: files.count, cancelled: true, errorMessage: nil)
            }

            let emitState = LockedBox<(lastEmit: TimeInterval, lastPhase: UploadPhase?)>((0, nil))
            let io = UploadIo(file: file, httpClient: httpClient) { phase, sent in
                let now = Date().timeIntervalSinceReferenceDate
                let shouldEmit = emitState.withLock { es -> Bool in
                    let phaseChanged = (phase != es.lastPhase)
                    if phaseChanged || (now - es.lastEmit >= Self.progressIntervalSec) {
                        es.lastEmit = now
                        es.lastPhase = phase
                        return true
                    }
                    return false
                }
                if shouldEmit {
                    onProgress(UploadProgress(
                        index: index + 1,
                        total: files.count,
                        fileName: file.name,
                        phase: phase,
                        sentBytes: sent,
                        totalBytes: file.size,
                        cancelling: false
                    ))
                }
            }
            state.withLock { $0.activeIo = io }

            do {
                try await uploadSingle(file, io)
                uploaded += 1
            } catch is CancellationError {
                return UploadOutcome(uploaded: uploaded, total: files.count, cancelled: true, errorMessage: nil)
            } catch {
                let cancelledNow = state.withLock { $0.cancelRequested }
                if cancelledNow {
                    return UploadOutcome(uploaded: uploaded, total: files.count, cancelled: true, errorMessage: nil)
                }
                return UploadOutcome(
                    uploaded: uploaded,
                    total: files.count,
                    cancelled: false,
                    errorMessage: error.localizedDescription
                )
            }
        }
        return UploadOutcome(uploaded: uploaded, total: files.count, cancelled: false, errorMessage: nil)
    }
}
