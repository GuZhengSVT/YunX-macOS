// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduP2pDownloader.kt)

import Foundation
import YunXCore

/// Seed 和节点结果不可信。拒绝重定向，按请求限制响应体，避免把异常大包读入内存。
final class BaiduPeerTransport: NSObject, URLSessionDataDelegate, Sendable {
    private struct Pending {
        let maxLength: Int
        let completion: CheckedContinuation<(HTTPURLResponse, Data), Error>
        var data = Data()
    }
    private let requests = LockedBox<[Int: Pending]>([:])

    func fetch(_ request: URLRequest, session: URLSession, limit: Int,
               slowPolicy: BaiduP2PSettings? = nil) async throws -> (HTTPURLResponse, Data) {
        let task = session.dataTask(with: request)
        let monitor = Task {
            guard let policy = slowPolicy else { return }
            var previous: Int64 = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(policy.slowSeconds))
                let received = task.countOfBytesReceived
                if limit - Int(received) >= policy.minimumRemainingKiB * 1024,
                   received - previous < Int64(policy.slowKiBps * 1024 * policy.slowSeconds) {
                    task.cancel()
                    return
                }
                previous = received
            }
        }
        defer { monitor.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requests.withLock { $0[task.taskIdentifier] = Pending(maxLength: limit, completion: continuation) }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            if self.requests.withLock({ $0[task.taskIdentifier] != nil }) { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let maxLength = requests.withLock { $0[dataTask.taskIdentifier]?.maxLength ?? 0 }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              response.expectedContentLength <= maxLength else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let accepted = requests.withLock { entries -> Bool in
            let id = dataTask.taskIdentifier
            guard let limit = entries[id]?.maxLength, let count = entries[id]?.data.count,
                  data.count <= limit - count else { return false }
            entries[id]?.data.append(data)
            return true
        }
        if !accepted { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let pending = requests.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error { pending.completion.resume(throwing: error) }
        else if let http = task.response as? HTTPURLResponse { pending.completion.resume(returning: (http, pending.data)) }
        else { pending.completion.resume(throwing: BaiduPeerProtocol.invalid) }
    }
}
