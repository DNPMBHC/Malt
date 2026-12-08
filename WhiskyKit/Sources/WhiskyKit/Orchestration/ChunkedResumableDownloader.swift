// SPDX-License-Identifier: GPL-3.0-or-later
// High-throughput chunked HTTP downloader with Range resume, auto-retry, and real-time speed telemetry.

import CryptoKit
import Foundation

extension ChunkedResumableDownloader {
    static func downloadWithRetry(
        from sourceURL: URL,
        toPartURL partURL: URL,
        label: String,
        maxAttempts: Int = 3,
        fileManager: FileManager,
        onProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)?
    ) async throws {
        var lastError: Error?
        for attempt in 1...max(1, maxAttempts) {
            try Task.checkCancellation()
            do {
                let downloader = ChunkedResumableDownloader(
                    sourceURL: sourceURL, partURL: partURL, label: label,
                    fileManager: fileManager, onProgress: onProgress
                )
                try await downloader.run()
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    try await Task.sleep(nanoseconds: UInt64(attempt * 2) * 1_000_000_000)
                }
            }
        }
        throw lastError ?? UnifiedOrchestrationError.backendUnavailable("下载失败，请检查网络连接后重试。")
    }

    static func computeSHA1(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while let chunk = try handle.read(upToCount: 4_194_304), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func computeSHA256(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4_194_304), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// High-throughput chunked HTTP downloader supporting Range resume and real-time speed telemetry.
final class ChunkedResumableDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let sourceURL: URL
    private let partURL: URL
    private let label: String
    private let fileManager: FileManager
    private let onProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)?

    private var continuation: CheckedContinuation<Void, Error>?
    private var fileHandle: FileHandle?
    private var existingBytes: Int64 = 0
    private var receivedBytes: Int64 = 0
    private var expectedBytes: Int64 = 0
    private var startedAt = Date()
    private var sessionReceivedBytes: Int64 = 0
    private var lastReportedAt = Date.distantPast
    private var writeError: Error?
    private var finished = false
    private let lock = NSLock()

    init(
        sourceURL: URL,
        partURL: URL,
        label: String,
        fileManager: FileManager,
        onProgress: (@Sendable (WindowsImageDownloadProgress) -> Void)?
    ) {
        self.sourceURL = sourceURL
        self.partURL = partURL
        self.label = label
        self.fileManager = fileManager
        self.onProgress = onProgress
    }

    func run() async throws {
        if fileManager.fileExists(atPath: partURL.path(percentEncoded: false)) {
            let attrs = try? fileManager.attributesOfItem(atPath: partURL.path(percentEncoded: false))
            existingBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var request = URLRequest(url: sourceURL)
        request.timeoutInterval = 60
        request.setValue("Mozilla/5.0 (Macintosh; ARM64 Mac OS X)", forHTTPHeaderField: "User-Agent")
        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 14_400
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                self.continuation = cont
                self.startedAt = Date()
                self.lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
            session.invalidateAndCancel()
        }
        session.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(UnifiedOrchestrationError.backendUnavailable("服务器返回了无效的响应。")))
            return
        }

        if http.statusCode == 416 && existingBytes > 0 {
            completionHandler(.cancel)
            finish(with: .success(()))
            return
        }

        guard (200...299).contains(http.statusCode) else {
            completionHandler(.cancel)
            finish(
                with: .failure(
                    UnifiedOrchestrationError.backendUnavailable(
                        "下载请求未成功（HTTP \(http.statusCode)），请确认网络畅通且下载链接有效。"
                    )
                )
            )
            return
        }

        let isResuming = http.statusCode == 206 && existingBytes > 0
        let contentLength = http.expectedContentLength > 0 ? http.expectedContentLength : 0
        expectedBytes = isResuming ? (existingBytes + contentLength) : contentLength
        receivedBytes = isResuming ? existingBytes : 0

        do {
            let path = partURL.path(percentEncoded: false)
            if !fileManager.fileExists(atPath: path) || !isResuming {
                fileManager.createFile(atPath: path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partURL)
            if isResuming {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
            }
            fileHandle = handle
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty, writeError == nil else { return }
        do {
            try fileHandle?.write(contentsOf: data)
            receivedBytes += Int64(data.count)
            sessionReceivedBytes += Int64(data.count)
            let now = Date()
            if now.timeIntervalSince(lastReportedAt) >= 0.25 || (expectedBytes > 0 && receivedBytes >= expectedBytes) {
                lastReportedAt = now
                let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                let speed = Double(sessionReceivedBytes) / elapsed
                onProgress?(
                    WindowsImageDownloadProgress(
                        receivedBytes: receivedBytes,
                        expectedBytes: expectedBytes,
                        bytesPerSecond: speed,
                        label: label
                    )
                )
            }
        } catch {
            writeError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? fileHandle?.close()
        fileHandle = nil

        if let writeError {
            finish(with: .failure(writeError))
            return
        }
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
            return
        }
        let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
        let speed = Double(sessionReceivedBytes) / elapsed
        onProgress?(
            WindowsImageDownloadProgress(
                receivedBytes: receivedBytes,
                expectedBytes: max(expectedBytes, receivedBytes),
                bytesPerSecond: speed,
                label: label
            )
        )
        finish(with: .success(()))
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}
