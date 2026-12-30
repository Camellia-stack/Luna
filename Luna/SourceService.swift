import Foundation

/// AltStore/SideStore 格式应用源（source.json）。
enum SourceService {
    private struct SourceJSON: Decodable {
        let name: String?
        let apps: [App]?
        struct App: Decodable {
            let name: String
            let bundleIdentifier: String
            let version: String?
            let downloadURL: String?
            let iconURL: String?
            let subtitle: String?
            let developerName: String?
            let size: Int64?
            let versions: [Version]?
            struct Version: Decodable {
                let version: String
                let downloadURL: String
                let size: Int64?
            }
        }
    }

    static func fetch(url: URL) async throws -> (name: String, apps: [SourceApp]) {
        let (data, response) = try await URLSession.shared.data(from: url)
        // 5.8：查 HTTP 状态码。旧版不查，源地址 404 时拿错误页
        // 当 JSON 解，报错看不懂是地址失效还是格式不对。
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw LunaError.message("应用源地址返回 \(http.statusCode)，地址可能失效了，检查一下源地址")
        }
        let json = try JSONDecoder().decode(SourceJSON.self, from: data)
        let apps: [SourceApp] = (json.apps ?? []).compactMap { app in
            let version = app.versions?.first?.version ?? app.version ?? ""
            guard let dl = app.versions?.first?.downloadURL ?? app.downloadURL,
                  let downloadURL = URL(string: dl) else { return nil }
            return SourceApp(name: app.name, bundleID: app.bundleIdentifier, version: version,
                             downloadURL: downloadURL,
                             iconURL: app.iconURL.flatMap(URL.init(string:)),
                             subtitle: app.subtitle ?? app.developerName,
                             sizeBytes: app.versions?.first?.size ?? app.size)
        }
        return (json.name ?? url.host ?? "应用源", apps)
    }

    // MARK: - 下载 IPA（5.8：进度 + 状态码 + 断点续传）
    //
    // 旧版 URLSession.download 一把梭：没进度（大 IPA 不知道下到哪）、
    // 不查状态码（404 错误页当 IPA 拿去签名才报错）、断了从头来。
    // 现在走 downloadTask delegate：进度回调给界面；状态码不对直接
    // 报地址失效；下载中断时系统给的 resumeData 落盘保存，再点安装
    // 从断点继续（服务器需支持 Range，不支持时自动从头下）。
    // resumeData 失效（服务器文件变了等）且没给新的续传数据时，
    // 清掉存档自动从头下一次，不让用户卡在坏存档上。

    /// progress: (已下字节, 总字节 nil=未知)
    static func downloadIPA(_ app: SourceApp,
                            progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }
    ) async throws -> URL {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(app.bundleID)-\(app.version).ipa")
        let resumeFile = resumeDataURL(for: app)
        // 先记下这次是不是续传（失败抛错时返回值拿不到）
        let usedResume = FileManager.default.fileExists(atPath: resumeFile.path)
        do {
            _ = try await performDownload(app: app, dest: dest,
                                                   resumeFile: resumeFile,
                                                   progress: progress)
        } catch let error as DownloadFailure {
            switch error {
            case .httpStatus(let code) where code == 416 && usedResume:
                // 续传位置对不上（服务器文件变了）：清存档从头下
                try? FileManager.default.removeItem(at: resumeFile)
                DiagLog.step("源下载续传失效", "\(app.name) 服务器返回 416，清存档从头下载")
                try await retryFresh(app: app, dest: dest,
                                     resumeFile: resumeFile, progress: progress)
            case .httpStatus(let code):
                try? FileManager.default.removeItem(at: resumeFile)
                throw LunaError.message("下载 \(app.name) 失败：服务器返回 \(code)，下载地址可能失效了")
            case .interrupted(let hasResume):
                if hasResume {
                    throw LunaError.message("下载 \(app.name) 中断了，已保存进度，再点一次安装从断点继续")
                }
                if usedResume {
                    // 续传存档坏了又没给新的：清掉自动从头下一次
                    try? FileManager.default.removeItem(at: resumeFile)
                    DiagLog.step("源下载续传失效", "\(app.name) 续传存档不可用，清存档从头下载")
                    try await retryFresh(app: app, dest: dest,
                                         resumeFile: resumeFile, progress: progress)
                } else {
                    throw LunaError.message("下载 \(app.name) 中断了，检查网络后再点一次安装")
                }
            case .notIPA:
                try? FileManager.default.removeItem(at: resumeFile)
                throw LunaError.message("下载到的不是 IPA 安装包，\(app.name) 的下载地址可能失效了")
            }
        }
        try? FileManager.default.removeItem(at: resumeFile)
        return dest
    }

    private enum DownloadFailure: Error {
        case httpStatus(Int)
        case interrupted(hasResume: Bool)
        case notIPA
    }

    private static func resumeDataURL(for app: SourceApp) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LunaDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = "\(app.bundleID)-\(app.version)"
            .replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent("\(safe).resume")
    }

    /// 清存档后从头下载一次；再失败转成人话错误，不把内部错误类型漏出去。
    private static func retryFresh(app: SourceApp, dest: URL, resumeFile: URL,
                                   progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        do {
            _ = try await performDownload(app: app, dest: dest,
                                          resumeFile: resumeFile, progress: progress)
        } catch let failure as DownloadFailure {
            switch failure {
            case .httpStatus(let code):
                throw LunaError.message("下载 \(app.name) 失败：服务器返回 \(code)，下载地址可能失效了")
            case .interrupted(let hasResume):
                throw LunaError.message(hasResume
                    ? "下载 \(app.name) 中断了，已保存进度，再点一次安装从断点继续"
                    : "下载 \(app.name) 中断了，检查网络后再点一次安装")
            case .notIPA:
                throw LunaError.message("下载到的不是 IPA 安装包，\(app.name) 的下载地址可能失效了")
            }
        }
    }

    /// 返回是否用了续传存档。成功时 dest 已就位；失败抛 DownloadFailure，
    /// 中断且系统给了 resumeData 时已落盘到 resumeFile。
    private static func performDownload(app: SourceApp, dest: URL, resumeFile: URL,
                                        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> Bool {
        let resumeData = try? Data(contentsOf: resumeFile)
        let usedResume = resumeData != nil
        if usedResume {
            DiagLog.step("源下载断点续传", "\(app.name) 从已保存进度继续")
        }
        let downloader = IPADownloader(dest: dest, expectedBytes: app.sizeBytes,
                                       progress: progress)
        do {
            try await downloader.run(url: app.downloadURL, resumeData: resumeData)
        } catch let failure as DownloadFailure {
            if case .interrupted = failure, let data = downloader.savedResumeData {
                try? data.write(to: resumeFile)
                throw DownloadFailure.interrupted(hasResume: true)
            }
            throw failure
        }
        return usedResume
    }

    /// 单次下载的 delegate 封装。回调在 URLSession 队列上，
    /// 状态只在该队列读写，continuation 只 resume 一次。
    private final class IPADownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let dest: URL
        private let expectedBytes: Int64?
        private let progress: @Sendable (Int64, Int64?) -> Void
        private var continuation: CheckedContinuation<Void, Error>?
        private var session: URLSession?
        private var finished = false
        private(set) var savedResumeData: Data?

        init(dest: URL, expectedBytes: Int64?,
             progress: @escaping @Sendable (Int64, Int64?) -> Void) {
            self.dest = dest
            self.expectedBytes = expectedBytes
            self.progress = progress
        }

        func run(url: URL, resumeData: Data?) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                continuation = cont
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60
                let session = URLSession(configuration: config, delegate: self,
                                         delegateQueue: nil)
                self.session = session
                let task: URLSessionDownloadTask
                if let resumeData {
                    task = session.downloadTask(withResumeData: resumeData)
                } else {
                    task = session.downloadTask(with: url)
                }
                task.resume()
            }
        }

        private func finish(_ result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            session?.finishTasksAndInvalidate()
            continuation?.resume(with: result)
            continuation = nil
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            let total = totalBytesExpectedToWrite > 0
                ? totalBytesExpectedToWrite : expectedBytes
            progress(totalBytesWritten, total)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                finish(.failure(DownloadFailure.httpStatus(http.statusCode)))
                return
            }
            // IPA 是 zip，头两字节 PK；不是就多半是错误页/网页
            if let handle = try? FileHandle(forReadingFrom: location),
               let head = try? handle.read(upToCount: 2) {
                try? handle.close()
                if head != Data([0x50, 0x4B]) {
                    finish(.failure(DownloadFailure.notIPA))
                    return
                }
            }
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: location, to: dest)
                finish(.success(()))
            } catch {
                finish(.failure(DownloadFailure.interrupted(hasResume: false)))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            guard let error else {
                // didFinishDownloadingTo 已处理成功/状态码，这里兜底
                if !finished {
                    finish(.failure(DownloadFailure.interrupted(hasResume: false)))
                }
                return
            }
            if let data = (error as NSError)
                .userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                savedResumeData = data
            }
            finish(.failure(DownloadFailure.interrupted(hasResume: savedResumeData != nil)))
        }
    }
}
